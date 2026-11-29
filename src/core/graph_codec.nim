## Sérialisation canonique des déclarations de slots, canaux et arêtes (C11, I2, I6, R12, R33).
import std/[json, options, strutils]
import ./[ids, types]

proc effectiveAllowedKinds*(c: ChannelDef): seq[MessageKind] =
  ## Retourne les MessageKind autorisés sur un canal (défaut hors mkInfo si vide).
  if c.allowedKinds.len > 0:
    result = c.allowedKinds
  else:
    # SPEC 5.4 : mkInfo n'est jamais autorisé sur un canal
    result = @[mkControl, mkData, mkError]

proc slotDeclToJson*(s: SlotDecl): JsonNode =
  ## Sérialise une SlotDecl en JSON canonique (R12).
  var obj = newJObject()
  if s.conflictPolicy.isSome:
    obj["conflictPolicy"] = %($s.conflictPolicy.get())
  else:
    obj["conflictPolicy"] = newJNull()
  obj["defaultValue"] = canonicalJson(s.defaultValue)
  obj["id"] = s.id.toJson()
  obj["required"] = %s.required
  obj["slotType"] = %($s.slotType)
  result = canonicalJson(obj)

proc slotDeclFromJson*(node: JsonNode): tuple[decl: SlotDecl, issue: Option[ValidationIssue]] =
  ## Décode une SlotDecl depuis JSON en mode fermé (D6).
  var zeroDecl = SlotDecl()
  if node.isNil or node.kind != JObject:
    result = (zeroDecl, some(makeIssue("V5", "errMalformedSlotDecl", "SlotDecl must be a JSON object")))
    return
  if not node.hasKey("id") or node["id"].kind != JString:
    result = (zeroDecl, some(makeIssue("V2", "errMissingSlotId", "SlotDecl missing string 'id'")))
    return
  var st = stAny
  if node.hasKey("slotType"):
    if node["slotType"].kind != JString:
      result = (zeroDecl, some(makeIssue("V5", "errInvalidSlotType", "SlotDecl.slotType must be string")))
      return
    let parsed = parseSlotType(node["slotType"].getStr())
    if parsed.isNone:
      result = (zeroDecl, some(makeIssue("V5", "errUnknownSlotType", "Unknown slotType")))
      return
    st = parsed.get()
  var cp = none(ConflictPolicy)
  if node.hasKey("conflictPolicy"):
    if node["conflictPolicy"].kind == JNull:
      cp = none(ConflictPolicy)
    elif node["conflictPolicy"].kind == JString:
      let parsed = parseConflictPolicy(node["conflictPolicy"].getStr())
      if parsed.isNone:
        result = (zeroDecl, some(makeIssue("V5", "errUnknownConflictPolicy", "Unknown conflictPolicy")))
        return
      cp = some(parsed.get())
    else:
      result = (zeroDecl, some(makeIssue("V5", "errInvalidConflictPolicy", "conflictPolicy must be string or null")))
      return
  var req = false
  if node.hasKey("required"):
    if node["required"].kind != JBool:
      result = (zeroDecl, some(makeIssue("V5", "errInvalidSlotRequired", "SlotDecl.required must be boolean")))
      return
    req = node["required"].getBool()
  let defVal = if node.hasKey("defaultValue"): canonicalJson(node["defaultValue"]) else: newJNull()
  result = (SlotDecl(
    id: SlotId(node["id"].getStr()),
    slotType: st,
    required: req,
    defaultValue: defVal,
    conflictPolicy: cp
  ), none(ValidationIssue))

proc channelDefToJson*(c: ChannelDef): JsonNode =
  ## Sérialise une ChannelDef en JSON canonique (R12).
  var obj = newJObject()
  var kindsArr = newJArray()
  for k in effectiveAllowedKinds(c):
    kindsArr.add(%($k))
  obj["allowedKinds"] = kindsArr
  obj["capacity"] = %c.capacity
  obj["id"] = c.id.toJson()
  obj["meta"] = canonicalJson(c.meta)
  if c.queueWaitMs > 0:
    obj["queueWaitMs"] = %c.queueWaitMs
  obj["semantics"] = %($c.semantics)
  result = canonicalJson(obj)

