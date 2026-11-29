## Comptabilité injectable atomique en micro-USD par AttemptId (C5, AC5.1, AC5.2, I3, R12, SI-15).
import std/[atomics, locks, json, options, tables, hashes, strutils, algorithm]
import ./[ids, types]

const
  NumAccountingShards* = 16

type
  AccountingStatus* = enum
    asReserved = "reserved"
    asSettled = "settled"
    asUnknown = "unknown"
    asReleased = "released"

  AccountingRecord* = object
    attemptId*: AttemptId
    scope*: AccountingScope
    status*: AccountingStatus
    reservedMicroUsd*: int64
    settledMicroUsd*: Option[int64] # none = non réglé, distinct de some(0'i64)
    usage*: JsonNode

  AccountingShard = object
    lock: Lock
    initialized: bool
    records: Table[string, AccountingRecord]

  MemoryAccountingLedgerObj = object
    capMicroUsd: Option[int64]
    committedMicroUsd: Atomic[int64]
    spentMicroUsd: Atomic[int64]
    reservedMicroUsd: Atomic[int64]
    unknownHeldMicroUsd: Atomic[int64]
    settledCount: Atomic[int]
    unknownCount: Atomic[int]
    releasedCount: Atomic[int]
    shards: array[NumAccountingShards, AccountingShard]

  MemoryAccountingLedger* = ref MemoryAccountingLedgerObj

proc `=destroy`(st: MemoryAccountingLedgerObj) =
  for i in 0 ..< NumAccountingShards:
    if st.shards[i].initialized:
      deinitLock(st.shards[i].lock)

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

proc attemptKey*(id: AttemptId): string =
  ## Construit une clé canonique injective pour un AttemptId (C5.2, C2.8).
  result = encodeSeg($id.runId) & "/" & encodeSeg($id.nodeId) & "/" &
    encodeSeg(id.branch) & "/" & $id.attempt

proc shardIndex(key: string): int =
  let h = hash(key)
  let raw = if h == low(Hash): 0 else: abs(int(h))
  result = raw mod NumAccountingShards

proc validateAttemptId(id: AttemptId): Option[RuntimeError] =
  if id.runId.isEmpty() or id.nodeId.isEmpty():
    result = some(makeError(ekValidation, "errInvalidAttemptId",
      "AttemptId requires non-empty runId and nodeId", id.nodeId))
  else:
    result = none(RuntimeError)

proc accountingRecordToJson*(rec: AccountingRecord): JsonNode =
  ## Sérialise un AccountingRecord en JSON canonique trié (R12, AC5.2).
  var obj = newJObject()
  var aidObj = newJObject()
  aidObj["attempt"] = %int64(rec.attemptId.attempt)
  aidObj["branch"] = %rec.attemptId.branch
  aidObj["nodeId"] = rec.attemptId.nodeId.toJson()
  aidObj["runId"] = rec.attemptId.runId.toJson()
  var scopeObj = newJObject()
  scopeObj["runId"] = rec.scope.runId.toJson()
  if rec.scope.subgraphId.isSome:
    scopeObj["subgraphId"] = %rec.scope.subgraphId.get()
  else:
    scopeObj["subgraphId"] = newJNull()
  obj["attemptId"] = canonicalJson(aidObj)
  obj["reservedMicroUsd"] = %rec.reservedMicroUsd
  obj["scope"] = canonicalJson(scopeObj)
  if rec.settledMicroUsd.isSome:
    obj["settledMicroUsd"] = %rec.settledMicroUsd.get()
  else:
    obj["settledMicroUsd"] = newJNull()
  obj["status"] = %($rec.status)
  obj["usage"] = if rec.usage.isNil: newJNull() else: canonicalJson(rec.usage)
  result = canonicalJson(obj)

