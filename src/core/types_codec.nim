## Canonicalisation JSON, gardes de version et codecs fermés du noyau (D2, D6, D7, I2, R7, R8, R9, R12, SI-21).
import std/[json, options, algorithm]
import ./[ids, types_enums, types_model]

proc cloneJson*(n: JsonNode): JsonNode =
  ## Clone récursivement un JsonNode pour isoler les références sous ORC.
  if n.isNil:
    result = newJNull()
  else:
    case n.kind
    of JNull:
      result = newJNull()
    of JBool:
      result = newJBool(n.getBool())
    of JInt:
      result = newJInt(n.getBiggestInt())
    of JFloat:
      result = newJFloat(n.getFloat())
    of JString:
      result = newJString(n.getStr())
    of JArray:
      var arr = newJArray()
      for item in n.items:
        arr.add(cloneJson(item))
      result = arr
    of JObject:
      var obj = newJObject()
      for k, v in n.pairs:
        obj[k] = cloneJson(v)
      result = obj

proc canonicalJson*(n: JsonNode): JsonNode =
  ## Retourne une copie JSON dont toutes les clés d'objet sont triées (R12).
  if n.isNil:
    result = newJNull()
  else:
    case n.kind
    of JNull:
      result = newJNull()
    of JBool:
      result = newJBool(n.getBool())
    of JInt:
      result = newJInt(n.getBiggestInt())
    of JFloat:
      result = newJFloat(n.getFloat())
    of JString:
      result = newJString(n.getStr())
    of JArray:
      var arr = newJArray()
      for item in n.items:
        arr.add(canonicalJson(item))
      result = arr
    of JObject:
      var keys: seq[string] = @[]
      for k in n.keys:
        keys.add(k)
      sort(keys)
      var obj = newJObject()
      for k in keys:
        obj[k] = canonicalJson(n[k])
      result = obj

proc toCanonicalJsonString*(n: JsonNode, prettyMode: bool = false): string =
  ## Sérialise un JsonNode sous forme canonique triée déterministe (R12).
  let canon = canonicalJson(n)
  if prettyMode:
    result = pretty(canon, 2)
  else:
    result = $canon

proc makeError*(kind: ErrorKind, code, message: string, nodeId = NodeId(""),
                step = 0, recoverable = false, meta: JsonNode = nil): RuntimeError =
  ## Construit un RuntimeError valeur sans héritage (D6, D7).
  result = RuntimeError(
    kind: kind,
    code: code,
    message: message,
    nodeId: nodeId,
    step: step,
    recoverable: recoverable,
    meta: if meta.isNil: newJNull() else: canonicalJson(meta)
  )

proc makeIssue*(clause, code, message: string, nodeId = NodeId(""),
                edgeId = EdgeId("")): ValidationIssue =
  ## Construit un ValidationIssue valeur sans héritage (D7).
  result = ValidationIssue(
    clause: clause,
    code: code,
    message: message,
    nodeId: nodeId,
    edgeId: edgeId
  )

proc checkSchemaVersion*(node: JsonNode): Option[ValidationIssue] =
  ## Vérifie la présence d'une schemaVersion supportée ("1.0" ou "1.1", I2, R9, C-VER-1).
  if node.isNil or node.kind != JObject:
    result = some(makeIssue("I2/R9", "errInvalidJsonObject",
      "Expected JSON object with schemaVersion"))
  elif not node.hasKey("schemaVersion"):
    result = some(makeIssue("I2/R9", "errMissingSchemaVersion",
      "Missing required field 'schemaVersion'"))
  elif node["schemaVersion"].kind != JString:
    result = some(makeIssue("I2/R9", "errInvalidSchemaVersionType",
      "Field 'schemaVersion' must be a string"))
  elif not isSupportedSchemaVersion(node["schemaVersion"].getStr()):
    result = some(makeIssue("I2/R9", "errUnsupportedSchemaVersion",
      "Unsupported schemaVersion '" & node["schemaVersion"].getStr() &
      "', expected '1.0' or '1.1'"))
  else:
    result = none(ValidationIssue)

