## Définition de graphe, sérialisation canonique et accesseurs topologiques (I2, I4, R9, R12).
import std/[json, options, algorithm]
import ./[ids, types]

proc findNode*(g: GraphDef, id: NodeId): Option[NodeDef] =
  ## Recherche un nœud par NodeId dans le graphe.
  for n in g.nodes:
    if n.id == id:
      result = some(n)
      return
  result = none(NodeDef)

proc findChannel*(g: GraphDef, id: ChannelId): Option[ChannelDef] =
  ## Recherche un canal par ChannelId dans le graphe.
  for c in g.channels:
    if c.id == id:
      result = some(c)
      return
  result = none(ChannelDef)

proc findSlot*(g: GraphDef, id: SlotId): Option[SlotDecl] =
  ## Recherche une déclaration de slot par SlotId dans le graphe.
  for s in g.slots:
    if s.id == id:
      result = some(s)
      return
  result = none(SlotDecl)

proc outgoingEdges*(g: GraphDef, id: NodeId): seq[EdgeDef] =
  ## Retourne les arêtes sortantes d'un nœud triées par EdgeId (R12).
  var res: seq[EdgeDef] = @[]
  for e in g.edges:
    if e.fromNode == id:
      res.add(e)
  sort(res, proc(a, b: EdgeDef): int = cmp(a.id, b.id))
  result = res

proc incomingEdges*(g: GraphDef, id: NodeId): seq[EdgeDef] =
  ## Retourne les arêtes entrantes d'un nœud triées par EdgeId (R12).
  var res: seq[EdgeDef] = @[]
  for e in g.edges:
    if e.toNode == id:
      res.add(e)
  sort(res, proc(a, b: EdgeDef): int = cmp(a.id, b.id))
  result = res

proc errorEdgesFrom*(g: GraphDef, id: NodeId): seq[EdgeDef] =
  ## Retourne les arêtes d'erreur (mkError) sortantes d'un nœud triées par EdgeId (D6, R12).
  var res: seq[EdgeDef] = @[]
  for e in g.edges:
    if e.fromNode == id and e.kind == mkError:
      res.add(e)
  sort(res, proc(a, b: EdgeDef): int = cmp(a.id, b.id))
  result = res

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
    allowedKinds: allowed,
    meta: metaVal
  ), none(ValidationIssue))

proc nodeDefToJson*(n: NodeDef): JsonNode =
  ## Sérialise un NodeDef en JSON canonique sans closure (I4, R12).
  var obj = newJObject()
  obj["category"] = %($n.category)
  obj["config"] = canonicalJson(n.config)
  obj["factoryId"] = %n.factoryId
  obj["id"] = n.id.toJson()
  obj["interlocutorId"] = n.interlocutorId.toJson()
  obj["meta"] = canonicalJson(n.meta)
  var readsArr = newJArray()
  var sortedReads = n.reads
  sort(sortedReads)
  for r in sortedReads:
    readsArr.add(r.toJson())
  obj["reads"] = readsArr
  obj["roleId"] = %n.roleId
  obj["toolName"] = %n.toolName
  var writesArr = newJArray()
  var sortedWrites = n.writes
  sort(sortedWrites)
  for w in sortedWrites:
    writesArr.add(w.toJson())
  obj["writes"] = writesArr
  result = canonicalJson(obj)