proc accountingSnapshotToJson*(snap: AccountingSnapshot): JsonNode =
  ## Sérialise un AccountingSnapshot en JSON canonique trié (R12).
  var obj = newJObject()
  if snap.capMicroUsd.isSome:
    obj["capMicroUsd"] = %snap.capMicroUsd.get()
  else:
    obj["capMicroUsd"] = newJNull()
  obj["releasedCount"] = %snap.releasedCount
  obj["reservedMicroUsd"] = %snap.reservedMicroUsd
  obj["settledCount"] = %snap.settledCount
  obj["spentMicroUsd"] = %snap.spentMicroUsd
  obj["unknownCount"] = %snap.unknownCount
  obj["unknownHeldMicroUsd"] = %snap.unknownHeldMicroUsd
  result = canonicalJson(obj)

proc checkReserveIdempotency(existing: AccountingRecord, scope: AccountingScope,
                             est: int64, nodeId: NodeId): tuple[handled: bool, err: Option[RuntimeError]] =
  if existing.status == asReserved:
    if existing.reservedMicroUsd == est and existing.scope == scope:
      result = (true, none(RuntimeError))
    else:
      result = (true, some(makeError(ekContract, "errAccountingConflict",
        "Conflicting reservation for AttemptId '" & attemptKey(existing.attemptId) & "'", nodeId)))
  elif existing.status == asSettled:
    result = (true, none(RuntimeError))
  else:
    result = (true, some(makeError(ekContract, "errAccountingConflict",
      "Cannot reserve AttemptId in status '" & $existing.status & "'", nodeId)))