proc checkStrictSchemaVersion*(node: JsonNode, expectedVersion: string): Option[ValidationIssue] =
  ## Vérifie l'égalité stricte avec expectedVersion (ex. consommateur 1.0 rejetant 1.1, C-VER-1.2).
  if node.isNil or node.kind != JObject:
    result = some(makeIssue("I2/R9", "errInvalidJsonObject",
      "Expected JSON object with schemaVersion"))
  elif not node.hasKey("schemaVersion"):
    result = some(makeIssue("I2/R9", "errMissingSchemaVersion",
      "Missing required field 'schemaVersion'"))
  elif node["schemaVersion"].kind != JString:
    result = some(makeIssue("I2/R9", "errInvalidSchemaVersionType",
      "Field 'schemaVersion' must be a string"))
  elif node["schemaVersion"].getStr() != expectedVersion:
    result = some(makeIssue("I2/R9", "errUnsupportedSchemaVersion",
      "Unsupported schemaVersion '" & node["schemaVersion"].getStr() &
      "', expected '" & expectedVersion & "'"))
  else:
    result = none(ValidationIssue)

proc runtimeErrorToJson*(e: RuntimeError): JsonNode =
  ## Sérialise un RuntimeError en JSON canonique (R12).
  var obj = newJObject()
  obj["code"] = %e.code
  obj["kind"] = %($e.kind)
  obj["message"] = %e.message
  obj["meta"] = canonicalJson(e.meta)
  obj["nodeId"] = e.nodeId.toJson()
  obj["recoverable"] = %e.recoverable
  obj["step"] = %e.step
  result = canonicalJson(obj)

proc runtimeErrorFromJson*(node: JsonNode): tuple[err: RuntimeError, issue: Option[ValidationIssue]] =
  ## Décode un RuntimeError depuis JSON en mode fermé.
  var zeroErr = RuntimeError()
  if node.isNil or node.kind != JObject:
    result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError must be a JSON object")))
    return
  let kindOpt = if node.hasKey("kind") and node["kind"].kind == JString:
                  parseErrorKind(node["kind"].getStr())
                else: none(ErrorKind)
  if kindOpt.isNone:
    result = (zeroErr, some(makeIssue("D6", "errInvalidErrorKind", "Invalid or missing RuntimeError.kind")))
    return
  var code = ""
  if node.hasKey("code"):
    if node["code"].kind != JString:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.code must be a string")))
      return
    code = node["code"].getStr()
  var msg = ""
  if node.hasKey("message"):
    if node["message"].kind != JString:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.message must be a string")))
      return
    msg = node["message"].getStr()
  var nid = NodeId("")
  if node.hasKey("nodeId"):
    if node["nodeId"].kind != JString:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.nodeId must be a string")))
      return
    nid = NodeId(node["nodeId"].getStr())
  var stepVal = 0
  if node.hasKey("step"):
    if node["step"].kind != JInt:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.step must be an integer")))
      return
    stepVal = node["step"].getInt()
  var recVal = false
  if node.hasKey("recoverable"):
    if node["recoverable"].kind != JBool:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.recoverable must be a boolean")))
      return
    recVal = node["recoverable"].getBool()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (RuntimeError(
    kind: kindOpt.get(),
    code: code,
    message: msg,
    nodeId: nid,
    step: stepVal,
    recoverable: recVal,
    meta: metaVal
  ), none(ValidationIssue))

proc infoEventToJson*(ev: InfoEvent): JsonNode =
  ## Sérialise un InfoEvent en JSON canonique (R12).
  var obj = newJObject()
  obj["interlocutorId"] = ev.interlocutorId.toJson()
  obj["kind"] = %ev.kind
  obj["meta"] = canonicalJson(ev.meta)
  obj["nodeId"] = ev.nodeId.toJson()
  obj["seq"] = %ev.seq
  obj["text"] = %ev.text
  obj["timestampMs"] = %ev.timestampMs
  result = canonicalJson(obj)

