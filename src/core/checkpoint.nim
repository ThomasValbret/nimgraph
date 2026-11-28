## Points de reprise déterministes sans closure (I2, I4, R12).
import std/[json, options, algorithm]
import ./[ids, types]

type
  Checkpoint* = object
    schemaVersion*: string
    runId*: RunId
    graphId*: string
    step*: int
    nextSeq*: int64
    state*: JsonNode
    readyNodes*: seq[NodeId]
    channelStates*: JsonNode
    status*: RunStatus
    meta*: JsonNode

proc checkpointToJson*(cp: Checkpoint): JsonNode =
  ## Sérialise un Checkpoint en JSON canonique trié et versionné (I2, I4, R12).
  var sortedReady = cp.readyNodes
  sort(sortedReady)
  var readyArr = newJArray()
  for nid in sortedReady:
    readyArr.add(nid.toJson())
  var obj = newJObject()
  obj["channelStates"] = canonicalJson(cp.channelStates)
  obj["graphId"] = %cp.graphId
  obj["meta"] = canonicalJson(cp.meta)
  obj["nextSeq"] = %cp.nextSeq
  obj["readyNodes"] = readyArr
  obj["runId"] = cp.runId.toJson()
  obj["schemaVersion"] = if cp.schemaVersion.len > 0: %cp.schemaVersion else: %CurrentSchemaVersion
  obj["state"] = canonicalJson(cp.state)
  obj["status"] = %($cp.status)
  obj["step"] = %cp.step
  result = canonicalJson(obj)

proc checkpointFromJson*(node: JsonNode): tuple[checkpoint: Checkpoint, issue: Option[ValidationIssue]] =
  ## Décode un Checkpoint depuis JSON en vérifiant schemaVersion == "1.0" (I2, R9).
  var zeroCp = Checkpoint()
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome:
    result = (zeroCp, verIssue)
    return
  if not node.hasKey("runId") or node["runId"].kind != JString or
     not node.hasKey("graphId") or node["graphId"].kind != JString or
     not node.hasKey("step") or node["step"].kind != JInt or
     not node.hasKey("status") or node["status"].kind != JString or
     not node.hasKey("state") or node["state"].kind != JObject or
     not node.hasKey("readyNodes") or node["readyNodes"].kind != JArray:
    result = (zeroCp, some(makeIssue("I2", "errMalformedCheckpoint", "Checkpoint missing required fields")))
    return
  let statusOpt = parseRunStatus(node["status"].getStr())
  if statusOpt.isNone:
    result = (zeroCp, some(makeIssue("D6", "errInvalidRunStatus", "Unknown Checkpoint.status")))
    return
  var ready: seq[NodeId] = @[]
  for item in node["readyNodes"].items:
    if item.kind != JString:
      result = (zeroCp, some(makeIssue("D6", "errInvalidReadyNode", "Checkpoint.readyNodes must contain strings")))
      return
    ready.add(NodeId(item.getStr()))
  var nextSeqVal = 0'i64
  if node.hasKey("nextSeq"):
    if node["nextSeq"].kind != JInt:
      result = (zeroCp, some(makeIssue("I2", "errMalformedCheckpoint", "Checkpoint.nextSeq must be an integer")))
      return
    nextSeqVal = node["nextSeq"].getBiggestInt()
  var chStates = newJNull()
  if node.hasKey("channelStates"):
    if not (node["channelStates"].kind in {JObject, JNull}):
      result = (zeroCp, some(makeIssue("I2", "errMalformedCheckpoint", "Checkpoint.channelStates must be an object or null")))
      return
    chStates = canonicalJson(node["channelStates"])
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (Checkpoint(
    schemaVersion: node["schemaVersion"].getStr(),
    runId: RunId(node["runId"].getStr()),
    graphId: node["graphId"].getStr(),
    step: node["step"].getInt(),
    nextSeq: nextSeqVal,
    state: canonicalJson(node["state"]),
    readyNodes: ready,
    channelStates: chStates,
    status: statusOpt.get(),
    meta: metaVal
  ), none(ValidationIssue))