proc newMemoryAccountingLedger*(capMicroUsd: Option[int64] = none(int64)): MemoryAccountingLedger =
  ## Crée un registre comptable en mémoire atomique en micro-USD avec sharding par verrou (AC5.1).
  var st = MemoryAccountingLedger(capMicroUsd: capMicroUsd)
  st.committedMicroUsd.store(0'i64, moRelaxed)
  st.spentMicroUsd.store(0'i64, moRelaxed)
  st.reservedMicroUsd.store(0'i64, moRelaxed)
  st.unknownHeldMicroUsd.store(0'i64, moRelaxed)
  st.settledCount.store(0, moRelaxed)
  st.unknownCount.store(0, moRelaxed)
  st.releasedCount.store(0, moRelaxed)
  for i in 0 ..< NumAccountingShards:
    initLock(st.shards[i].lock)
    st.shards[i].initialized = true
    st.shards[i].records = initTable[string, AccountingRecord]()
  result = st

proc reserveLedger*(st: MemoryAccountingLedger, id: AttemptId, scope: AccountingScope,
                    estimateMicroUsd: int64): Option[RuntimeError] {.gcsafe.} =
  ## Réserve atomiquement estimateMicroUsd pour un AttemptId sans verrou global (AC5.1).
  if st.isNil:
    result = some(makeError(ekContract, "errMissingAccountingLedger",
      "Accounting ledger is nil", id.nodeId))
    return
  let idErr = validateAttemptId(id)
  if idErr.isSome:
    result = idErr
    return
  if estimateMicroUsd < 0'i64:
    result = some(makeError(ekBudget, "errInvalidEstimate",
      "Estimated micro-USD must be >= 0", id.nodeId))
    return

  let key = attemptKey(id)
  let sIdx = shardIndex(key)

  acquire(st.shards[sIdx].lock)
  var alreadyExists = false
  var existingRec: AccountingRecord
  try:
    if st.shards[sIdx].records.hasKey(key):
      alreadyExists = true
      existingRec = st.shards[sIdx].records[key]
  finally:
    release(st.shards[sIdx].lock)

  if alreadyExists:
    let idem = checkReserveIdempotency(existingRec, scope, estimateMicroUsd, id.nodeId)
    result = idem.err
    return

  var cur = st.committedMicroUsd.load(moAcquire)
  while true:
    if estimateMicroUsd > high(int64) - cur:
      result = some(makeError(ekBudget, "errBudgetExceeded",
        "Accounting micro-USD commitment overflow", id.nodeId))
      return
    let nextVal = cur + estimateMicroUsd
    if st.capMicroUsd.isSome and nextVal > st.capMicroUsd.get():
      result = some(makeError(ekBudget, "errBudgetExceeded",
        "Micro-USD budget cap exceeded (" & $nextVal & " > " & $st.capMicroUsd.get() & ")", id.nodeId))
      return
    if st.committedMicroUsd.compareExchange(cur, nextVal, moAcquireRelease, moAcquire):
      break

  var committedNew = false
  acquire(st.shards[sIdx].lock)
  try:
    if st.shards[sIdx].records.hasKey(key):
      existingRec = st.shards[sIdx].records[key]
      alreadyExists = true
    else:
      st.shards[sIdx].records[key] = AccountingRecord(
        attemptId: id,
        scope: scope,
        status: asReserved,
        reservedMicroUsd: estimateMicroUsd,
        settledMicroUsd: none(int64),
        usage: newJNull()
      )
      committedNew = true
  finally:
    release(st.shards[sIdx].lock)

  if not committedNew:
    discard st.committedMicroUsd.fetchAdd(-estimateMicroUsd, moRelease)
    let idem = checkReserveIdempotency(existingRec, scope, estimateMicroUsd, id.nodeId)
    result = idem.err
    return

  discard st.reservedMicroUsd.fetchAdd(estimateMicroUsd, moRelaxed)
  result = none(RuntimeError)

proc settleLedger*(st: MemoryAccountingLedger, id: AttemptId, scope: AccountingScope,
                   actualMicroUsd: int64, usage: JsonNode): Option[RuntimeError] {.gcsafe.} =
  ## Règle une réservation existante avec le coût réel en micro-USD (C5.2, C5.4).
  if st.isNil:
    result = some(makeError(ekContract, "errMissingAccountingLedger",
      "Accounting ledger is nil", id.nodeId))
    return
  let idErr = validateAttemptId(id)
  if idErr.isSome:
    result = idErr
    return
  if actualMicroUsd < 0'i64:
    result = some(makeError(ekBudget, "errInvalidUsageCost",
      "Actual micro-USD cost must be >= 0", id.nodeId))
    return

  let key = attemptKey(id)
  let sIdx = shardIndex(key)
  let cleanUsage = if usage.isNil: newJNull() else: canonicalJson(usage)

  acquire(st.shards[sIdx].lock)
  try:
    if not st.shards[sIdx].records.hasKey(key):
      result = some(makeError(ekContract, "errAccountingMissingReservation",
        "No reservation found for AttemptId '" & key & "'", id.nodeId))
      return
    var rec = st.shards[sIdx].records[key]
    if rec.status == asSettled:
      if rec.settledMicroUsd == some(actualMicroUsd) and rec.scope == scope:
        result = none(RuntimeError)
      else:
        result = some(makeError(ekContract, "errAccountingConflict",
          "Conflicting settle for AttemptId '" & key & "'", id.nodeId))
      return
    if rec.status != asReserved:
      result = some(makeError(ekContract, "errInvalidAccountingTransition",
        "Cannot settle AttemptId from status '" & $rec.status & "'", id.nodeId))
      return

    let prevReserved = rec.reservedMicroUsd
    let delta = actualMicroUsd - prevReserved
    if delta > 0'i64:
      let curCom = st.committedMicroUsd.load(moAcquire)
      if delta > high(int64) - curCom:
        result = some(makeError(ekBudget, "errBudgetExceeded",
          "Accounting micro-USD commitment overflow on settle", id.nodeId))
        return

    rec.status = asSettled
    rec.settledMicroUsd = some(actualMicroUsd)
    rec.usage = cleanUsage
    st.shards[sIdx].records[key] = rec

    let prevCommitted = st.committedMicroUsd.fetchAdd(delta, moAcquireRelease)
    discard st.reservedMicroUsd.fetchAdd(-prevReserved, moRelaxed)
    discard st.spentMicroUsd.fetchAdd(actualMicroUsd, moRelaxed)
    discard st.settledCount.fetchAdd(1, moRelaxed)
    let afterCommitted = prevCommitted + delta
    if st.capMicroUsd.isSome and afterCommitted > st.capMicroUsd.get():
      result = some(makeError(ekBudget, "errBudgetExceeded",
        "Actual micro-USD spend exceeded cap (" & $afterCommitted & " > " & $st.capMicroUsd.get() & ")",
        id.nodeId))
      return
    result = none(RuntimeError)
  finally:
    release(st.shards[sIdx].lock)

proc markUnknownLedger*(st: MemoryAccountingLedger, id: AttemptId,
                        scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
  ## Marque une tentative comme issue inconnue sans deviner ni mettre zéro (C5.4, AC5.2).
  if st.isNil:
    result = some(makeError(ekContract, "errMissingAccountingLedger",
      "Accounting ledger is nil", id.nodeId))
    return
  let idErr = validateAttemptId(id)
  if idErr.isSome:
    result = idErr
    return

  let key = attemptKey(id)
  let sIdx = shardIndex(key)

  acquire(st.shards[sIdx].lock)
  try:
    if not st.shards[sIdx].records.hasKey(key):
      result = some(makeError(ekContract, "errAccountingMissingReservation",
        "No reservation found for AttemptId '" & key & "'", id.nodeId))
      return
    var rec = st.shards[sIdx].records[key]
    if rec.status == asUnknown:
      if rec.scope == scope:
        result = none(RuntimeError)
      else:
        result = some(makeError(ekContract, "errAccountingConflict",
          "Conflicting scope on markUnknown for '" & key & "'", id.nodeId))
      return
    if rec.status != asReserved:
      result = some(makeError(ekContract, "errInvalidAccountingTransition",
        "Cannot markUnknown from status '" & $rec.status & "'", id.nodeId))
      return

    let held = rec.reservedMicroUsd
    rec.status = asUnknown
    rec.settledMicroUsd = none(int64)
    st.shards[sIdx].records[key] = rec
    discard st.reservedMicroUsd.fetchAdd(-held, moRelaxed)
    discard st.unknownHeldMicroUsd.fetchAdd(held, moRelaxed)
    discard st.unknownCount.fetchAdd(1, moRelaxed)
    result = none(RuntimeError)
  finally:
    release(st.shards[sIdx].lock)

proc releaseBeforeSendLedger*(st: MemoryAccountingLedger, id: AttemptId,
                              scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
  ## Annule une réservation avant émission (ex. bail refusé) en restaurant le plafond (C5.4).
  if st.isNil:
    result = some(makeError(ekContract, "errMissingAccountingLedger",
      "Accounting ledger is nil", id.nodeId))
    return
  let idErr = validateAttemptId(id)
  if idErr.isSome:
    result = idErr
    return

  let key = attemptKey(id)
  let sIdx = shardIndex(key)

  acquire(st.shards[sIdx].lock)
  try:
    if not st.shards[sIdx].records.hasKey(key):
      result = some(makeError(ekContract, "errAccountingMissingReservation",
        "No reservation found for AttemptId '" & key & "'", id.nodeId))
      return
    var rec = st.shards[sIdx].records[key]
    if rec.status == asReleased:
      if rec.scope == scope:
        result = none(RuntimeError)
      else:
        result = some(makeError(ekContract, "errAccountingConflict",
          "Conflicting scope on releaseBeforeSend for '" & key & "'", id.nodeId))
      return
    if rec.status != asReserved:
      result = some(makeError(ekContract, "errInvalidAccountingTransition",
        "Cannot releaseBeforeSend from status '" & $rec.status & "'", id.nodeId))
      return

    let relAmt = rec.reservedMicroUsd
    rec.status = asReleased
    rec.settledMicroUsd = none(int64)
    st.shards[sIdx].records[key] = rec
    discard st.reservedMicroUsd.fetchAdd(-relAmt, moAcquireRelease)
    discard st.committedMicroUsd.fetchAdd(-relAmt, moAcquireRelease)
    discard st.releasedCount.fetchAdd(1, moRelaxed)
    result = none(RuntimeError)
  finally:
    release(st.shards[sIdx].lock)

proc snapshotLedger*(st: MemoryAccountingLedger): AccountingSnapshot {.gcsafe.} =
  ## Retourne une photographie atomique des compteurs en micro-USD.
  if st.isNil:
    result = AccountingSnapshot()
    return
  result = AccountingSnapshot(
    capMicroUsd: st.capMicroUsd,
    spentMicroUsd: st.spentMicroUsd.load(moAcquire),
    reservedMicroUsd: st.reservedMicroUsd.load(moAcquire),
    unknownHeldMicroUsd: st.unknownHeldMicroUsd.load(moAcquire),
    settledCount: st.settledCount.load(moAcquire),
    unknownCount: st.unknownCount.load(moAcquire),
    releasedCount: st.releasedCount.load(moAcquire)
  )

proc getRecord*(st: MemoryAccountingLedger, id: AttemptId): Option[AccountingRecord] {.gcsafe.} =
  ## Lit l'enregistrement comptable associé à un AttemptId (lecture seule).
  if st.isNil:
    result = none(AccountingRecord)
    return
  let key = attemptKey(id)
  let sIdx = shardIndex(key)
  acquire(st.shards[sIdx].lock)
  try:
    if st.shards[sIdx].records.hasKey(key):
      result = some(st.shards[sIdx].records[key])
    else:
      result = none(AccountingRecord)
  finally:
    release(st.shards[sIdx].lock)

proc allRecords*(st: MemoryAccountingLedger): seq[AccountingRecord] {.gcsafe.} =
  ## Retourne tous les enregistrements comptables triés par clé canonique (R12).
  if st.isNil:
    result = @[]
    return
  var pairs: seq[tuple[key: string, rec: AccountingRecord]] = @[]
  for i in 0 ..< NumAccountingShards:
    acquire(st.shards[i].lock)
    try:
      for k, v in st.shards[i].records.pairs:
        pairs.add((key: k, rec: v))
    finally:
      release(st.shards[i].lock)
  sort(pairs, proc(a, b: tuple[key: string, rec: AccountingRecord]): int = cmp(a.key, b.key))
  var res = newSeq[AccountingRecord](pairs.len)
  for i in 0 ..< pairs.len:
    res[i] = pairs[i].rec
  result = res

proc asSink*(ledger: MemoryAccountingLedger): AccountingSink =
  ## Expose un MemoryAccountingLedger sous forme d'interface closure AccountingSink (I1, C5.1).
  let captured = ledger
  result = AccountingSink(
    reserve: proc(id: AttemptId, scope: AccountingScope, estimateMicroUsd: int64): Option[RuntimeError] {.gcsafe.} =
      result = reserveLedger(captured, id, scope, estimateMicroUsd)
    ,
    settle: proc(id: AttemptId, scope: AccountingScope, actualMicroUsd: int64, usage: JsonNode): Option[RuntimeError] {.gcsafe.} =
      result = settleLedger(captured, id, scope, actualMicroUsd, usage)
    ,
    markUnknown: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
      result = markUnknownLedger(captured, id, scope)
    ,
    releaseBeforeSend: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
      result = releaseBeforeSendLedger(captured, id, scope)
    ,
    snapshot: proc(): AccountingSnapshot {.gcsafe.} =
      result = snapshotLedger(captured)
  )

proc newMemoryAccountingSink*(capMicroUsd: Option[int64] = none(int64)): AccountingSink =
  ## Construit un AccountingSink en mémoire atomique en micro-USD (C5.1, AC5.1).
  result = newMemoryAccountingLedger(capMicroUsd).asSink()

proc noopAccountingSink*(): AccountingSink =
  ## Construit un AccountingSink neutre sans effet pour les exécutions sans plafond (I1).
  result = AccountingSink(
    reserve: proc(id: AttemptId, scope: AccountingScope, estimateMicroUsd: int64): Option[RuntimeError] {.gcsafe.} =
      discard id
      discard scope
      discard estimateMicroUsd
      result = none(RuntimeError)
    ,
    settle: proc(id: AttemptId, scope: AccountingScope, actualMicroUsd: int64, usage: JsonNode): Option[RuntimeError] {.gcsafe.} =
      discard id
      discard scope
      discard actualMicroUsd
      discard usage
      result = none(RuntimeError)
    ,
    markUnknown: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
      discard id
      discard scope
      result = none(RuntimeError)
    ,
    releaseBeforeSend: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
      discard id
      discard scope
      result = none(RuntimeError)
    ,
    snapshot: proc(): AccountingSnapshot {.gcsafe.} =
      result = AccountingSnapshot(capMicroUsd: none(int64))
  )
