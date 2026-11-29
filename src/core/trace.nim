## Enregistrement et sérialisation déterministe des traces d'exécution (I2, I4, R12, R28).
import std/[json, options, algorithm]
import ./[ids, types]

type
  TraceEventKind* = enum
    teRunStart = "run_start"
    teStepStart = "step_start"
    teNodeStart = "node_start"
    teNodeFinish = "node_finish"
    teDeltaApplied = "delta_applied"
    teEnvelopeSent = "envelope_sent"
    teEnvelopeDelivered = "envelope_delivered"
    teInfo = "info"
    teError = "error"
    teCheckpoint = "checkpoint"
    teRunEnd = "run_end"

  TraceRecord* = object
    seq*: int64
    step*: int
    timestampMs*: int64
    kind*: TraceEventKind
    nodeId*: NodeId
    details*: JsonNode

  TraceFile* = object
    schemaVersion*: string
    runId*: RunId
    graphId*: string
    graphHash*: string
    initialState*: JsonNode
    finalState*: JsonNode
    records*: seq[TraceRecord]
    infoEvents*: seq[InfoEvent]
    status*: RunStatus
    error*: Option[RuntimeError]
    meta*: JsonNode

proc parseTraceEventKind*(s: string): Option[TraceEventKind] =
  ## Parse strictement un TraceEventKind.
  case s
  of "run_start": result = some(teRunStart)
  of "step_start": result = some(teStepStart)
  of "node_start": result = some(teNodeStart)
  of "node_finish": result = some(teNodeFinish)
  of "delta_applied": result = some(teDeltaApplied)
  of "envelope_sent": result = some(teEnvelopeSent)
  of "envelope_delivered": result = some(teEnvelopeDelivered)
  of "info": result = some(teInfo)
  of "error": result = some(teError)
  of "checkpoint": result = some(teCheckpoint)
  of "run_end": result = some(teRunEnd)
  else: result = none(TraceEventKind)

proc traceRecordToJson*(r: TraceRecord): JsonNode =
  ## Sérialise un TraceRecord en JSON canonique (R12).
  var obj = newJObject()
  obj["details"] = canonicalJson(r.details)
  obj["kind"] = %($r.kind)
  obj["nodeId"] = r.nodeId.toJson()
  obj["seq"] = %r.seq
  obj["step"] = %r.step
  obj["timestampMs"] = %r.timestampMs
  result = canonicalJson(obj)

proc traceRecordFromJson*(node: JsonNode): tuple[record: TraceRecord, issue: Option[ValidationIssue]] =
  ## Décode un TraceRecord depuis JSON en mode fermé (D6).
  var zeroR = TraceRecord()
  if node.isNil or node.kind != JObject:
    result = (zeroR, some(makeIssue("R28", "errMalformedTraceRecord", "TraceRecord must be a JSON object")))
    return
  if not node.hasKey("seq") or node["seq"].kind != JInt or
     not node.hasKey("step") or node["step"].kind != JInt or
     not node.hasKey("kind") or node["kind"].kind != JString:
    result = (zeroR, some(makeIssue("R28", "errMalformedTraceRecord", "TraceRecord missing seq, step, or kind")))
    return
  let kindOpt = parseTraceEventKind(node["kind"].getStr())
  if kindOpt.isNone:
    result = (zeroR, some(makeIssue("R28", "errUnknownTraceEventKind", "Unknown TraceEventKind")))
    return
  var ts = 0'i64
  if node.hasKey("timestampMs"):
    if node["timestampMs"].kind != JInt:
      result = (zeroR, some(makeIssue("R28", "errMalformedTraceRecord", "TraceRecord.timestampMs must be an integer")))
      return
    ts = node["timestampMs"].getBiggestInt()
  var nid = NodeId("")
  if node.hasKey("nodeId"):
    if node["nodeId"].kind != JString:
      result = (zeroR, some(makeIssue("R28", "errMalformedTraceRecord", "TraceRecord.nodeId must be a string")))
      return
    nid = NodeId(node["nodeId"].getStr())
  let detailsVal = if node.hasKey("details"): canonicalJson(node["details"]) else: newJNull()
  result = (TraceRecord(
    seq: node["seq"].getBiggestInt(),
    step: node["step"].getInt(),
    timestampMs: ts,
    kind: kindOpt.get(),
    nodeId: nid,
    details: detailsVal
  ), none(ValidationIssue))

proc traceToJson*(t: TraceFile): JsonNode =
  ## Sérialise une TraceFile en JSON canonique trié et versionné (I2, I4, R12).
  var sortedRecords = t.records
  sort(sortedRecords, proc(a, b: TraceRecord): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.seq, b.seq)
  )
  var sortedInfo = t.infoEvents
  sort(sortedInfo, proc(a, b: InfoEvent): int = cmp(a.seq, b.seq))

  var recArr = newJArray()
  for r in sortedRecords:
    recArr.add(traceRecordToJson(r))
  var infoArr = newJArray()
  for ev in sortedInfo:
    infoArr.add(infoEventToJson(ev))

  var obj = newJObject()
  if t.error.isSome:
    obj["error"] = runtimeErrorToJson(t.error.get())
  else:
    obj["error"] = newJNull()
  obj["finalState"] = canonicalJson(t.finalState)
  obj["graphHash"] = %t.graphHash
  obj["graphId"] = %t.graphId
  obj["infoEvents"] = infoArr
  obj["initialState"] = canonicalJson(t.initialState)
  obj["meta"] = canonicalJson(t.meta)
  obj["records"] = recArr
  obj["runId"] = t.runId.toJson()
  obj["schemaVersion"] = if t.schemaVersion.len > 0: %t.schemaVersion else: %CurrentSchemaVersion
  obj["status"] = %($t.status)
  result = canonicalJson(obj)