proc infoEventFromJson*(node: JsonNode): tuple[ev: InfoEvent, issue: Option[ValidationIssue]] =
  ## Décode un InfoEvent depuis JSON en mode fermé.
  var zeroEv = InfoEvent()
  if node.isNil or node.kind != JObject:
    result = (zeroEv, some(makeIssue("D6", "errInvalidInfoEvent", "InfoEvent must be a JSON object")))
    return
  if not node.hasKey("seq") or node["seq"].kind != JInt or
     not node.hasKey("timestampMs") or node["timestampMs"].kind != JInt or
     not node.hasKey("kind") or node["kind"].kind != JString or
     not node.hasKey("text") or node["text"].kind != JString:
    result = (zeroEv, some(makeIssue("D6", "errMalformedInfoEvent", "Missing required fields in InfoEvent")))
    return
  var nid = NodeId("")
  if node.hasKey("nodeId"):
    if node["nodeId"].kind != JString:
      result = (zeroEv, some(makeIssue("D6", "errMalformedInfoEvent", "InfoEvent.nodeId must be a string")))
      return
    nid = NodeId(node["nodeId"].getStr())
  var iid = InterlocutorId("")
  if node.hasKey("interlocutorId"):
    if node["interlocutorId"].kind != JString:
      result = (zeroEv, some(makeIssue("D6", "errMalformedInfoEvent", "InfoEvent.interlocutorId must be a string")))
      return
    iid = InterlocutorId(node["interlocutorId"].getStr())
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (InfoEvent(
    seq: node["seq"].getBiggestInt(),
    timestampMs: node["timestampMs"].getBiggestInt(),
    nodeId: nid,
    interlocutorId: iid,
    kind: node["kind"].getStr(),
    text: node["text"].getStr(),
    meta: metaVal
  ), none(ValidationIssue))

proc deltaToJson*(d: Delta): JsonNode =
  ## Sérialise un Delta en JSON canonique (R12).
  var obj = newJObject()
  obj["meta"] = canonicalJson(d.meta)
  obj["op"] = %($d.op)
  obj["reason"] = %d.reason
  obj["seqInNode"] = %d.seqInNode
  obj["slotId"] = d.slotId.toJson()
  obj["sourceNode"] = d.sourceNode.toJson()
  obj["step"] = %d.step
  obj["value"] = canonicalJson(d.value)
  result = canonicalJson(obj)

proc deltaFromJson*(node: JsonNode): tuple[delta: Delta, issue: Option[ValidationIssue]] =
  ## Décode un Delta depuis JSON en mode fermé.
  var zeroDelta = Delta()
  if node.isNil or node.kind != JObject:
    result = (zeroDelta, some(makeIssue("D2", "errInvalidDelta", "Delta must be a JSON object")))
    return
  if not node.hasKey("slotId") or node["slotId"].kind != JString or
     not node.hasKey("op") or node["op"].kind != JString or
     not node.hasKey("sourceNode") or node["sourceNode"].kind != JString:
    result = (zeroDelta, some(makeIssue("D2", "errMalformedDelta", "Delta missing slotId, op, or sourceNode")))
    return
  let opOpt = parseDeltaOp(node["op"].getStr())
  if opOpt.isNone:
    result = (zeroDelta, some(makeIssue("D2", "errInvalidDeltaOp", "Unknown Delta.op")))
    return
  var seqVal = 0
  if node.hasKey("seqInNode"):
    if node["seqInNode"].kind != JInt:
      result = (zeroDelta, some(makeIssue("D2", "errInvalidDelta", "Delta.seqInNode must be an integer")))
      return
    seqVal = node["seqInNode"].getInt()
  var stepVal = 0
  if node.hasKey("step"):
    if node["step"].kind != JInt:
      result = (zeroDelta, some(makeIssue("D2", "errInvalidDelta", "Delta.step must be an integer")))
      return
    stepVal = node["step"].getInt()
  var reasonVal = ""
  if node.hasKey("reason"):
    if node["reason"].kind != JString:
      result = (zeroDelta, some(makeIssue("D2", "errInvalidDelta", "Delta.reason must be a string")))
      return
    reasonVal = node["reason"].getStr()
  let valNode = if node.hasKey("value"): canonicalJson(node["value"]) else: newJNull()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (Delta(
    sourceNode: NodeId(node["sourceNode"].getStr()),
    seqInNode: seqVal,
    slotId: SlotId(node["slotId"].getStr()),
    op: opOpt.get(),
    value: valNode,
    step: stepVal,
    reason: reasonVal,
    meta: metaVal
  ), none(ValidationIssue))