proc channelDefFromJson*(node: JsonNode): tuple[channel: ChannelDef, issue: Option[ValidationIssue]] =
  ## Décode une ChannelDef depuis JSON en mode fermé (I6, R33).
  var zeroCh = ChannelDef()
  if node.isNil or node.kind != JObject:
    result = (zeroCh, some(makeIssue("V4", "errMalformedChannelDef", "ChannelDef must be a JSON object")))
    return
  if not node.hasKey("id") or node["id"].kind != JString or
     not node.hasKey("semantics") or node["semantics"].kind != JString:
    result = (zeroCh, some(makeIssue("V4", "errMalformedChannelDef", "ChannelDef missing 'id' or 'semantics'")))
    return
  let semOpt = parseChannelSemantics(node["semantics"].getStr())
  if semOpt.isNone:
    result = (zeroCh, some(makeIssue("I6", "errUnknownChannelSemantics", "Unknown ChannelSemantics")))
    return
  var cap = 0
  if node.hasKey("capacity"):
    if node["capacity"].kind != JInt:
      result = (zeroCh, some(makeIssue("V4", "errInvalidChannelCapacity", "ChannelDef.capacity must be an integer")))
      return
    cap = node["capacity"].getInt()
  var qWait = 0
  if node.hasKey("queueWaitMs"):
    if node["queueWaitMs"].kind != JInt or node["queueWaitMs"].getBiggestInt() < 0:
      result = (zeroCh, some(makeIssue("C7.5", "errInvalidQueueWaitMs", "ChannelDef.queueWaitMs must be a non-negative integer")))
      return
    qWait = node["queueWaitMs"].getInt()
  var allowed: seq[MessageKind] = @[]
  if node.hasKey("allowedKinds"):
    if node["allowedKinds"].kind != JArray:
      result = (zeroCh, some(makeIssue("V4", "errInvalidAllowedKinds", "allowedKinds must be an array")))
      return
    for item in node["allowedKinds"].items:
      if item.kind != JString:
        result = (zeroCh, some(makeIssue("V4", "errInvalidAllowedKinds", "allowedKinds items must be strings")))
        return
      let kOpt = parseMessageKind(item.getStr())
      if kOpt.isNone:
        result = (zeroCh, some(makeIssue("I6", "errUnknownMessageKind", "Unknown MessageKind in allowedKinds")))
        return
      allowed.add(kOpt.get())
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (ChannelDef(
    id: ChannelId(node["id"].getStr()),
    semantics: semOpt.get(),
    capacity: cap,
    queueWaitMs: qWait,
    allowedKinds: allowed,
    meta: metaVal
  ), none(ValidationIssue))

proc edgeDefToJson*(e: EdgeDef): JsonNode =
  ## Sérialise une EdgeDef en JSON canonique (R12).
  var obj = newJObject()
  obj["channelId"] = e.channelId.toJson()
  obj["condition"] = if e.condition.isSome: conditionToJson(e.condition.get()) else: %""
  obj["fromNode"] = e.fromNode.toJson()
  obj["id"] = e.id.toJson()
  obj["isErrorEdge"] = %e.isErrorEdge
  obj["kind"] = %($e.kind)
  obj["meta"] = canonicalJson(e.meta)
  encodeOptionalPayloadContract(obj, e.payloadContract)
  if e.slotId.isSome:
    obj["slotId"] = e.slotId.get().toJson()
  else:
    obj["slotId"] = newJNull()
  obj["toNode"] = e.toNode.toJson()
  result = canonicalJson(obj)

