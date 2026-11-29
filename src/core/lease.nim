## Baux atomiques d'activation, epochs monotones et contrat LeaseStore (C2, C-VER-1, I2, I7, R12).
import std/[json, options, tables, locks, strutils]
import ./[ids, types]

const DefaultLeaseTtlMs* = 30_000'i64

type
  MemoryLeaseState = ref object
    lock: Lock
    leases: Table[string, Lease]

proc encodeSeg(s: string): string =
  if s.len == 0:
    result = "_empty"
    return
  var buf = newStringOfCap(s.len)
  for ch in s:
    if ch in {'A'..'Z', 'a'..'z', '0'..'9', '-'}:
      buf.add(ch)
    else:
      buf.add('_')
      buf.add(toHex(ord(ch), 2))
  result = buf

proc leaseKey*(id: ActivationId): string =
  ## Construit une clé Store canonique, injective et sûre pour une activation (C2.8).
  result = "leases/" & encodeSeg($id.runId) & "/" & encodeSeg($id.nodeId) & "/" &
    encodeSeg(id.branch) & "/attempt_" & $id.attempt & ".json"

proc activationIdToJson*(id: ActivationId): JsonNode =
  ## Sérialise un ActivationId en JSON canonique trié (R12, C2.8).
  var obj = newJObject()
  obj["attempt"] = %int64(id.attempt)
  obj["branch"] = %id.branch
  obj["nodeId"] = id.nodeId.toJson()
  obj["runId"] = id.runId.toJson()
  result = canonicalJson(obj)

proc activationIdFromJson*(node: JsonNode): tuple[id: ActivationId, issue: Option[ValidationIssue]] =
  ## Décode un ActivationId depuis JSON en mode fermé (D6).
  var zeroId = ActivationId()
  if node.isNil or node.kind != JObject:
    result = (zeroId, some(makeIssue("C2.8", "errInvalidActivationId", "ActivationId must be a JSON object")))
    return
  if not node.hasKey("runId") or node["runId"].kind != JString or node["runId"].getStr().len == 0 or
     not node.hasKey("nodeId") or node["nodeId"].kind != JString or node["nodeId"].getStr().len == 0 or
     not node.hasKey("branch") or node["branch"].kind != JString or
     not node.hasKey("attempt") or node["attempt"].kind != JInt:
    result = (zeroId, some(makeIssue("C2.8", "errInvalidActivationId", "ActivationId missing or invalid fields")))
    return
  let attVal = node["attempt"].getBiggestInt()
  if attVal < 0 or attVal > int64(high(Natural)):
    result = (zeroId, some(makeIssue("C2.8", "errInvalidActivationId", "ActivationId.attempt out of range")))
    return
  result = (ActivationId(
    runId: RunId(node["runId"].getStr()),
    nodeId: NodeId(node["nodeId"].getStr()),
    branch: node["branch"].getStr(),
    attempt: Natural(attVal)
  ), none(ValidationIssue))

proc leaseToJson*(lease: Lease): JsonNode =
  ## Sérialise un Lease en JSON canonique versionné (I2, R12, C2.8).
  var obj = newJObject()
  obj["acquiredAtMs"] = %lease.acquiredAtMs
  obj["activationId"] = activationIdToJson(lease.activationId)
  obj["epoch"] = %lease.epoch
  obj["expiresAtMs"] = %lease.expiresAtMs
  obj["released"] = %lease.released
  obj["schemaVersion"] = %CurrentSchemaVersion
  result = canonicalJson(obj)

proc leaseFromJson*(node: JsonNode): tuple[lease: Lease, issue: Option[ValidationIssue]] =
  ## Décode un Lease depuis JSON en vérifiant schemaVersion (I2, R9, C2.8).
  var zeroLease = Lease()
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome:
    result = (zeroLease, verIssue)
    return
  if not node.hasKey("activationId") or
     not node.hasKey("epoch") or node["epoch"].kind != JInt or
     not node.hasKey("acquiredAtMs") or node["acquiredAtMs"].kind != JInt or
     not node.hasKey("expiresAtMs") or node["expiresAtMs"].kind != JInt or
     not node.hasKey("released") or node["released"].kind != JBool:
    result = (zeroLease, some(makeIssue("C2.8", "errInvalidLease", "Lease missing required fields")))
    return
  let aidRes = activationIdFromJson(node["activationId"])
  if aidRes.issue.isSome:
    result = (zeroLease, aidRes.issue)
    return
  let epochVal = node["epoch"].getBiggestInt()
  if epochVal < 1:
    result = (zeroLease, some(makeIssue("C2.8", "errInvalidLease", "Lease.epoch must be >= 1")))
    return
  result = (Lease(
    activationId: aidRes.id,
    epoch: epochVal,
    acquiredAtMs: node["acquiredAtMs"].getBiggestInt(),
    expiresAtMs: node["expiresAtMs"].getBiggestInt(),
    released: node["released"].getBool()
  ), none(ValidationIssue))

