## Normalisation complète de GraphDef JSON (dialecte noyau et E2E) et validation V1-V8 (I2, R9, C10, C11.1).
import std/[algorithm, json, options, strutils, tables]
import ../core/[ids, types, graph, validate, condition]
import ./[cli_types, payload_norm, m9_helpers, graph_norm_nodes]

proc normalizeGraphJson*(raw: JsonNode, isSubgraph: bool = false, strictSubgraph: bool = false): NormalizeResult =
  ## Normalise un GraphDef JSON (format noyau ou E2E) et valide V1-V8 + cycles bornés (I2, R9, SPEC 5.4).
  let verIssue = checkSchemaVersion(raw)
  if verIssue.isSome:
    result = NormalizeResult(ok: false, error: verIssue.get().message)
    return

  if not raw.hasKey("id") or raw["id"].kind != JString or raw["id"].getStr().strip().len == 0:
    result = NormalizeResult(ok: false, error: "GraphDef requires non-empty string 'id'")
    return
  if not raw.hasKey("nodes") or raw["nodes"].kind != JArray:
    result = NormalizeResult(ok: false, error: "GraphDef requires 'nodes' array")
    return
  if not raw.hasKey("edges") or raw["edges"].kind != JArray:
    result = NormalizeResult(ok: false, error: "GraphDef requires 'edges' array")
    return

  let graphId = raw["id"].getStr()
  var graphName = graphId
  if raw.hasKey("name") and raw["name"].kind != JNull:
    if raw["name"].kind != JString:
      result = NormalizeResult(ok: false, error: "GraphDef.name must be a string")
      return
    graphName = raw["name"].getStr()

  var entryNode = NodeId("")
  if raw.hasKey("entryNode") and raw["entryNode"].kind != JNull:
    if raw["entryNode"].kind != JString:
      result = NormalizeResult(ok: false, error: "GraphDef.entryNode must be a string")
      return
    entryNode = NodeId(raw["entryNode"].getStr())

  var maxSteps = 32
  if raw.hasKey("maxSteps") and raw["maxSteps"].kind != JNull:
    if raw["maxSteps"].kind != JInt:
      result = NormalizeResult(ok: false, error: "GraphDef.maxSteps must be an integer")
      return
    maxSteps = raw["maxSteps"].getInt()

  var conflictPol = cpFailClosed
  if raw.hasKey("conflictPolicy") and raw["conflictPolicy"].kind != JNull:
    if raw["conflictPolicy"].kind != JString:
      result = NormalizeResult(ok: false, error: "GraphDef.conflictPolicy must be a string")
      return
    let cpOpt = parseConflictPolicy(raw["conflictPolicy"].getStr())
    if cpOpt.isNone:
      result = NormalizeResult(ok: false, error: "Invalid GraphDef.conflictPolicy: " & raw["conflictPolicy"].getStr())
      return
    conflictPol = cpOpt.get()

  var graphMeta = newJObject()
  if raw.hasKey("meta") and raw["meta"].kind != JNull:
    if raw["meta"].kind != JObject:
      result = NormalizeResult(ok: false, error: "GraphDef.meta must be a JSON object")
      return
    graphMeta = canonicalJson(raw["meta"])
  if raw.hasKey("motif") and raw["motif"].kind == JString:
    graphMeta["motif"] = %raw["motif"].getStr()

  let rawVer = raw["schemaVersion"].getStr()
  let hasExplicitSlots = raw.hasKey("slots") and raw["slots"].kind != JNull
  let skipAutoSlot = isSubgraph and (hasExplicitSlots or rawVer == "1.1" or strictSubgraph)
  var slotMap = initOrderedTable[string, SlotDecl]()
  if raw.hasKey("slots") and raw["slots"].kind != JNull:
    let slotsNode = raw["slots"]
    if slotsNode.kind == JArray:
      for item in slotsNode.items:
        let sRes = slotDeclFromJson(item)
        if sRes.issue.isSome:
          result = NormalizeResult(ok: false, error: sRes.issue.get().message)
          return
        if slotMap.hasKey($sRes.decl.id):
          result = NormalizeResult(ok: false, error: "Duplicate SlotId '" & $sRes.decl.id & "'")
          return
        slotMap[$sRes.decl.id] = sRes.decl
    elif slotsNode.kind == JObject:
      var keys: seq[string] = @[]
      for k in slotsNode.keys:
        keys.add(k)
      sort(keys)
      for k in keys:
        slotMap[k] = SlotDecl(
          id: SlotId(k),
          slotType: stAny,
          required: false,
          defaultValue: canonicalJson(slotsNode[k]),
          conflictPolicy: none(ConflictPolicy)
        )
    else:
      result = NormalizeResult(ok: false, error: "GraphDef.slots must be a JSON array or object")
      return

  if not skipAutoSlot and not slotMap.hasKey("prompt"):
    slotMap["prompt"] = SlotDecl(
      id: SlotId("prompt"),
      slotType: stString,
      required: false,
      defaultValue: %"",
      conflictPolicy: none(ConflictPolicy)
    )

  let normSubFn = proc(subRaw: JsonNode, isSub: bool, childStrict: bool):
      tuple[ok: bool, graph: GraphDef, error: string] =
    let r = normalizeGraphJson(subRaw, isSub, childStrict)
    result = (r.ok, r.graph, r.error)

  let nodesRes = normalizeNodesList(
    raw["nodes"], rawVer, isSubgraph, strictSubgraph, skipAutoSlot, slotMap, normSubFn
  )
  if not nodesRes.ok:
    result = NormalizeResult(ok: false, error: nodesRes.error)
    return
  let nodes = nodesRes.nodes

  let hasExplicitChannels = raw.hasKey("channels") and raw["channels"].kind != JNull
  var channelMap = initOrderedTable[string, ChannelDef]()
  if hasExplicitChannels:
    if raw["channels"].kind != JArray:
      result = NormalizeResult(ok: false, error: "GraphDef.channels must be an array")
      return
    for chItem in raw["channels"].items:
      let chRes = parseCliChannelDef(
        chItem,
        proc(s: string): Option[ChannelSemantics] = result = parseChannelSemanticsFlex(s),
        proc(s: string): Option[MessageKind] = result = parseMessageKindFlex(s)
      )
      if not chRes.ok:
        result = NormalizeResult(ok: false, error: chRes.error)
        return
      let chIdStr = $chRes.ch.id
      if channelMap.hasKey(chIdStr):
        result = NormalizeResult(ok: false, error: "Duplicate ChannelId '" & chIdStr & "'")
        return
      channelMap[chIdStr] = chRes.ch

  var edges: seq[EdgeDef] = @[]
  var migratedLegacy = false
  var edgeIdx = 0
  for item in raw["edges"].items:
    edgeIdx = edgeIdx + 1
    if item.kind != JObject:
      result = NormalizeResult(ok: false, error: "Each edge must be a JSON object")
      return
    let eidStr = if item.hasKey("id") and item["id"].kind == JString and item["id"].getStr().len > 0:
                   item["id"].getStr()
                 else:
                   "edge_" & $edgeIdx
    let fromStr = if item.hasKey("fromNode") and item["fromNode"].kind == JString:
                    item["fromNode"].getStr()
                  elif item.hasKey("from") and item["from"].kind == JString:
                    item["from"].getStr()
                  else:
                    ""
    let toStr = if item.hasKey("toNode") and item["toNode"].kind == JString:
                  item["toNode"].getStr()
                elif item.hasKey("to") and item["to"].kind == JString:
                  item["to"].getStr()
                else:
                  ""
    if fromStr.len == 0 or toStr.len == 0:
      result = NormalizeResult(ok: false, error: "Edge '" & eidStr & "' requires 'from' and 'to' node IDs")
      return
    if not item.hasKey("kind") or item["kind"].kind != JString:
      result = NormalizeResult(ok: false, error: "Edge '" & eidStr & "' missing string 'kind'")
      return
    let kindOpt = parseMessageKindFlex(item["kind"].getStr())
    if kindOpt.isNone:
      result = NormalizeResult(ok: false, error: "Unknown MessageKind '" & item["kind"].getStr() & "' on edge '" & eidStr & "'")
      return
    let mk = kindOpt.get()

    var chIdStr = ""
    if item.hasKey("channelId") and item["channelId"].kind == JString:
      chIdStr = item["channelId"].getStr()

    if not hasExplicitChannels or chIdStr.len == 0:
      if not item.hasKey("semantics") or item["semantics"].kind != JString:
        result = NormalizeResult(ok: false, error: "Edge '" & eidStr & "' missing string 'semantics'")
        return
      let semOpt = parseChannelSemanticsFlex(item["semantics"].getStr())
      if semOpt.isNone:
        result = NormalizeResult(ok: false, error: "Unknown ChannelSemantics '" & item["semantics"].getStr() & "' on edge '" & eidStr & "'")
        return
      let sem = semOpt.get()
      case sem
      of csBarrier:
        chIdStr = "ch_barrier_" & toStr
        if not channelMap.hasKey(chIdStr):
          channelMap[chIdStr] = ChannelDef(id: ChannelId(chIdStr), semantics: csBarrier)
      of csQueue:
        chIdStr = "ch_queue"
        if not channelMap.hasKey(chIdStr):
          channelMap[chIdStr] = ChannelDef(id: ChannelId(chIdStr), semantics: csQueue, capacity: 64)
      of csBroadcast:
        chIdStr = "ch_broadcast"
        if not channelMap.hasKey(chIdStr):
          channelMap[chIdStr] = ChannelDef(id: ChannelId(chIdStr), semantics: csBroadcast)
      of csLatest:
        chIdStr = "ch_latest"
        if not channelMap.hasKey(chIdStr):
          channelMap[chIdStr] = ChannelDef(id: ChannelId(chIdStr), semantics: csLatest)
      of csDirect:
        chIdStr = "ch_direct"
        if not channelMap.hasKey(chIdStr):
          channelMap[chIdStr] = ChannelDef(id: ChannelId(chIdStr), semantics: csDirect)

    var condVal = none(EdgeCondition)
    if item.hasKey("condition") and item["condition"].kind != JNull:
      let cn = item["condition"]
      if cn.kind == JString and cn.getStr().strip().len > 0:
        if rawVer != "1.0":
          result = NormalizeResult(ok: false, error: "Edge '" & eidStr & "' condition must use the typed form (legacy strings are 1.0 only, C10.3)")
          return
        let tr = translateLegacyCondition(cn.getStr())
        if not tr.ok:
          result = NormalizeResult(ok: false, error: "Edge '" & eidStr & "': " & tr.message)
          return
        condVal = some(tr.cond)
        migratedLegacy = true
      elif cn.kind == JObject:
        if rawVer == "1.0":
          result = NormalizeResult(ok: false, error: "Edge '" & eidStr & "': typed EdgeCondition is refused by a 1.0 consumer (C-VER-1.2)")
          return
        let pr = parseEdgeConditionJson(cn)
        if not pr.ok:
          result = NormalizeResult(ok: false, error: "Edge '" & eidStr & "': " & pr.message)
          return
        condVal = some(pr.cond)
      elif cn.kind != JString:
        result = NormalizeResult(ok: false, error: "Edge '" & eidStr & "': condition must be a typed object or a legacy string")
        return

    var slotOpt = none(SlotId)
    if item.hasKey("slotId") and item["slotId"].kind == JString and item["slotId"].getStr().len > 0:
      let sName = item["slotId"].getStr()
      slotOpt = some(SlotId(sName))
      if not skipAutoSlot:
        ensureSlot(slotMap, sName)

    var isErr = (mk == mkError)
    if item.hasKey("isErrorEdge") and item["isErrorEdge"].kind == JBool:
      isErr = item["isErrorEdge"].getBool()

    let edgePcRes = parseOptionalPayloadContract(item, "Edge '" & eidStr & "'")
    if not edgePcRes.ok:
      result = NormalizeResult(ok: false, error: edgePcRes.error)
      return

    let eMeta = if item.hasKey("meta"): canonicalJson(item["meta"]) else: newJNull()
    edges.add(EdgeDef(
      id: EdgeId(eidStr),
      fromNode: NodeId(fromStr),
      toNode: NodeId(toStr),
      kind: mk,
      channelId: ChannelId(chIdStr),
      condition: condVal,
      slotId: slotOpt,
      isErrorEdge: isErr,
      payloadContract: edgePcRes.contract,
      meta: eMeta
    ))

  var slots: seq[SlotDecl] = @[]
  var slotKeys: seq[string] = @[]
  for k in slotMap.keys:
    slotKeys.add(k)
  sort(slotKeys)
  for k in slotKeys:
    slots.add(slotMap[k])

  var channels: seq[ChannelDef] = @[]
  var chKeys: seq[string] = @[]
  for k in channelMap.keys:
    chKeys.add(k)
  sort(chKeys)
  for k in chKeys:
    channels.add(channelMap[k])

  let g = GraphDef(
    schemaVersion: if migratedLegacy: CurrentSchemaVersion else: rawVer,
    id: graphId,
    name: graphName,
    entryNode: entryNode,
    maxSteps: maxSteps,
    conflictPolicy: conflictPol,
    slots: slots,
    channels: channels,
    nodes: nodes,
    edges: edges,
    meta: canonicalJson(graphMeta)
  )

  let vRes = validateGraph(g)
  if not vRes.ok:
    var msgs: seq[string] = @[]
    for iss in vRes.issues:
      if not (iss.message in msgs):
        msgs.add(iss.message)
    result = NormalizeResult(ok: false, graph: g, error: msgs.join("; "))
    return

  if vRes.hasCycles and not hasLoopGuard(g):
    result = NormalizeResult(
      ok: false,
      graph: g,
      error: "Unbounded cycle detected in graph without maxIterations guard"
    )
    return

  result = NormalizeResult(ok: true, graph: g, error: "")
