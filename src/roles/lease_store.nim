## Adaptateur Store persistant pour baux atomiques d'activation (C2.7, C2.8, SI-11, I1, R2).
import std/[json, options]
import ../core/[ids, types, lease]
import ../store/store except canonicalJson, toCanonicalJsonString

proc mapStoreLeaseErr(err: StoreError, nid: NodeId): RuntimeError =
  let kind = case err.kind
    of sekSchemaVersion: ekVersion
    else: ekContract
  result = makeError(kind, "errLeaseStoreFailed", err.message, nid,
    meta = %*{"key": err.key, "storeCode": err.code, "storeErrorKind": $err.kind})

proc newStoreLeaseStore*(st: Store): LeaseStore =
  ## Construit un LeaseStore persistant et atomique sur Store via saveJsonIfAbsent et compareAndSwapJson (C2.7).
  result = LeaseStore(
    acquire: proc(id: ActivationId, nowMs, ttlMs: int64): LeaseAcquireResult {.gcsafe.} =
      if id.runId.isEmpty() or id.nodeId.isEmpty():
        result = LeaseAcquireResult(
          status: lasError,
          lease: Lease(),
          error: some(makeError(ekValidation, "errInvalidActivationId",
            "ActivationId requires non-empty runId and nodeId", id.nodeId))
        )
        return
      if ttlMs <= 0:
        result = LeaseAcquireResult(
          status: lasError,
          lease: Lease(),
          error: some(makeError(ekValidation, "errInvalidLeaseTtl",
            "Lease ttlMs must be > 0", id.nodeId))
        )
        return
      if st.saveJsonIfAbsent.isNil or st.loadJson.isNil or st.compareAndSwapJson.isNil:
        result = LeaseAcquireResult(
          status: lasError,
          lease: Lease(),
          error: some(makeError(ekContract, "errInvalidLeaseStore",
            "Store lacks required atomic conditional primitives", id.nodeId))
        )
        return

      let key = leaseKey(id)
      let initLease = Lease(
        activationId: id,
        epoch: 1'i64,
        acquiredAtMs: nowMs,
        expiresAtMs: nowMs + ttlMs,
        released: false
      )
      let createRes = st.saveJsonIfAbsent(key, leaseToJson(initLease))
      if createRes.ok:
        result = LeaseAcquireResult(status: lasAcquired, lease: initLease, error: none(RuntimeError))
        return

      if createRes.error.isNone or createRes.error.get().kind != sekAlreadyExists:
        let errVal = if createRes.error.isSome: mapStoreLeaseErr(createRes.error.get(), id.nodeId)
                     else: makeError(ekContract, "errLeaseStoreFailed", "Failed creating lease", id.nodeId)
        result = LeaseAcquireResult(status: lasError, lease: Lease(), error: some(errVal))
        return

      let loadRes = st.loadJson(key, CurrentSchemaVersion)
      if not loadRes.ok:
        let errVal = if loadRes.error.isSome: mapStoreLeaseErr(loadRes.error.get(), id.nodeId)
                     else: makeError(ekContract, "errLeaseStoreFailed", "Failed loading existing lease", id.nodeId)
        result = LeaseAcquireResult(status: lasError, lease: Lease(), error: some(errVal))
        return

      let dec = leaseFromJson(loadRes.payload)
      if dec.issue.isSome:
        let iss = dec.issue.get()
        let ek = if iss.clause == "I2/R9": ekVersion else: ekValidation
        result = LeaseAcquireResult(status: lasError, lease: Lease(),
          error: some(makeError(ek, iss.code, iss.message, id.nodeId)))
        return

      let existing = dec.lease
      if not existing.released and not isLeaseExpired(existing, nowMs):
        result = LeaseAcquireResult(
          status: lasBusy,
          lease: existing,
          error: some(makeError(ekContract, "errLeaseRefused",
            "Activation '" & $id.nodeId & "' already holds active lease (epoch=" & $existing.epoch & ")",
            id.nodeId))
        )
        return

      let nextLease = Lease(
        activationId: id,
        epoch: existing.epoch + 1'i64,
        acquiredAtMs: nowMs,
        expiresAtMs: nowMs + ttlMs,
        released: false
      )
      let casRes = st.compareAndSwapJson(key, loadRes.payload, leaseToJson(nextLease))
      if casRes.ok:
        result = LeaseAcquireResult(status: lasAcquired, lease: nextLease, error: none(RuntimeError))
      elif casRes.error.isSome and casRes.error.get().kind == sekConflict:
        result = LeaseAcquireResult(
          status: lasBusy,
          lease: existing,
          error: some(makeError(ekContract, "errLeaseRefused",
            "Activation lease takeover lost CAS race", id.nodeId))
        )
      else:
        let errVal = if casRes.error.isSome: mapStoreLeaseErr(casRes.error.get(), id.nodeId)
                     else: makeError(ekContract, "errLeaseStoreFailed", "CAS takeover failed", id.nodeId)
        result = LeaseAcquireResult(status: lasError, lease: Lease(), error: some(errVal))
    ,
    release: proc(id: ActivationId, expectedEpoch, nowMs: int64): LeaseOpResult {.gcsafe.} =
      if st.loadJson.isNil or st.compareAndSwapJson.isNil:
        result = LeaseOpResult(ok: false, error: some(makeError(ekContract, "errInvalidLeaseStore",
          "Store lacks required atomic conditional primitives", id.nodeId)))
        return
      let key = leaseKey(id)
      let loadRes = st.loadJson(key, CurrentSchemaVersion)
      if not loadRes.ok:
        if loadRes.error.isSome and loadRes.error.get().kind == sekNotFound:
          result = LeaseOpResult(ok: false, error: some(makeError(ekStale, "errStaleEpoch",
            "Lease not found for activation '" & $id.nodeId & "'", id.nodeId)))
        else:
          let errVal = if loadRes.error.isSome: mapStoreLeaseErr(loadRes.error.get(), id.nodeId)
                       else: makeError(ekContract, "errLeaseStoreFailed", "Failed reading lease", id.nodeId)
          result = LeaseOpResult(ok: false, error: some(errVal))
        return

      let dec = leaseFromJson(loadRes.payload)
      if dec.issue.isSome:
        let iss = dec.issue.get()
        let ek = if iss.clause == "I2/R9": ekVersion else: ekValidation
        result = LeaseOpResult(ok: false, error: some(makeError(ek, iss.code, iss.message, id.nodeId)))
        return

      var existing = dec.lease
      if existing.epoch != expectedEpoch:
        result = LeaseOpResult(ok: false, error: some(makeError(ekStale, "errStaleEpoch",
          "Stale lease epoch: expected " & $expectedEpoch & ", current " & $existing.epoch,
          id.nodeId)))
        return
      if existing.released:
        result = LeaseOpResult(ok: false, error: some(makeError(ekStale, "errStaleEpoch",
          "Lease already released for epoch " & $expectedEpoch, id.nodeId)))
        return

      var releasedLease = existing
      releasedLease.released = true
      let casRes = st.compareAndSwapJson(key, loadRes.payload, leaseToJson(releasedLease))
      if not casRes.ok:
        if casRes.error.isSome and casRes.error.get().kind == sekConflict:
          result = LeaseOpResult(ok: false, error: some(makeError(ekStale, "errStaleEpoch",
            "Lease epoch superseded during release", id.nodeId)))
        else:
          let errVal = if casRes.error.isSome: mapStoreLeaseErr(casRes.error.get(), id.nodeId)
                       else: makeError(ekContract, "errLeaseStoreFailed", "Lease release CAS failed", id.nodeId)
          result = LeaseOpResult(ok: false, error: some(errVal))
        return

      if isLeaseExpired(existing, nowMs):
        # C2.5 : libération écrite à l'expiration, publication refusée comme ekStale
        result = LeaseOpResult(ok: false, error: some(makeError(ekStale, "errStaleEpoch",
          "Lease expired at " & $existing.expiresAtMs & "ms (now=" & $nowMs & "ms)", id.nodeId)))
        return

      result = LeaseOpResult(ok: true, error: none(RuntimeError))
    ,
    read: proc(id: ActivationId): LeaseReadResult {.gcsafe.} =
      if st.loadJson.isNil:
        result = LeaseReadResult(found: false, lease: Lease(), error: some(makeError(ekContract,
          "errInvalidLeaseStore", "Store.loadJson is nil", id.nodeId)))
        return
      let key = leaseKey(id)
      let loadRes = st.loadJson(key, CurrentSchemaVersion)
      if not loadRes.ok:
        if loadRes.error.isSome and loadRes.error.get().kind == sekNotFound:
          result = LeaseReadResult(found: false, lease: Lease(), error: none(RuntimeError))
        else:
          let errVal = if loadRes.error.isSome: mapStoreLeaseErr(loadRes.error.get(), id.nodeId)
                       else: makeError(ekContract, "errLeaseStoreFailed", "Failed reading lease", id.nodeId)
          result = LeaseReadResult(found: false, lease: Lease(), error: some(errVal))
        return
      let dec = leaseFromJson(loadRes.payload)
      if dec.issue.isSome:
        let iss = dec.issue.get()
        let ek = if iss.clause == "I2/R9": ekVersion else: ekValidation
        result = LeaseReadResult(found: false, lease: Lease(),
          error: some(makeError(ek, iss.code, iss.message, id.nodeId)))
        return
      result = LeaseReadResult(found: true, lease: dec.lease, error: none(RuntimeError))
  )