proc edgeDefFromJson*(node: JsonNode, schemaVersion: string = CurrentSchemaVersion): tuple[edge: EdgeDef, issue: Option[ValidationIssue]] =
  ## Décode une EdgeDef en mode fermé ; condition typée en 1.1, chaîne 1.0 via le traducteur explicite (I6, R33, C10.3).
  var zeroE = EdgeDef()
  if node.isNil or node.kind != JObject:
    result = (zeroE, some(makeIssue("V4", "errMalformedEdgeDef", "EdgeDef must be a JSON object")))
    return
  if not node.hasKey("id") or node["id"].kind != JString or
     not node.hasKey("fromNode") or node["fromNode"].kind != JString or
     not node.hasKey("toNode") or node["toNode"].kind != JString or
     not node.hasKey("kind") or node["kind"].kind != JString or
     not node.hasKey("channelId") or node["channelId"].kind != JString:
    result = (zeroE, some(makeIssue("V4", "errMalformedEdgeDef", "EdgeDef missing required fields")))
    return
  let kindOpt = parseMessageKind(node["kind"].getStr())
  if kindOpt.isNone:
    result = (zeroE, some(makeIssue("I6", "errUnknownMessageKind", "Unknown EdgeDef.kind")))
    return
  var slotOpt = none(SlotId)
  if node.hasKey("slotId"):
    if node["slotId"].kind == JString:
      if node["slotId"].getStr().len > 0:
        slotOpt = some(SlotId(node["slotId"].getStr()))
    elif node["slotId"].kind != JNull:
      result = (zeroE, some(makeIssue("V5", "errInvalidEdgeSlot", "EdgeDef.slotId must be a string or null")))
      return
  var cond = none(EdgeCondition)
  if node.hasKey("condition") and node["condition"].kind != JNull:
    let cn = node["condition"]
    if cn.kind == JString:
      if cn.getStr().strip().len > 0:
        if schemaVersion != "1.0":
          result = (zeroE, some(makeIssue("C10.3", "errEdgeConditionNotTyped",
            "EdgeDef.condition must use the typed form (legacy strings are 1.0 only, C10.3)")))
          return
        let tr = translateLegacyCondition(cn.getStr())
        if not tr.ok:
          result = (zeroE, some(makeIssue("C10.2", tr.code, tr.message)))
          return
        cond = some(tr.cond)
    elif cn.kind == JObject:
      if schemaVersion == "1.0":
        result = (zeroE, some(makeIssue("C-VER-1.2", "errTypedConditionInV10",
          "typed EdgeCondition is refused by a 1.0 consumer (C-VER-1.2)")))
        return
      let pr = parseEdgeConditionJson(cn)
      if not pr.ok:
        result = (zeroE, some(makeIssue("C10.2", pr.code, pr.message)))
        return
      cond = some(pr.cond)
    else:
      result = (zeroE, some(makeIssue("V4", "errInvalidEdgeCondition", "EdgeDef.condition must be a typed object or a legacy string")))
      return
  var isErr = (kindOpt.get() == mkError)
  if node.hasKey("isErrorEdge"):
    if node["isErrorEdge"].kind != JBool:
      result = (zeroE, some(makeIssue("V7", "errInvalidEdgeFlag", "EdgeDef.isErrorEdge must be a boolean")))
      return
    isErr = node["isErrorEdge"].getBool()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  let pcRes = decodeOptionalPayloadContract(node)
  if not pcRes.ok:
    result = (zeroE, some(makeIssue("C1.1", pcRes.code, pcRes.message, edgeId = EdgeId(node["id"].getStr()))))
    return
  result = (EdgeDef(
    id: EdgeId(node["id"].getStr()),
    fromNode: NodeId(node["fromNode"].getStr()),
    toNode: NodeId(node["toNode"].getStr()),
    kind: kindOpt.get(),
    channelId: ChannelId(node["channelId"].getStr()),
    condition: cond,
    slotId: slotOpt,
    isErrorEdge: isErr,
    payloadContract: pcRes.contract,
    meta: metaVal
  ), none(ValidationIssue))