proc isLeaseExpired*(lease: Lease, nowMs: int64): bool =
  ## Indique si un bail a atteint ou dépassé sa date d'expiration selon Clock injectée (C2.4).
  result = nowMs >= lease.expiresAtMs

proc newMemoryLeaseStore*(): LeaseStore =
  ## Construit un LeaseStore en mémoire protégé par std/locks pour le noyau autonome (I3, C2).
  var st = MemoryLeaseState(leases: initTable[string, Lease]())
  initLock(st.lock)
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
      let key = leaseKey(id)
      acquire(st.lock)
      try:
        if st.leases.hasKey(key):
          let existing = st.leases[key]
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
          st.leases[key] = nextLease
          result = LeaseAcquireResult(status: lasAcquired, lease: nextLease, error: none(RuntimeError))
        else:
          let initLease = Lease(
            activationId: id,
            epoch: 1'i64,
            acquiredAtMs: nowMs,
            expiresAtMs: nowMs + ttlMs,
            released: false
          )
          st.leases[key] = initLease
          result = LeaseAcquireResult(status: lasAcquired, lease: initLease, error: none(RuntimeError))
      finally:
        release(st.lock)
    ,
    release: proc(id: ActivationId, expectedEpoch, nowMs: int64): LeaseOpResult {.gcsafe.} =
      let key = leaseKey(id)
      acquire(st.lock)
      try:
        if not st.leases.hasKey(key):
          result = LeaseOpResult(
            ok: false,
            error: some(makeError(ekStale, "errStaleEpoch",
              "Lease not found for activation '" & $id.nodeId & "'", id.nodeId))
          )
          return
        var existing = st.leases[key]
        if existing.epoch != expectedEpoch:
          result = LeaseOpResult(
            ok: false,
            error: some(makeError(ekStale, "errStaleEpoch",
              "Stale lease epoch: expected " & $expectedEpoch & ", current " & $existing.epoch,
              id.nodeId))
          )
          return
        if existing.released:
          result = LeaseOpResult(
            ok: false,
            error: some(makeError(ekStale, "errStaleEpoch",
              "Lease already released for epoch " & $expectedEpoch, id.nodeId))
          )
          return
        existing.released = true
        st.leases[key] = existing
        if isLeaseExpired(existing, nowMs):
          # C2.5 : libération écrite à l'expiration, publication refusée comme ekStale
          result = LeaseOpResult(
            ok: false,
            error: some(makeError(ekStale, "errStaleEpoch",
              "Lease expired at " & $existing.expiresAtMs & "ms (now=" & $nowMs & "ms)",
              id.nodeId))
          )
          return
        result = LeaseOpResult(ok: true, error: none(RuntimeError))
      finally:
        release(st.lock)
    ,
    read: proc(id: ActivationId): LeaseReadResult {.gcsafe.} =
      let key = leaseKey(id)
      acquire(st.lock)
      try:
        if st.leases.hasKey(key):
          result = LeaseReadResult(found: true, lease: st.leases[key], error: none(RuntimeError))
        else:
          result = LeaseReadResult(found: false, lease: Lease(), error: none(RuntimeError))
      finally:
        release(st.lock)
  )

proc acquireActivationLease*(ls: LeaseStore, id: ActivationId, nowMs, ttlMs: int64):
    tuple[ok: bool, lease: Lease, err: Option[RuntimeError]] =
  ## Acquiert un bail atomique avant exécution ou échoue fermement (C2.1, C2.2).
  if ls.acquire.isNil:
    result = (false, Lease(), some(makeError(ekContract, "errInvalidLeaseStore",
      "LeaseStore.acquire callback is nil", id.nodeId)))
    return
  let res = ls.acquire(id, nowMs, ttlMs)
  if res.status == lasAcquired:
    result = (true, res.lease, none(RuntimeError))
  else:
    let errVal = if res.error.isSome: res.error.get()
                 else: makeError(ekContract, "errLeaseRefused", "Activation lease refused", id.nodeId)
    result = (false, res.lease, some(errVal))

proc verifyAndReleaseLease*(ls: LeaseStore, lease: Lease, nowMs: int64): Option[RuntimeError] =
  ## Vérifie la fraîcheur de l'epoch et libère le bail à la publication (C2.3, C2.4, C2.5).
  if ls.release.isNil:
    result = some(makeError(ekContract, "errInvalidLeaseStore",
      "LeaseStore.release callback is nil", lease.activationId.nodeId))
    return
  let res = ls.release(lease.activationId, lease.epoch, nowMs)
  if res.ok:
    result = none(RuntimeError)
  elif res.error.isSome:
    result = res.error
  else:
    result = some(makeError(ekStale, "errStaleEpoch",
      "Lease release failed due to stale epoch", lease.activationId.nodeId))