proc nodeDefFromJson*(node: JsonNode): tuple[nodeDef: NodeDef, issue: Option[ValidationIssue]] =
  ## Décode un NodeDef depuis JSON en mode fermé (I4, I6, R33).
  var zeroN = NodeDef()
  if node.isNil or node.kind != JObject:
    result = (zeroN, some(makeIssue("V2", "errMalformedNodeDef", "NodeDef must be a JSON object")))
    return
  if not node.hasKey("id") or node["id"].kind != JString or
     not node.hasKey("category") or node["category"].kind != JString:
    result = (zeroN, some(makeIssue("V2", "errMalformedNodeDef", "NodeDef missing 'id' or 'category'")))
    return
  let catOpt = parseNodeCategory(node["category"].getStr())
  if catOpt.isNone:
    result = (zeroN, some(makeIssue("I6", "errUnknownNodeCategory", "Unknown NodeCategory")))
    return
  var reads: seq[SlotId] = @[]
  if node.hasKey("reads"):
    if node["reads"].kind != JArray:
      result = (zeroN, some(makeIssue("V5", "errInvalidNodeReads", "NodeDef.reads must be an array")))
      return
    for r in node["reads"].items:
      if r.kind != JString:
        result = (zeroN, some(makeIssue("V5", "errInvalidNodeReads", "NodeDef.reads items must be strings")))
        return
      reads.add(SlotId(r.getStr()))
  var writes: seq[SlotId] = @[]
  if node.hasKey("writes"):
    if node["writes"].kind != JArray:
      result = (zeroN, some(makeIssue("V5", "errInvalidNodeWrites", "NodeDef.writes must be an array")))
      return
    for w in node["writes"].items:
      if w.kind != JString:
        result = (zeroN, some(makeIssue("V5", "errInvalidNodeWrites", "NodeDef.writes items must be strings")))
        return
      writes.add(SlotId(w.getStr()))
  var fid = ""
  if node.hasKey("factoryId"):
    if node["factoryId"].kind != JString:
      result = (zeroN, some(makeIssue("V8", "errInvalidNodeField", "NodeDef.factoryId must be a string")))
      return
    fid = node["factoryId"].getStr()
  var rid = ""
  if node.hasKey("roleId"):
    if node["roleId"].kind != JString:
      result = (zeroN, some(makeIssue("V8", "errInvalidNodeField", "NodeDef.roleId must be a string")))
      return
    rid = node["roleId"].getStr()
  var tname = ""
  if node.hasKey("toolName"):
    if node["toolName"].kind != JString:
      result = (zeroN, some(makeIssue("V8", "errInvalidNodeField", "NodeDef.toolName must be a string")))
      return
    tname = node["toolName"].getStr()
  var iid = InterlocutorId("")
  if node.hasKey("interlocutorId"):
    if node["interlocutorId"].kind != JString:
      result = (zeroN, some(makeIssue("V2", "errInvalidNodeField", "NodeDef.interlocutorId must be a string")))
      return
    iid = InterlocutorId(node["interlocutorId"].getStr())
  let cfg = if node.hasKey("config"): canonicalJson(node["config"]) else: newJNull()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (NodeDef(
    id: NodeId(node["id"].getStr()),
    category: catOpt.get(),
    factoryId: fid,
    roleId: rid,
    toolName: tname,
    interlocutorId: iid,
    reads: reads,
    writes: writes,
    config: cfg,
    meta: metaVal
  ), none(ValidationIssue))

proc edgeDefToJson*(e: EdgeDef): JsonNode =
  ## Sérialise une EdgeDef en JSON canonique (R12).
  var obj = newJObject()
  obj["channelId"] = e.channelId.toJson()
  obj["condition"] = %e.condition
  obj["fromNode"] = e.fromNode.toJson()
  obj["id"] = e.id.toJson()
  obj["isErrorEdge"] = %e.isErrorEdge
  obj["kind"] = %($e.kind)
  obj["meta"] = canonicalJson(e.meta)
  if e.slotId.isSome:
    obj["slotId"] = e.slotId.get().toJson()
  else:
    obj["slotId"] = newJNull()
  obj["toNode"] = e.toNode.toJson()
  result = canonicalJson(obj)

proc edgeDefFromJson*(node: JsonNode): tuple[edge: EdgeDef, issue: Option[ValidationIssue]] =
  ## Décode une EdgeDef depuis JSON en mode fermé (I6, R33).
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
  var cond = ""
  if node.hasKey("condition"):
    if node["condition"].kind != JString:
      result = (zeroE, some(makeIssue("V4", "errInvalidEdgeCondition", "EdgeDef.condition must be a string")))
      return
    cond = node["condition"].getStr()
  var isErr = (kindOpt.get() == mkError)
  if node.hasKey("isErrorEdge"):
    if node["isErrorEdge"].kind != JBool:
      result = (zeroE, some(makeIssue("V7", "errInvalidEdgeFlag", "EdgeDef.isErrorEdge must be a boolean")))
      return
    isErr = node["isErrorEdge"].getBool()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (EdgeDef(
    id: EdgeId(node["id"].getStr()),
    fromNode: NodeId(node["fromNode"].getStr()),
    toNode: NodeId(node["toNode"].getStr()),
    kind: kindOpt.get(),
    channelId: ChannelId(node["channelId"].getStr()),
    condition: cond,
    slotId: slotOpt,
    isErrorEdge: isErr,
    meta: metaVal
  ), none(ValidationIssue))