proc envelopeToJson*(env: Envelope): JsonNode =
  ## Sérialise une Envelope en JSON canonique versionné (I2, R12).
  var obj = newJObject()
  obj["channelId"] = env.channelId.toJson()
  obj["fromNode"] = env.fromNode.toJson()
  obj["id"] = %env.id
  obj["interlocutorId"] = env.interlocutorId.toJson()
  obj["kind"] = %($env.kind)
  obj["meta"] = canonicalJson(env.meta)
  obj["payload"] = canonicalJson(env.payload)
  obj["schemaVersion"] = if env.schemaVersion.len > 0: %env.schemaVersion else: %CurrentSchemaVersion
  obj["step"] = %env.step
  if env.toNode.isSome:
    obj["toNode"] = env.toNode.get().toJson()
  else:
    obj["toNode"] = newJNull()
  result = canonicalJson(obj)

proc envelopeFromJson*(node: JsonNode): tuple[env: Envelope, issue: Option[ValidationIssue]] =
  ## Décode une Envelope depuis JSON en vérifiant schemaVersion (I2, R9).
  var zeroEnv = Envelope()
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome:
    result = (zeroEnv, verIssue)
    return
  if not node.hasKey("id") or node["id"].kind != JString or
     not node.hasKey("kind") or node["kind"].kind != JString or
     not node.hasKey("channelId") or node["channelId"].kind != JString or
     not node.hasKey("fromNode") or node["fromNode"].kind != JString:
    result = (zeroEnv, some(makeIssue("R7", "errMalformedEnvelope", "Envelope missing required fields")))
    return
  let kindOpt = parseMessageKind(node["kind"].getStr())
  if kindOpt.isNone:
    result = (zeroEnv, some(makeIssue("R8", "errInvalidMessageKind", "Invalid Envelope.kind")))
    return
  var toN = none(NodeId)
  if node.hasKey("toNode"):
    if node["toNode"].kind == JString:
      if node["toNode"].getStr().len > 0:
        toN = some(NodeId(node["toNode"].getStr()))
    elif node["toNode"].kind != JNull:
      result = (zeroEnv, some(makeIssue("R7", "errMalformedEnvelope", "Envelope.toNode must be a string or null")))
      return
  var stepVal = 0
  if node.hasKey("step"):
    if node["step"].kind != JInt:
      result = (zeroEnv, some(makeIssue("R7", "errMalformedEnvelope", "Envelope.step must be an integer")))
      return
    stepVal = node["step"].getInt()
  let payloadVal = if node.hasKey("payload"): canonicalJson(node["payload"]) else: newJNull()
  var iid = InterlocutorId("")
  if node.hasKey("interlocutorId"):
    if node["interlocutorId"].kind != JString:
      result = (zeroEnv, some(makeIssue("R7", "errMalformedEnvelope", "Envelope.interlocutorId must be a string")))
      return
    iid = InterlocutorId(node["interlocutorId"].getStr())
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (Envelope(
    schemaVersion: node["schemaVersion"].getStr(),
    id: node["id"].getStr(),
    kind: kindOpt.get(),
    channelId: ChannelId(node["channelId"].getStr()),
    fromNode: NodeId(node["fromNode"].getStr()),
    toNode: toN,
    step: stepVal,
    payload: payloadVal,
    interlocutorId: iid,
    meta: metaVal
  ), none(ValidationIssue))