proc runtimeErrorFromJson*(node: JsonNode, schemaVersion: string): tuple[err: RuntimeError, issue: Option[ValidationIssue]] =
  ## Décode un RuntimeError en rejetant ekStale sur schemaVersion == "1.0" (C-VER-1.2, T2-P2-VER-02).
  var zeroErr = RuntimeError()
  let baseRes = types.runtimeErrorFromJson(node)
  if baseRes.issue.isSome:
    result = baseRes
    return
  if schemaVersion == "1.0" and baseRes.err.kind == ekStale:
    result = (zeroErr, some(makeIssue("I2/R9", "errVersionFieldMismatch",
      "ErrorKind 'stale' requires schemaVersion '1.1' (rejected on '1.0')")))
    return
  result = baseRes

proc traceFromJson*(node: JsonNode): tuple[trace: TraceFile, issue: Option[ValidationIssue]] =
  ## Décode une TraceFile depuis JSON en vérifiant schemaVersion ("1.0" ou "1.1", I2, R9, R28, C-VER-1).
  var zeroT = TraceFile()
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome:
    result = (zeroT, verIssue)
    return
  let ver = node["schemaVersion"].getStr()
  if not node.hasKey("runId") or node["runId"].kind != JString or
     not node.hasKey("graphId") or node["graphId"].kind != JString or
     not node.hasKey("status") or node["status"].kind != JString or
     not node.hasKey("records") or node["records"].kind != JArray or
     not node.hasKey("initialState") or not (node["initialState"].kind in {JObject, JNull}) or
     not node.hasKey("finalState") or not (node["finalState"].kind in {JObject, JNull}):
    result = (zeroT, some(makeIssue("R28", "errMalformedTraceFile", "TraceFile missing required fields")))
    return
  if ver == "1.0":
    if node["initialState"].kind == JObject and node["initialState"].hasKey("schemaVersion"):
      let initVer = checkStrictSchemaVersion(node["initialState"], "1.0")
      if initVer.isSome:
        result = (zeroT, initVer)
        return
    if node["finalState"].kind == JObject and node["finalState"].hasKey("schemaVersion"):
      let finVer = checkStrictSchemaVersion(node["finalState"], "1.0")
      if finVer.isSome:
        result = (zeroT, finVer)
        return
  let statusOpt = parseRunStatus(node["status"].getStr())
  if statusOpt.isNone:
    result = (zeroT, some(makeIssue("R28", "errInvalidRunStatus", "Unknown TraceFile.status")))
    return
  if ver == "1.0" and statusOpt.get() == rsWaiting:
    result = (zeroT, some(makeIssue("I2/R9", "errVersionFieldMismatch",
      "RunStatus 'waiting' requires schemaVersion '1.1' (rejected on '1.0')")))
    return
  var records: seq[TraceRecord] = @[]
  for item in node["records"].items:
    let recRes = traceRecordFromJson(item)
    if recRes.issue.isSome:
      result = (zeroT, recRes.issue)
      return
    if ver == "1.0" and recRes.record.kind == teError and recRes.record.details.kind == JObject and
       recRes.record.details.hasKey("kind"):
      let recErrRes = runtimeErrorFromJson(recRes.record.details, ver)
      if recErrRes.issue.isSome and recErrRes.issue.get().clause == "I2/R9":
        result = (zeroT, recErrRes.issue)
        return
    records.add(recRes.record)
  var infoEvs: seq[InfoEvent] = @[]
  if node.hasKey("infoEvents"):
    if node["infoEvents"].kind != JArray:
      result = (zeroT, some(makeIssue("R28", "errMalformedTraceFile", "TraceFile.infoEvents must be an array")))
      return
    for item in node["infoEvents"].items:
      let evRes = infoEventFromJson(item)
      if evRes.issue.isSome:
        result = (zeroT, evRes.issue)
        return
      infoEvs.add(evRes.ev)
  var errOpt = none(RuntimeError)
  if node.hasKey("error"):
    if node["error"].kind == JObject:
      let errRes = runtimeErrorFromJson(node["error"], ver)
      if errRes.issue.isSome:
        result = (zeroT, errRes.issue)
        return
      errOpt = some(errRes.err)
    elif node["error"].kind != JNull:
      result = (zeroT, some(makeIssue("R28", "errMalformedTraceFile", "TraceFile.error must be an object or null")))
      return
  var gHash = ""
  if node.hasKey("graphHash"):
    if node["graphHash"].kind != JString:
      result = (zeroT, some(makeIssue("R28", "errMalformedTraceFile", "TraceFile.graphHash must be a string")))
      return
    gHash = node["graphHash"].getStr()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (TraceFile(
    schemaVersion: ver,
    runId: RunId(node["runId"].getStr()),
    graphId: node["graphId"].getStr(),
    graphHash: gHash,
    initialState: canonicalJson(node["initialState"]),
    finalState: canonicalJson(node["finalState"]),
    records: records,
    infoEvents: infoEvs,
    status: statusOpt.get(),
    error: errOpt,
    meta: metaVal
  ), none(ValidationIssue))