proc graphToJson*(g: GraphDef): JsonNode =
  ## Sérialise un GraphDef en JSON canonique versionné et trié (I2, I4, R12).
  var sortedSlots = g.slots
  sort(sortedSlots, proc(a, b: SlotDecl): int = cmp(a.id, b.id))
  var sortedChannels = g.channels
  sort(sortedChannels, proc(a, b: ChannelDef): int = cmp(a.id, b.id))
  var sortedNodes = g.nodes
  sort(sortedNodes, proc(a, b: NodeDef): int = cmp(a.id, b.id))
  var sortedEdges = g.edges
  sort(sortedEdges, proc(a, b: EdgeDef): int = cmp(a.id, b.id))

  var slotsArr = newJArray()
  for s in sortedSlots:
    slotsArr.add(slotDeclToJson(s))
  var channelsArr = newJArray()
  for c in sortedChannels:
    channelsArr.add(channelDefToJson(c))
  var nodesArr = newJArray()
  for n in sortedNodes:
    nodesArr.add(nodeDefToJson(n))
  var edgesArr = newJArray()
  for e in sortedEdges:
    edgesArr.add(edgeDefToJson(e))

  var obj = newJObject()
  obj["channels"] = channelsArr
  obj["conflictPolicy"] = %($g.conflictPolicy)
  obj["edges"] = edgesArr
  obj["entryNode"] = g.entryNode.toJson()
  obj["id"] = %g.id
  obj["maxSteps"] = %g.maxSteps
  obj["meta"] = canonicalJson(g.meta)
  obj["name"] = %g.name
  obj["nodes"] = nodesArr
  obj["schemaVersion"] = if g.schemaVersion.len > 0: %g.schemaVersion else: %CurrentSchemaVersion
  obj["slots"] = slotsArr
  result = canonicalJson(obj)

proc graphFromJson*(node: JsonNode): tuple[graph: GraphDef, issue: Option[ValidationIssue]] =
  ## Décode un GraphDef depuis JSON en vérifiant schemaVersion == "1.0" (I2, R9).
  var zeroG = GraphDef()
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome:
    result = (zeroG, verIssue)
    return
  if not node.hasKey("id") or node["id"].kind != JString or
     not node.hasKey("nodes") or node["nodes"].kind != JArray or
     not node.hasKey("edges") or node["edges"].kind != JArray or
     not node.hasKey("channels") or node["channels"].kind != JArray:
    result = (zeroG, some(makeIssue("V1", "errMalformedGraphJson",
      "GraphDef JSON missing required fields 'id', 'nodes', 'edges', or 'channels'")))
    return
  var cp = cpFailClosed
  if node.hasKey("conflictPolicy"):
    if node["conflictPolicy"].kind != JString:
      result = (zeroG, some(makeIssue("V1", "errInvalidConflictPolicy", "conflictPolicy must be string")))
      return
    let cpOpt = parseConflictPolicy(node["conflictPolicy"].getStr())
    if cpOpt.isNone:
      result = (zeroG, some(makeIssue("V1", "errUnknownConflictPolicy", "Unknown conflictPolicy")))
      return
    cp = cpOpt.get()

  var slots: seq[SlotDecl] = @[]
  if node.hasKey("slots"):
    if node["slots"].kind != JArray:
      result = (zeroG, some(makeIssue("V5", "errMalformedSlots", "GraphDef.slots must be an array")))
      return
    for item in node["slots"].items:
      let res = slotDeclFromJson(item)
      if res.issue.isSome:
        result = (zeroG, res.issue)
        return
      slots.add(res.decl)

  var channels: seq[ChannelDef] = @[]
  for item in node["channels"].items:
    let res = channelDefFromJson(item)
    if res.issue.isSome:
      result = (zeroG, res.issue)
      return
    channels.add(res.channel)

  var nodes: seq[NodeDef] = @[]
  for item in node["nodes"].items:
    let res = nodeDefFromJson(item)
    if res.issue.isSome:
      result = (zeroG, res.issue)
      return
    nodes.add(res.nodeDef)

  var edges: seq[EdgeDef] = @[]
  for item in node["edges"].items:
    let res = edgeDefFromJson(item)
    if res.issue.isSome:
      result = (zeroG, res.issue)
      return
    edges.add(res.edge)

  var nameVal = ""
  if node.hasKey("name"):
    if node["name"].kind != JString:
      result = (zeroG, some(makeIssue("V1", "errMalformedGraphJson", "GraphDef.name must be a string")))
      return
    nameVal = node["name"].getStr()
  var entryVal = NodeId("")
  if node.hasKey("entryNode"):
    if node["entryNode"].kind != JString:
      result = (zeroG, some(makeIssue("V3", "errMalformedGraphJson", "GraphDef.entryNode must be a string")))
      return
    entryVal = NodeId(node["entryNode"].getStr())
  var maxStepsVal = 0
  if node.hasKey("maxSteps"):
    if node["maxSteps"].kind != JInt:
      result = (zeroG, some(makeIssue("V6", "errMalformedGraphJson", "GraphDef.maxSteps must be an integer")))
      return
    maxStepsVal = node["maxSteps"].getInt()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()

  result = (GraphDef(
    schemaVersion: node["schemaVersion"].getStr(),
    id: node["id"].getStr(),
    name: nameVal,
    entryNode: entryVal,
    maxSteps: maxStepsVal,
    conflictPolicy: cp,
    slots: slots,
    channels: channels,
    nodes: nodes,
    edges: edges,
    meta: metaVal
  ), none(ValidationIssue))
