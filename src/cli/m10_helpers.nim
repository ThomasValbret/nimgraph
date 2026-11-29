## Aides CLI M10 : Store fichier, bail persistant, horloge murale, port humain et confirmation hôte injectée (C2.4, C2.7, C9.2, C9.3, C9.4).
import std/[json, locks, options, os, strutils, times]
import ../core/[ids, types]
import ../store/store except canonicalJson, toCanonicalJsonString
import ../roles/lease_store

type
  CliStoreSetup* = object
    ok*: bool
    error*: string
    store*: Option[Store]
    leaseStore*: Option[LeaseStore]

  WallClockStateObj = object
    lock: Lock
    initialized: bool
    lastMs: int64
    offsetMs: int64

  WallClockState = ref WallClockStateObj

proc `=destroy`(s: WallClockStateObj) =
  if s.initialized:
    deinitLock(s.lock)

proc newWallClock*(offsetMs: int64 = 0'i64): Clock =
  ## Construit une horloge murale monotone avec décalage optionnel en millisecondes pour baux C2 (I7, C2.4).
  var st = WallClockState(lastMs: 0'i64, offsetMs: offsetMs)
  initLock(st.lock)
  st.initialized = true
  let captured = st
  result = Clock(
    nowMs: proc(): int64 {.gcsafe.} =
      let raw = int64(epochTime() * 1000.0) + captured.offsetMs
      acquire(captured.lock)
      try:
        if raw <= captured.lastMs:
          captured.lastMs = captured.lastMs + 1'i64
        else:
          captured.lastMs = raw
        result = captured.lastMs
      finally:
        release(captured.lock)
  )

proc safeSegment(s: string): string =
  ## Encode injectivement un segment de clé Store sûr (caractères hors [A-Za-z0-9_.-] en _xx).
  var acc = ""
  for ch in s:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_', '-'}:
      acc.add(ch)
    else:
      acc.add("." & toHex(ord(ch), 2).toLowerAscii())
  result = acc

proc humanInputKey*(runId: RunId, nodeId: NodeId): string =
  ## Clé Store canonique d'une entrée humaine identifiée par (RunId, NodeId) (C9.2).
  result = "human/" & safeSegment($runId) & "/" & safeSegment($nodeId) & ".json"

proc setupCliStore*(storeDir: string): CliStoreSetup =
  ## Ouvre le Store fichier de --store-dir et le LeaseStore atomique associé (C2.7).
  if storeDir.len == 0:
    return CliStoreSetup(ok: true)
  try:
    createDir(storeDir)
  except CatchableError as e:
    return CliStoreSetup(ok: false, error: "Cannot create --store-dir '" & storeDir & "': " & e.msg)
  let st = newFileStore(storeDir)
  result = CliStoreSetup(ok: true, store: some(st), leaseStore: some(newStoreLeaseStore(st)))

proc loadHumanInputFile(path: string): tuple[ok: bool, doc: JsonNode, error: string] =
  if not fileExists(path):
    return (false, nil, "Human input file not found: " & path)
  var doc: JsonNode = nil
  try:
    doc = parseJson(readFile(path))
  except CatchableError as e:
    return (false, nil, "Invalid JSON in human input '" & path & "': " & e.msg)
  if doc.kind != JObject or not doc.hasKey("schemaVersion") or doc["schemaVersion"].kind != JString or
     doc["schemaVersion"].getStr() != CurrentSchemaVersion:
    return (false, nil, "Human input requires schemaVersion '" & CurrentSchemaVersion & "'")
  for k in ["runId", "nodeId"]:
    if not doc.hasKey(k) or doc[k].kind != JString or doc[k].getStr().len == 0:
      return (false, nil, "Human input requires non-empty string '" & k & "'")
  if not doc.hasKey("payload") or doc["payload"].kind == JNull:
    return (false, nil, "Human input requires a 'payload'")
  result = (true, doc, "")

proc newCliHumanPort*(st: Option[Store], inputPath: string, hostConfirm: string):
    tuple[ok: bool, port: Option[HumanInputPort], error: string] =
  ## Construit le HumanInputPort : entrées lues dans le Store par (RunId, NodeId), confirmation hôte optionnelle (C9.2-C9.4).
  var memDoc: JsonNode = nil
  if inputPath.len > 0:
    let ld = loadHumanInputFile(inputPath)
    if not ld.ok:
      return (false, none(HumanInputPort), ld.error)
    memDoc = ld.doc
    if st.isSome:
      let key = humanInputKey(RunId(ld.doc["runId"].getStr()), NodeId(ld.doc["nodeId"].getStr()))
      let sv = st.get().saveJson(key, ld.doc)
      if not sv.ok:
        let msg = if sv.error.isSome: sv.error.get().message else: "Failed storing human input"
        return (false, none(HumanInputPort), msg)
  if st.isNone and memDoc.isNil and hostConfirm.len == 0:
    return (true, none(HumanInputPort), "")
  let store = st
  let doc = memDoc
  var port = HumanInputPort(
    poll: proc(runId: RunId, nodeId: NodeId): HumanInputResult {.gcsafe.} =
      if store.isSome:
        let lr = store.get().loadJson(humanInputKey(runId, nodeId), CurrentSchemaVersion)
        if lr.ok and not lr.payload.isNil and lr.payload.kind == JObject and lr.payload.hasKey("payload"):
          return HumanInputResult(found: true, payload: lr.payload["payload"])
        if lr.error.isSome and lr.error.get().kind != sekNotFound:
          return HumanInputResult(error: some(makeError(ekContract, "errHumanInputStore",
            lr.error.get().message, nodeId)))
        return HumanInputResult(found: false)
      if not doc.isNil and doc["runId"].getStr() == $runId and doc["nodeId"].getStr() == $nodeId:
        return HumanInputResult(found: true, payload: doc["payload"])
      result = HumanInputResult(found: false)
  )
  if hostConfirm.len > 0:
    let approve = (hostConfirm == "approve")
    port.confirm = proc(runId: RunId, nodeId: NodeId, payload: JsonNode): HumanConfirmResult {.gcsafe.} =
      result = HumanConfirmResult(approved: approve,
        reason: (if approve: "approved by host" else: "denied by injected host policy"))
  result = (true, some(port), "")
