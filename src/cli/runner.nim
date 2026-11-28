## Normalisation JSON, résolution des rôles, caviardage et exécution des graphes CLI (I2, R9, R12, R28, R36, R37, D6).
import std/[algorithm, json, locks, options, os, strutils, tables]
import ../core/[ids, types, graph, validate, runtime]
import ../channels/channels
import ../llm/[types as llmTypes, keys, budget, mock, replay, gemini]
import ../tools/[types as toolTypes, provider]
import ../roles/[loader, factories]
import ../motifs/motifs
import ./[control, renderer]

const
  CanonicalTools* = [
    "dev_file_read",
    "dev_file_write",
    "dev_file_list",
    "dev_text_search",
    "dev_git_status",
    "dev_git_diff",
    "dev_git_log",
    "dev_shell",
    "web_search",
    "web_fetch",
    "doc_index",
    "doc_search",
    "doc_extract",
    "doc_check",
    "sql_query",
    "sql_schema",
    "sql_check"
  ]

  CanonicalNodeCategoryNames* = [
    "ncStart",
    "ncEnd",
    "ncLlm",
    "ncTool",
    "ncRouter",
    "ncMerge",
    "ncSubgraph"
  ]

type
  NormalizeResult* = object
    ok*: bool
    graph*: GraphDef
    error*: string

  RoleResolveResult* = object
    ok*: bool
    roles*: seq[RoleSpec]
    error*: string

  CliExecResult* = object
    exitCode*: int
    stdoutText*: string
    stderrText*: string
    traceJson*: JsonNode
    checkpointJson*: JsonNode

  CapturedToolFailure = object
    nodeId: string
    outputSlot: string
    step: int
    payloadJson: string

  FailureCaptureBoxObj = object
    lock: Lock
    initialized: bool
    items: seq[CapturedToolFailure]

  FailureCaptureBox = ref FailureCaptureBoxObj

proc `=destroy`(b: FailureCaptureBoxObj) =
  if b.initialized:
    deinitLock(b.lock)

proc newFailureCaptureBox(): FailureCaptureBox =
  var b = FailureCaptureBox(items: @[])
  initLock(b.lock)
  b.initialized = true
  result = b

proc parseNodeCategoryFlex*(s: string): Option[NodeCategory] =
  ## Parse un NodeCategory au format noyau ("start") ou E2E ("ncStart") (I6, R33).
  case s
  of "start", "ncStart": result = some(ncStart)
  of "end", "ncEnd": result = some(ncEnd)
  of "llm", "ncLlm": result = some(ncLlm)
  of "tool", "ncTool": result = some(ncTool)
  of "router", "ncRouter": result = some(ncRouter)
  of "merge", "ncMerge": result = some(ncMerge)
  of "subgraph", "ncSubgraph": result = some(ncSubgraph)
  else: result = none(NodeCategory)

proc parseMessageKindFlex*(s: string): Option[MessageKind] =
  ## Parse un MessageKind au format noyau ("control") ou E2E ("mkControl") (I6, R33).
  case s
  of "control", "mkControl": result = some(mkControl)
  of "data", "mkData": result = some(mkData)
  of "info", "mkInfo": result = some(mkInfo)
  of "error", "mkError": result = some(mkError)
  else: result = none(MessageKind)

proc parseChannelSemanticsFlex*(s: string): Option[ChannelSemantics] =
  ## Parse un ChannelSemantics au format noyau ("direct") ou E2E ("csDirect") (I6, R33).
  case s
  of "direct", "csDirect": result = some(csDirect)
  of "broadcast", "csBroadcast": result = some(csBroadcast)
  of "queue", "csQueue": result = some(csQueue)
  of "latest", "csLatest": result = some(csLatest)
  of "barrier", "csBarrier": result = some(csBarrier)
  else: result = none(ChannelSemantics)

proc defaultFactoryForCategory(cat: NodeCategory): string =
  case cat
  of ncStart: result = FactoryStart
  of ncEnd: result = FactoryEnd
  of ncLlm: result = FactoryLlm
  of ncTool: result = FactoryTool
  of ncRouter: result = FactoryRouter
  of ncMerge: result = FactoryMerge
  of ncSubgraph: result = FactorySubgraph

proc ensureSlot(slotMap: var OrderedTable[string, SlotDecl], name: string,
                slotType: SlotType = stAny, defaultVal: JsonNode = nil) =
  let trimmed = name.strip()
  if trimmed.len == 0:
    return
  if not slotMap.hasKey(trimmed):
    slotMap[trimmed] = SlotDecl(
      id: SlotId(trimmed),
      slotType: slotType,
      required: false,
      defaultValue: if defaultVal.isNil: newJNull() else: canonicalJson(defaultVal),
      conflictPolicy: none(ConflictPolicy)
    )

proc hasLoopGuard(g: GraphDef): bool =
  let nCount = g.nodes.len
  if nCount == 0:
    return true
  var idxMap = initTable[string, int]()
  var hasMaxIter = newSeq[bool](nCount)
  var hasSelfLoop = newSeq[bool](nCount)
  var adj = newSeq[seq[int]](nCount)
  for i, n in g.nodes:
    idxMap[$n.id] = i
    if not n.config.isNil and n.config.kind == JObject and n.config.hasKey("maxIterations"):
      if n.config["maxIterations"].kind == JInt and n.config["maxIterations"].getInt() > 0:
        hasMaxIter[i] = true

  for e in g.edges:
    let fStr = $e.fromNode
    let tStr = $e.toNode
    if idxMap.hasKey(fStr) and idxMap.hasKey(tStr):
      let u = idxMap[fStr]
      let v = idxMap[tStr]
      if u == v:
        hasSelfLoop[u] = true
      adj[u].add(v)

  var indexCounter = 0
  var indices = newSeq[int](nCount)
  var lowlink = newSeq[int](nCount)
  var onStack = newSeq[bool](nCount)
  for i in 0 ..< nCount:
    indices[i] = -1
  var stack: seq[int] = @[]
  var allGuarded = true

  proc strongConnect(v: int) =
    if not allGuarded:
      return
    indices[v] = indexCounter
    lowlink[v] = indexCounter
    indexCounter = indexCounter + 1
    stack.add(v)
    onStack[v] = true

    for w in adj[v]:
      if indices[w] < 0:
        strongConnect(w)
        if lowlink[w] < lowlink[v]:
          lowlink[v] = lowlink[w]
      elif onStack[w]:
        if indices[w] < lowlink[v]:
          lowlink[v] = indices[w]

    if lowlink[v] == indices[v]:
      var comp: seq[int] = @[]
      while true:
        let w = stack[^1]
        stack.setLen(stack.len - 1)
        onStack[w] = false
        comp.add(w)
        if w == v:
          break
      let isCyclic = (comp.len > 1) or (comp.len == 1 and hasSelfLoop[comp[0]])
      if isCyclic:
        var guarded = false
        for member in comp:
          if hasMaxIter[member]:
            guarded = true
            break
        if not guarded:
          allGuarded = false

  for v in 0 ..< nCount:
    if indices[v] < 0 and allGuarded:
      strongConnect(v)

  result = allGuarded

proc normalizeGraphJson*(raw: JsonNode): NormalizeResult =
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

  if not slotMap.hasKey("prompt"):
    slotMap["prompt"] = SlotDecl(
      id: SlotId("prompt"),
      slotType: stString,
      required: false,
      defaultValue: %"",
      conflictPolicy: none(ConflictPolicy)
    )

  var nodes: seq[NodeDef] = @[]
  var seenNodeIds: seq[string] = @[]
  for item in raw["nodes"].items:
    if item.kind != JObject:
      result = NormalizeResult(ok: false, error: "Each node must be a JSON object")
      return
    if not item.hasKey("id") or item["id"].kind != JString or item["id"].getStr().strip().len == 0:
      result = NormalizeResult(ok: false, error: "Node missing non-empty string 'id'")
      return
    let nidStr = item["id"].getStr()
    if nidStr in seenNodeIds:
      result = NormalizeResult(ok: false, error: "Duplicate NodeId '" & nidStr & "'")
      return
    seenNodeIds.add(nidStr)

    if not item.hasKey("category") or item["category"].kind != JString:
      result = NormalizeResult(ok: false, error: "Node '" & nidStr & "' missing string 'category'")
      return
    let catOpt = parseNodeCategoryFlex(item["category"].getStr())
    if catOpt.isNone:
      result = NormalizeResult(ok: false, error: "Unknown NodeCategory '" & item["category"].getStr() & "' on node '" & nidStr & "'")
      return
    let cat = catOpt.get()

    var factoryId = ""
    if item.hasKey("factoryId") and item["factoryId"].kind != JNull:
      if item["factoryId"].kind != JString:
        result = NormalizeResult(ok: false, error: "Node.factoryId must be a string")
        return
      factoryId = item["factoryId"].getStr()
    if factoryId.len == 0:
      factoryId = defaultFactoryForCategory(cat)

    var roleId = ""
    if item.hasKey("roleId") and item["roleId"].kind != JNull:
      if item["roleId"].kind != JString:
        result = NormalizeResult(ok: false, error: "Node.roleId must be a string")
        return
      roleId = item["roleId"].getStr()

    var toolName = ""
    if item.hasKey("toolName") and item["toolName"].kind != JNull:
      if item["toolName"].kind != JString:
        result = NormalizeResult(ok: false, error: "Node.toolName must be a string")
        return
      toolName = item["toolName"].getStr()

    var iid = InterlocutorId("")
    if item.hasKey("interlocutorId") and item["interlocutorId"].kind != JNull:
      if item["interlocutorId"].kind != JString:
        result = NormalizeResult(ok: false, error: "Node.interlocutorId must be a string")
        return
      iid = InterlocutorId(item["interlocutorId"].getStr())

    var reads: seq[SlotId] = @[]
    if item.hasKey("reads") and item["reads"].kind != JNull:
      if item["reads"].kind != JArray:
        result = NormalizeResult(ok: false, error: "Node.reads must be an array")
        return
      for r in item["reads"].items:
        if r.kind != JString:
          result = NormalizeResult(ok: false, error: "Node.reads items must be strings")
          return
        reads.add(SlotId(r.getStr()))
        ensureSlot(slotMap, r.getStr())

    var writes: seq[SlotId] = @[]
    if item.hasKey("writes") and item["writes"].kind != JNull:
      if item["writes"].kind != JArray:
        result = NormalizeResult(ok: false, error: "Node.writes must be an array")
        return
      for w in item["writes"].items:
        if w.kind != JString:
          result = NormalizeResult(ok: false, error: "Node.writes items must be strings")
          return
        writes.add(SlotId(w.getStr()))
        ensureSlot(slotMap, w.getStr())

    let hasExplicitConfig = item.hasKey("config") and item["config"].kind != JNull
    var cfg = newJObject()
    if hasExplicitConfig:
      if item["config"].kind != JObject:
        result = NormalizeResult(ok: false, error: "Node.config must be a JSON object")
        return
      cfg = canonicalJson(item["config"])

    const promotedKeys = [
      "promptTemplate", "model", "systemPrompt", "timeoutMs",
      "toolName", "toolArgs", "routes", "defaultTarget",
      "maxIterations", "approveOnIteration", "iterationSlot",
      "approvedSlot", "outputSlot", "captureToolError",
      "mergeMode", "sourceSlots", "asJsonString",
      "subgraphId", "subgraph", "inputMap", "outputMap"
    ]
    for pk in promotedKeys:
      if item.hasKey(pk) and item[pk].kind != JNull and not cfg.hasKey(pk):
        cfg[pk] = canonicalJson(item[pk])

    if not hasExplicitConfig and item.hasKey("maxIterations") and item["maxIterations"].kind == JInt:
      let mi = item["maxIterations"].getInt()
      if mi > 0:
        let hasApp = cfg.hasKey("approveOnIteration") and cfg["approveOnIteration"].kind == JInt
        if not hasApp or cfg["approveOnIteration"].getInt() < mi:
          cfg["approveOnIteration"] = %mi

    if cfg.hasKey("subgraph") and cfg["subgraph"].kind != JNull:
      if cfg["subgraph"].kind != JObject:
        result = NormalizeResult(ok: false, error: "Invalid inline subgraph on '" & nidStr & "': subgraph must be a JSON object")
        return
      let subNorm = normalizeGraphJson(cfg["subgraph"])
      if not subNorm.ok:
        result = NormalizeResult(ok: false, error: "Invalid inline subgraph on '" & nidStr & "': " & subNorm.error)
        return
      cfg["subgraph"] = graphToJson(subNorm.graph)

    if toolName.len == 0 and cfg.hasKey("toolName") and cfg["toolName"].kind == JString:
      toolName = cfg["toolName"].getStr()

    if cat == ncTool:
      if not (toolName in CanonicalTools):
        result = NormalizeResult(ok: false, error: "Node '" & nidStr & "' references unknown toolName '" & toolName & "'")
        return

    if cfg.hasKey("outputSlot") and cfg["outputSlot"].kind == JString:
      ensureSlot(slotMap, cfg["outputSlot"].getStr())
    if cfg.hasKey("iterationSlot") and cfg["iterationSlot"].kind == JString:
      ensureSlot(slotMap, cfg["iterationSlot"].getStr())
    if cfg.hasKey("approvedSlot") and cfg["approvedSlot"].kind == JString:
      ensureSlot(slotMap, cfg["approvedSlot"].getStr())
    if cfg.hasKey("maxIterations") and cfg["maxIterations"].kind == JInt and cfg["maxIterations"].getInt() > 0:
      if not cfg.hasKey("iterationSlot"):
        ensureSlot(slotMap, "iteration")
      if not cfg.hasKey("approvedSlot"):
        ensureSlot(slotMap, "approved")
    if cfg.hasKey("routes") and cfg["routes"].kind == JArray:
      for r in cfg["routes"].items:
        if r.kind == JObject and r.hasKey("whenSlot") and r["whenSlot"].kind == JString:
          ensureSlot(slotMap, r["whenSlot"].getStr())

    var nodeMeta = newJObject()
    if item.hasKey("meta") and item["meta"].kind != JNull:
      if item["meta"].kind != JObject:
        result = NormalizeResult(ok: false, error: "Node.meta must be a JSON object")
        return
      nodeMeta = canonicalJson(item["meta"])
      if nodeMeta.hasKey("subgraph") and nodeMeta["subgraph"].kind != JNull:
        if nodeMeta["subgraph"].kind != JObject:
          result = NormalizeResult(ok: false, error: "Invalid inline subgraph on '" & nidStr & "': subgraph must be a JSON object")
          return
        let subNorm = normalizeGraphJson(nodeMeta["subgraph"])
        if not subNorm.ok:
          result = NormalizeResult(ok: false, error: "Invalid inline subgraph on '" & nidStr & "': " & subNorm.error)
          return
        nodeMeta["subgraph"] = graphToJson(subNorm.graph)

    nodes.add(NodeDef(
      id: NodeId(nidStr),
      category: cat,
      factoryId: factoryId,
      roleId: roleId,
      toolName: toolName,
      interlocutorId: iid,
      reads: reads,
      writes: writes,
      config: canonicalJson(cfg),
      meta: canonicalJson(nodeMeta)
    ))

  let hasExplicitChannels = raw.hasKey("channels") and raw["channels"].kind != JNull
  var channelMap = initOrderedTable[string, ChannelDef]()
  if hasExplicitChannels:
    if raw["channels"].kind != JArray:
      result = NormalizeResult(ok: false, error: "GraphDef.channels must be an array")
      return
    for chItem in raw["channels"].items:
      if chItem.kind != JObject or not chItem.hasKey("id") or chItem["id"].kind != JString:
        result = NormalizeResult(ok: false, error: "ChannelDef requires string 'id'")
        return
      let chIdStr = chItem["id"].getStr()
      if channelMap.hasKey(chIdStr):
        result = NormalizeResult(ok: false, error: "Duplicate ChannelId '" & chIdStr & "'")
        return
      if not chItem.hasKey("semantics") or chItem["semantics"].kind != JString:
        result = NormalizeResult(ok: false, error: "Channel '" & chIdStr & "' missing semantics")
        return
      let semOpt = parseChannelSemanticsFlex(chItem["semantics"].getStr())
      if semOpt.isNone:
        result = NormalizeResult(ok: false, error: "Unknown ChannelSemantics '" & chItem["semantics"].getStr() & "'")
        return
      var capVal = 0
      if chItem.hasKey("capacity") and chItem["capacity"].kind != JNull:
        if chItem["capacity"].kind != JInt:
          result = NormalizeResult(ok: false, error: "Channel '" & chIdStr & "' capacity must be an integer")
          return
        capVal = chItem["capacity"].getInt()
      var allowed: seq[MessageKind] = @[]
      if chItem.hasKey("allowedKinds") and chItem["allowedKinds"].kind != JNull:
        if chItem["allowedKinds"].kind != JArray:
          result = NormalizeResult(ok: false, error: "Channel '" & chIdStr & "' allowedKinds must be an array")
          return
        for ak in chItem["allowedKinds"].items:
          if ak.kind != JString:
            result = NormalizeResult(ok: false, error: "Channel allowedKinds items must be strings")
            return
          let mkOpt = parseMessageKindFlex(ak.getStr())
          if mkOpt.isNone:
            result = NormalizeResult(ok: false, error: "Unknown MessageKind '" & ak.getStr() & "'")
            return
          allowed.add(mkOpt.get())
      let cMeta = if chItem.hasKey("meta"): canonicalJson(chItem["meta"]) else: newJNull()
      channelMap[chIdStr] = ChannelDef(
        id: ChannelId(chIdStr),
        semantics: semOpt.get(),
        capacity: capVal,
        allowedKinds: allowed,
        meta: cMeta
      )

  var edges: seq[EdgeDef] = @[]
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

    var condVal = ""
    if item.hasKey("condition") and item["condition"].kind == JString:
      condVal = item["condition"].getStr()

    var slotOpt = none(SlotId)
    if item.hasKey("slotId") and item["slotId"].kind == JString and item["slotId"].getStr().len > 0:
      let sName = item["slotId"].getStr()
      slotOpt = some(SlotId(sName))
      ensureSlot(slotMap, sName)

    var isErr = (mk == mkError)
    if item.hasKey("isErrorEdge") and item["isErrorEdge"].kind == JBool:
      isErr = item["isErrorEdge"].getBool()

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
    schemaVersion: raw["schemaVersion"].getStr(),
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

proc defaultFallbackRoleColor(roleId: string): string =
  case roleId
  of "architect": result = "cyan"
  of "developer": result = "green"
  of "reviewer": result = "yellow"
  of "researcher": result = "magenta"
  of "sql_auditor": result = "blue"
  of "moderator": result = "red"
  else: result = ""

proc makeFallbackRole(roleId: string, iid: InterlocutorId): RoleSpec =
  var tools: seq[string] = @[]
  for t in CanonicalTools:
    tools.add(t)
  let effIid = if not iid.isEmpty(): iid else: InterlocutorId(roleId)
  result = RoleSpec(
    schemaVersion: CurrentSchemaVersion,
    id: roleId,
    name: roleId,
    interlocutorId: effIid,
    color: defaultFallbackRoleColor(roleId),
    systemPrompt: "Role " & roleId,
    model: "",
    allowedTools: tools,
    temperature: UnsetTemperatureSentinel,
    maxTokens: 0,
    meta: newJObject()
  )

proc getInlineSubgraphJson(n: NodeDef): tuple[present: bool, node: JsonNode] =
  if not n.config.isNil and n.config.kind == JObject and
     n.config.hasKey("subgraph") and n.config["subgraph"].kind != JNull:
    result = (true, n.config["subgraph"])
  elif not n.meta.isNil and n.meta.kind == JObject and
       n.meta.hasKey("subgraph") and n.meta["subgraph"].kind != JNull:
    result = (true, n.meta["subgraph"])
  else:
    result = (false, nil)

proc resolveRolesRecursive(curGraph: GraphDef, requireExplicit: bool,
                           roles: var seq[RoleSpec]): Option[string] =
  for n in curGraph.nodes:
    let rid = n.roleId.strip()
    if rid.len > 0 and findRole(roles, rid).isNone:
      if requireExplicit:
        result = some("Node '" & $n.id & "' references unknown roleId '" & rid & "'")
        return
      else:
        roles.add(makeFallbackRole(rid, n.interlocutorId))

    if n.category == ncSubgraph:
      let subOpt = getInlineSubgraphJson(n)
      if subOpt.present:
        if subOpt.node.kind != JObject:
          result = some("Invalid inline subgraph on '" & $n.id & "': subgraph must be a JSON object")
          return
        let decRes = graphFromJson(subOpt.node)
        if decRes.issue.isSome:
          result = some("Invalid inline subgraph on '" & $n.id & "': " & decRes.issue.get().message)
          return
        let subErr = resolveRolesRecursive(decRes.graph, requireExplicit, roles)
        if subErr.isSome:
          result = subErr
          return
  result = none(string)

proc resolveRoles*(g: GraphDef, rolesDir: string, requireExplicit: bool,
                   appDir: string, isDemo: bool = false): RoleResolveResult =
  ## Résout le catalogue RoleSpec depuis --roles, cwd/roles ou repli déterministe récursif (I8, R32).
  var roles: seq[RoleSpec] = @[]
  if requireExplicit:
    let catRes = loadRolesDir(rolesDir)
    if not catRes.ok:
      let msg = if catRes.error.isSome: catRes.error.get().message else: "Failed loading roles directory"
      result = RoleResolveResult(ok: false, roles: @[], error: msg)
      return
    roles = catRes.catalog.roles
    let errOpt = resolveRolesRecursive(g, true, roles)
    if errOpt.isSome:
      result = RoleResolveResult(ok: false, roles: @[], error: errOpt.get())
      return
    result = RoleResolveResult(ok: true, roles: roles, error: "")
    return

  let cwdRoles = getCurrentDir() / "roles"
  if dirExists(cwdRoles):
    let catRes = loadRolesDir(cwdRoles)
    if catRes.ok:
      roles = catRes.catalog.roles
    else:
      let msg = if catRes.error.isSome: catRes.error.get().message else: "Failed loading roles directory: " & cwdRoles
      result = RoleResolveResult(ok: false, roles: @[], error: msg)
      return
  elif isDemo and appDir.len > 0:
    let binParentRoles = parentDir(appDir) / "roles"
    if dirExists(binParentRoles):
      let catRes = loadRolesDir(binParentRoles)
      if catRes.ok:
        roles = catRes.catalog.roles
      else:
        let msg = if catRes.error.isSome: catRes.error.get().message else: "Failed loading roles directory: " & binParentRoles
        result = RoleResolveResult(ok: false, roles: @[], error: msg)
        return

  let errOpt = resolveRolesRecursive(g, false, roles)
  if errOpt.isSome:
    result = RoleResolveResult(ok: false, roles: @[], error: errOpt.get())
    return

  sort(roles, proc(a, b: RoleSpec): int = cmp(a.id, b.id))
  result = RoleResolveResult(ok: true, roles: roles, error: "")

proc collectSecretsFromKeysFile(path: string, secrets: var seq[string]) =
  if path.len == 0 or not fileExists(path):
    return
  let res = loadKeysFile(path)
  if res.ok:
    for s in collectSecretValues(res.keys):
      if s.len > 0 and not (s in secrets):
        secrets.add(s)
    return
  try:
    for rawLine in readFile(path).splitLines():
      let line = rawLine.strip()
      if line.len == 0 or line.startsWith("#"):
        continue
      let colonIdx = line.find(':')
      if colonIdx > 0:
        let val = line[(colonIdx + 1) .. ^1].strip().strip(chars = {'"', '\''})
        if val.len > 0 and not (val in secrets):
          secrets.add(val)
      else:
        let eqIdx = line.find('=')
        if eqIdx > 0:
          let val = line[(eqIdx + 1) .. ^1].strip().strip(chars = {'"', '\''})
          if val.len > 0 and not (val in secrets):
            secrets.add(val)
  except CatchableError:
    discard

proc collectKeysDirFiles(dirPath: string, secrets: var seq[string]) =
  if dirPath.len == 0 or not dirExists(dirPath):
    return
  var keyFiles: seq[string] = @[]
  try:
    for kind, entryPath in walkDir(dirPath):
      if kind in {pcFile, pcLinkToFile}:
        let name = extractFilename(entryPath)
        if name == ".keys" or name.endsWith(".keys"):
          keyFiles.add(entryPath)
  except CatchableError:
    return
  sort(keyFiles)
  for kf in keyFiles:
    collectSecretsFromKeysFile(kf, secrets)

proc collectRedactionSecrets*(workspaceRoots: openArray[string], explicitKeysPaths: openArray[string]): seq[string] =
  ## Collecte les secrets locaux des workspaces, clés explicites et variables d'environnement pour caviardage (R37).
  var secrets: seq[string] = @[]
  for kp in explicitKeysPaths:
    if kp.len > 0:
      collectSecretsFromKeysFile(kp, secrets)
  let envKeysPath = getEnv("NIMGRAPH_KEYS", "").strip()
  if envKeysPath.len > 0:
    collectSecretsFromKeysFile(envKeysPath, secrets)
  for wsRoot in workspaceRoots:
    if wsRoot.len > 0:
      collectSecretsFromKeysFile(wsRoot / ".keys", secrets)
      collectSecretsFromKeysFile(wsRoot / "docs" / ".keys", secrets)
      collectKeysDirFiles(wsRoot, secrets)
      collectKeysDirFiles(wsRoot / "docs", secrets)
  for envName in [
    "GEMINI_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
    "NIMGRAPH_API_KEY", "GOOGLE_API_KEY", "API_KEY"
  ]:
    let v = getEnv(envName, "").strip()
    if v.len > 0 and not (v in secrets):
      secrets.add(v)
  result = secrets

proc collectRedactionSecrets*(workspaceRoot: string, explicitKeysPath: string = ""): seq[string] =
  ## Collecte les secrets locaux du workspace et variables d'environnement pour caviardage (R37).
  var kpList: seq[string] = @[]
  if explicitKeysPath.len > 0:
    kpList.add(explicitKeysPath)
  result = collectRedactionSecrets(@[workspaceRoot], kpList)

proc redactJsonNode*(node: JsonNode, secrets: openArray[string]): JsonNode =
  ## Caviarde récursivement toutes les chaînes d'un JsonNode de manière canonique (R12, R37).
  if node.isNil:
    result = newJNull()
  else:
    case node.kind
    of JString:
      result = newJString(redactSecrets(node.getStr(), secrets))
    of JArray:
      var arr = newJArray()
      for item in node.items:
        arr.add(redactJsonNode(item, secrets))
      result = canonicalJson(arr)
    of JObject:
      var obj = newJObject()
      var keysList: seq[string] = @[]
      for k in node.keys:
        keysList.add(k)
      sort(keysList)
      for k in keysList:
        obj[k] = redactJsonNode(node[k], secrets)
      result = obj
    else:
      result = cloneJson(node)

proc wrapToolProviderWithRedaction*(base: ToolProvider, secrets: seq[string]): ToolProvider =
  ## Enveloppe un ToolProvider pour caviarder les secrets dans ses sorties et erreurs (R37).
  if secrets.len == 0:
    result = base
    return
  let secCopy = secrets
  result = ToolProvider(
    registerTool: base.registerTool,
    hasTool: base.hasTool,
    listTools: base.listTools,
    run: proc(name: string, args: JsonNode): ToolResult {.gcsafe.} =
      var res = base.run(name, args)
      res.error = redactSecrets(res.error, secCopy)
      res.output = redactJsonNode(res.output, secCopy)
      res.meta = redactJsonNode(res.meta, secCopy)
      result = res
  )

proc makeZeroBudgetClient(modelName: string): LlmClient =
  let m = if modelName.len > 0: modelName else: "mock-model"
  result = LlmClient(
    kind: lpMock,
    model: m,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      discard req
      result = llmErr(makeLlmError(lekBudget, "errBudgetExceeded", "LLM budget limit 0.0 EUR exceeded"))
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      discard req
      if onChunk.isNil:
        discard
      result = llmErr(makeLlmError(lekBudget, "errBudgetExceeded", "LLM budget limit 0.0 EUR exceeded"))
  )

proc buildLlmClientForMode(mode: string, hasMaxBudget: bool, maxBudgetEur: float,
                           workspaceRoot: string, explicitKeysPath: string,
                           replayFilePath: string, secrets: seq[string],
                           trackerOut: var BudgetTracker): tuple[ok: bool, client: LlmClient, error: string] =
  if hasMaxBudget and maxBudgetEur == 0.0:
    if mode == "gemini":
      # En mode gemini, vérifier d'abord la présence des clés
      discard
    else:
      return (true, makeZeroBudgetClient("mock-model"), "")

  let effectiveCap = if hasMaxBudget: maxBudgetEur else: DefaultMaxBudgetEur
  if effectiveCap > 0.0:
    let bRes = newBudgetTracker(effectiveCap)
    if not bRes.ok:
      let msg = if bRes.error.isSome: bRes.error.get().message else: "Invalid budget cap"
      return (false, LlmClient(), msg)
    trackerOut = bRes.tracker

  case mode
  of "mock":
    let cli = newMockLlmClient(MockLlmConfig(
      model: "mock-model",
      mode: mmEcho,
      budget: trackerOut
    ))
    result = (true, cli, "")
  of "replay":
    let rPath = if replayFilePath.len > 0: replayFilePath
                else: getEnv("NIMGRAPH_REPLAY_FILE", "").strip()
    if rPath.len == 0:
      return (false, LlmClient(), "Replay mode requires --replay-file or NIMGRAPH_REPLAY_FILE")
    let trRes = loadReplayTrace(rPath)
    if not trRes.ok:
      let msg = if trRes.error.isSome: trRes.error.get().message else: "Failed to load replay trace"
      return (false, LlmClient(), msg)
    let rCli = newReplayLlmClient(trRes.trace)
    if not rCli.ok:
      let msg = if rCli.error.isSome: rCli.error.get().message else: "Failed to create replay client"
      return (false, LlmClient(), msg)
    result = (true, rCli.client, "")
  of "gemini":
    var apiKey = SecretValue()
    var keysToTry = ""
    if explicitKeysPath.len > 0:
      keysToTry = explicitKeysPath
    elif getEnv("NIMGRAPH_KEYS", "").strip().len > 0:
      keysToTry = getEnv("NIMGRAPH_KEYS", "").strip()
    elif fileExists(workspaceRoot / ".keys"):
      keysToTry = workspaceRoot / ".keys"

    if keysToTry.len > 0:
      let kRes = loadKeysFile(keysToTry)
      if not kRes.ok:
        let msg = if kRes.error.isSome: kRes.error.get().message else: "Failed loading .keys file"
        return (false, LlmClient(), msg)
      apiKey = kRes.keys.geminiKey

    if apiKey.isEmpty:
      let envKey = getEnv("GEMINI_API_KEY", "").strip()
      if envKey.len > 0:
        apiKey = initSecret(envKey)

    if apiKey.isEmpty:
      return (false, LlmClient(), "Missing .keys or GEMINI_API_KEY for gemini mode (fail-closed)")

    if hasMaxBudget and maxBudgetEur == 0.0:
      return (true, makeZeroBudgetClient("gemini-3.8-flash"), "")

    let gCli = newGeminiLlmClient(GeminiConfig(
      apiKey: apiKey,
      model: "gemini-3.8-flash",
      budget: trackerOut,
      extraSecrets: secrets
    ))
    result = (true, gCli, "")
  else:
    result = (false, LlmClient(), "Unsupported execution mode: " & mode)

proc resolveOutSlotForNode(n: NodeDef): string =
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey("outputSlot") and n.config["outputSlot"].kind == JString:
    let s = n.config["outputSlot"].getStr().strip()
    if s.len > 0:
      return s
  if not n.meta.isNil and n.meta.kind == JObject and n.meta.hasKey("outputSlot") and n.meta["outputSlot"].kind == JString:
    let s = n.meta["outputSlot"].getStr().strip()
    if s.len > 0:
      return s
  if n.writes.len > 0:
    return $n.writes[0]
  result = ""

proc wrapToolRunnerWithFailureCapture(base: NodeRunner, box: FailureCaptureBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let outc = base.run(ctx)
      if outc.err.isSome:
        let outSlot = resolveOutSlotForNode(ctx.node)
        if outSlot.len > 0:
          let errVal = outc.err.get()
          let payload = if not errVal.meta.isNil and errVal.meta.kind == JObject:
                          errVal.meta
                        else:
                          toolResultToJson(toolErr(errVal.message))
          acquire(box.lock)
          try:
            box.items.add(CapturedToolFailure(
              nodeId: $ctx.node.id,
              outputSlot: outSlot,
              step: ctx.step,
              payloadJson: toCanonicalJsonString(payload)
            ))
          finally:
            release(box.lock)
      result = outc
  )

proc filterDisplayAndTraceEvents(events: seq[InfoEvent], secrets: seq[string]): seq[InfoEvent] =
  var filtered: seq[InfoEvent] = @[]
  for ev in events:
    if ev.kind == "usage":
      continue
    if ev.kind == "tool" and not ev.meta.isNil and ev.meta.kind == JObject:
      if ev.meta.hasKey("ok") and ev.meta["ok"].kind == JBool and not ev.meta["ok"].getBool():
        continue
    if ev.kind in ["utterance", "tool", "error"]:
      var cleanEv = ev
      cleanEv.text = redactSecrets(ev.text, secrets)
      cleanEv.meta = redactJsonNode(ev.meta, secrets)
      filtered.add(cleanEv)
  result = filtered

proc buildE2eTraceJson(g: GraphDef, mode, prompt: string, runRes: RunResult,
                       tracker: BudgetTracker, displayEvents: seq[InfoEvent],
                       capturedFails: seq[CapturedToolFailure],
                       secrets: seq[string]): JsonNode =
  let snap = if tracker.isNil: BudgetSnapshot() else: snapshot(tracker)
  var usageEvents: seq[InfoEvent] = @[]
  for ev in runRes.trace.infoEvents:
    if ev.kind == "usage":
      usageEvents.add(ev)

  var inTok = 0'i64
  var outTok = 0'i64
  var reqCount = 0
  var spent = 0.0
  # Sommation déterministe dans l'ordre figé (step, nodeId, seq) de trace.infoEvents (R12)
  if usageEvents.len > 0 and (snap.requestCount == 0 or usageEvents.len == snap.requestCount):
    reqCount = usageEvents.len
    for ev in usageEvents:
      if not ev.meta.isNil and ev.meta.kind == JObject:
        var evIn = 0'i64
        var evOut = 0'i64
        if ev.meta.hasKey("inputTokens") and ev.meta["inputTokens"].kind == JInt:
          evIn = max(0'i64, ev.meta["inputTokens"].getBiggestInt())
          inTok = inTok + evIn
        if ev.meta.hasKey("outputTokens") and ev.meta["outputTokens"].kind == JInt:
          evOut = max(0'i64, ev.meta["outputTokens"].getBiggestInt())
          outTok = outTok + evOut
        var evCost = 0.0
        if ev.meta.hasKey("estimatedCostEur") and ev.meta["estimatedCostEur"].kind in {JFloat, JInt}:
          evCost = ev.meta["estimatedCostEur"].getFloat()
        if evCost <= 0.0 and (evIn > 0 or evOut > 0) and snap.requestCount > 0:
          let mName = if ev.meta.hasKey("model") and ev.meta["model"].kind == JString: ev.meta["model"].getStr() else: ""
          evCost = estimateCostEur(evIn, evOut, pricingForModel(mName))
        spent = spent + max(0.0, evCost)
  else:
    inTok = snap.inputTokens
    outTok = snap.outputTokens
    reqCount = snap.requestCount
    spent = snap.spentEur

  var usageObj = newJObject()
  usageObj["inputTokens"] = %inTok
  usageObj["outputTokens"] = %outTok
  usageObj["requestCount"] = %reqCount
  usageObj["spentEur"] = %spent

  var evArr = newJArray()
  for ev in displayEvents:
    evArr.add(infoEventToJson(ev))

  type
    ProjectedDelta = object
      step: int
      isReal: bool
      nodeId: string
      seqInNode: int
      slot: string
      value: JsonNode

  var projectedDeltas: seq[ProjectedDelta] = @[]
  var committedDeltas: seq[tuple[nodeId: string, slot: string, step: int]] = @[]
  var latestCommittedStep = initTable[string, int]()
  for rec in runRes.trace.records:
    if rec.kind == teDeltaApplied and not rec.details.isNil and rec.details.kind == JObject:
      let slotStr = if rec.details.hasKey("slotId") and rec.details["slotId"].kind == JString:
                      rec.details["slotId"].getStr()
                    else:
                      ""
      let seqInNodeVal = if rec.details.hasKey("seqInNode") and rec.details["seqInNode"].kind == JInt:
                           rec.details["seqInNode"].getInt()
                         else:
                           0
      let valNode = if rec.details.hasKey("value"): redactJsonNode(rec.details["value"], secrets) else: newJNull()
      if slotStr.len > 0:
        committedDeltas.add((nodeId: $rec.nodeId, slot: slotStr, step: rec.step))
        if not latestCommittedStep.hasKey(slotStr) or rec.step > latestCommittedStep[slotStr]:
          latestCommittedStep[slotStr] = rec.step
      projectedDeltas.add(ProjectedDelta(
        step: rec.step,
        isReal: true,
        nodeId: $rec.nodeId,
        seqInNode: seqInNodeVal,
        slot: slotStr,
        value: valNode
      ))

  var finalStateObj = redactJsonNode(runRes.trace.finalState, secrets)
  if finalStateObj.kind != JObject:
    finalStateObj = newJObject()
  if not finalStateObj.hasKey("slots") or finalStateObj["slots"].kind != JObject:
    finalStateObj["slots"] = newJObject()
  var slotsObj = finalStateObj["slots"]
  var verVal = if finalStateObj.hasKey("version") and finalStateObj["version"].kind == JInt:
                 finalStateObj["version"].getInt()
               else:
                 0

  var sortedFails = capturedFails
  sort(sortedFails, proc(a, b: CapturedToolFailure): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.nodeId, b.nodeId)
    if result == 0:
      result = cmp(a.outputSlot, b.outputSlot)
  )
  for cf in sortedFails:
    if cf.outputSlot.len > 0 and not ((cf.nodeId, cf.outputSlot, cf.step) in committedDeltas):
      var parsedPayload = newJNull()
      try:
        parsedPayload = redactJsonNode(parseJson(cf.payloadJson), secrets)
      except CatchableError:
        parsedPayload = newJNull()
      let dominatedByCommit = latestCommittedStep.hasKey(cf.outputSlot) and
                              latestCommittedStep[cf.outputSlot] >= cf.step
      if not dominatedByCommit:
        slotsObj[cf.outputSlot] = parsedPayload
      verVal = verVal + 1
      projectedDeltas.add(ProjectedDelta(
        step: cf.step,
        isReal: false,
        nodeId: cf.nodeId,
        seqInNode: 0,
        slot: cf.outputSlot,
        value: parsedPayload
      ))

  sort(projectedDeltas, proc(a, b: ProjectedDelta): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.isReal, b.isReal)
    if result == 0:
      result = cmp(a.nodeId, b.nodeId)
    if result == 0:
      result = cmp(a.seqInNode, b.seqInNode)
    if result == 0:
      result = cmp(a.slot, b.slot)
  )

  var deltasArr = newJArray()
  for pd in projectedDeltas:
    var dObj = newJObject()
    dObj["nodeId"] = %pd.nodeId
    dObj["slot"] = %pd.slot
    dObj["step"] = %pd.step
    dObj["value"] = pd.value
    deltasArr.add(canonicalJson(dObj))

  finalStateObj["slots"] = canonicalJson(slotsObj)
  finalStateObj["version"] = %verVal

  var traceObj = newJObject()
  traceObj["deltas"] = deltasArr
  traceObj["events"] = evArr
  traceObj["finalState"] = canonicalJson(finalStateObj)
  traceObj["graphHash"] = %runRes.trace.graphHash
  traceObj["graphId"] = %g.id
  traceObj["initialState"] = redactJsonNode(runRes.trace.initialState, secrets)
  traceObj["mode"] = %mode
  traceObj["prompt"] = %redactSecrets(prompt, secrets)
  traceObj["runId"] = %($runRes.trace.runId)
  traceObj["schemaVersion"] = %CurrentSchemaVersion
  traceObj["status"] = %(if runRes.status == rsCompleted: "ok" else: "error")
  traceObj["usage"] = canonicalJson(usageObj)
  if runRes.error.isSome:
    traceObj["error"] = redactJsonNode(runtimeErrorToJson(runRes.error.get()), secrets)
  else:
    traceObj["error"] = newJNull()
  result = canonicalJson(traceObj)

proc buildE2eCheckpointJson(g: GraphDef, runRes: RunResult,
                            finalStateWithFails: JsonNode,
                            secrets: seq[string]): JsonNode =
  var completed: seq[string] = @[]
  for rec in runRes.trace.records:
    if rec.kind == teNodeFinish and not rec.nodeId.isEmpty():
      let s = $rec.nodeId
      if not (s in completed):
        completed.add(s)
  sort(completed)

  var compArr = newJArray()
  for nid in completed:
    compArr.add(%nid)

  var stepVal = 0
  var nextSeqVal = 1'i64
  var readyArr = newJArray()
  var chStates = newJObject()
  if runRes.lastCheckpoint.isSome:
    let cp = runRes.lastCheckpoint.get()
    stepVal = cp.step
    nextSeqVal = cp.nextSeq
    for rn in cp.readyNodes:
      readyArr.add(%($rn))
    chStates = redactJsonNode(cp.channelStates, secrets)

  var ckptObj = newJObject()
  ckptObj["channelStates"] = chStates
  ckptObj["completedNodes"] = compArr
  ckptObj["graphId"] = %g.id
  ckptObj["nextSeq"] = %nextSeqVal
  ckptObj["readyNodes"] = readyArr
  ckptObj["runId"] = %($runRes.trace.runId)
  ckptObj["schemaVersion"] = %CurrentSchemaVersion
  ckptObj["state"] = canonicalJson(finalStateWithFails)
  ckptObj["status"] = %(if runRes.status == rsCompleted: "completed" else: "failed")
  ckptObj["step"] = %stepVal
  result = canonicalJson(ckptObj)

proc loadAndParseJson(path: string, kindLabel: string): tuple[ok: bool, doc: JsonNode, error: string] =
  if not fileExists(path):
    return (false, nil, kindLabel & " file not found: " & path)
  var raw = ""
  try:
    raw = readFile(path)
  except CatchableError as e:
    return (false, nil, "Failed to read " & kindLabel & " (" & path & "): " & e.msg)
  var doc: JsonNode = nil
  try:
    doc = parseJson(raw)
  except CatchableError as e:
    return (false, nil, "Invalid JSON in " & kindLabel & " (" & path & "): " & e.msg)
  let verIssue = checkSchemaVersion(doc)
  if verIssue.isSome:
    return (false, nil, verIssue.get().message & " in " & kindLabel & ": " & path)
  result = (true, doc, "")

proc writeArtifactFile(path: string, content: string): tuple[ok: bool, error: string] =
  try:
    let parent = parentDir(path)
    if parent.len > 0 and not dirExists(parent):
      return (false, "Target directory does not exist: " & parent)
    writeFile(path, content & "\n")
    result = (true, "")
  except CatchableError as e:
    result = (false, "Failed writing file '" & path & "': " & e.msg)

proc mergeSecretLists(baseSecrets: seq[string], extraSecrets: openArray[string]): seq[string] =
  var merged = baseSecrets
  for s in extraSecrets:
    if s.len > 0 and not (s in merged):
      merged.add(s)
  result = merged

proc executeNormalizedGraph*(g: GraphDef, roles: seq[RoleSpec], mode: string,
                             layout: string, width: int, noColor: bool,
                             hasMaxBudget: bool, maxBudgetEur: float,
                             concurrency: int, prompt: string,
                             tracePath: string, checkpointPath: string,
                             workspaceRoot: string, allowWrite: bool, allowShell: bool,
                             allowLiveWeb: bool, explicitKeysPath: string,
                             replayFilePath: string, jsonOutput: bool,
                             noColorEnv: string = "",
                             extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute un GraphDef normalisé avec suivi budgétaire, caviardage et rendu coloré (D2, D6, R28, R35, R37).
  let secrets = mergeSecretLists(collectRedactionSecrets(workspaceRoot, explicitKeysPath), extraSecrets)
  let cleanPrompt = redactSecrets(prompt, secrets)

  var tracker: BudgetTracker = nil
  let effReplayFile = if replayFilePath.len > 0: replayFilePath
                      elif not g.meta.isNil and g.meta.kind == JObject and g.meta.hasKey("replayFile") and g.meta["replayFile"].kind == JString:
                        g.meta["replayFile"].getStr()
                      else: ""
  let llmRes = buildLlmClientForMode(
    mode, hasMaxBudget, maxBudgetEur, workspaceRoot,
    explicitKeysPath, effReplayFile, secrets, tracker
  )
  if not llmRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(llmRes.error, secrets))

  var webFx = getEnv("NIMGRAPH_WEB_FIXTURES", "").strip()
  if webFx.len == 0:
    let candidate = parentDir(getAppDir()) / "tests" / "e2e" / "fixtures" / "web" / "mock_web_fixtures.json"
    if fileExists(candidate):
      webFx = candidate

  let baseProvider = defaultToolProvider(
    workspaceRoot = workspaceRoot,
    allowShell = allowShell,
    allowWrite = allowWrite,
    webFixturesPath = webFx,
    allowLiveWeb = allowLiveWeb
  )
  let safeProvider = wrapToolProviderWithRedaction(baseProvider, secrets)

  let exec = if concurrency > 1: concurrentExecutor(concurrency) else: sequentialExecutor()
  let deps = RoleRuntimeDeps(
    llmClient: llmRes.client,
    toolProvider: safeProvider,
    roles: roles,
    executor: exec,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter(),
    strictErrorPaths: false
  )

  var reg = buildNodeRegistry(deps, g)
  let failBox = newFailureCaptureBox()
  for idx in 0 ..< reg.len:
    if reg[idx].factoryId in [FactoryTool, "role.tool", "ncTool"]:
      reg[idx].runner = wrapToolRunnerWithFailureCapture(reg[idx].runner, failBox)

  let runCfg = RunConfig(
    runId: RunId("cli-run"),
    rng: defaultRng(),
    clock: defaultClock(),
    eventSink: noopEventSink(),
    executor: exec,
    channelRouter: some(newChannelRouter()),
    initialValues: @[(slotId: SlotId("prompt"), value: %cleanPrompt)]
  )
  let runRes = runGraph(g, reg, runCfg)
  let displayEvents = filterDisplayAndTraceEvents(runRes.trace.infoEvents, secrets)

  var capturedFails: seq[CapturedToolFailure] = @[]
  acquire(failBox.lock)
  try:
    capturedFails = failBox.items
  finally:
    release(failBox.lock)

  let traceJson = buildE2eTraceJson(
    g, mode, cleanPrompt, runRes, tracker, displayEvents, capturedFails, secrets
  )
  let ckptJson = buildE2eCheckpointJson(g, runRes, traceJson["finalState"], secrets)

  if tracePath.len > 0:
    let wRes = writeArtifactFile(tracePath, toCanonicalJsonString(traceJson, prettyMode = true))
    if not wRes.ok:
      return CliExecResult(exitCode: 1, stderrText: redactSecrets(wRes.error, secrets))

  if checkpointPath.len > 0:
    let wRes = writeArtifactFile(checkpointPath, toCanonicalJsonString(ckptJson, prettyMode = true))
    if not wRes.ok:
      return CliExecResult(exitCode: 1, stderrText: redactSecrets(wRes.error, secrets))

  let outText = if jsonOutput:
                  toCanonicalJsonString(traceJson, prettyMode = true)
                else:
                  redactSecrets(
                    renderEvents(displayEvents, layout = layout, width = width,
                                 noColor = noColor, roles = roles, noColorEnv = noColorEnv),
                    secrets
                  )

  if runRes.status != rsCompleted:
    let errMsg = if runRes.error.isSome: runRes.error.get().message else: "Graph execution failed"
    return CliExecResult(
      exitCode: 1,
      stdoutText: outText,
      stderrText: redactSecrets(errMsg, secrets),
      traceJson: traceJson,
      checkpointJson: ckptJson
    )

  result = CliExecResult(
    exitCode: 0,
    stdoutText: outText,
    stderrText: "",
    traceJson: traceJson,
    checkpointJson: ckptJson
  )

proc executeNodesCommand*(jsonOutput: bool = false): CliExecResult =
  ## Exécute la sous-commande `nodes` listant NodeCategory et les 17 outils canoniques.
  if jsonOutput:
    var cats = newJArray()
    for c in CanonicalNodeCategoryNames:
      cats.add(%c)
    var tools = newJArray()
    for t in CanonicalTools:
      tools.add(%t)
    let payload = canonicalJson(%*{
      "nodeCategories": cats,
      "tools": tools
    })
    return CliExecResult(exitCode: 0, stdoutText: toCanonicalJsonString(payload, prettyMode = true))
  var lines: seq[string] = @[]
  lines.add("NodeCategories: " & CanonicalNodeCategoryNames.join(", "))
  lines.add("Tools (" & $CanonicalTools.len & "): " & CanonicalTools.join(", "))
  result = CliExecResult(exitCode: 0, stdoutText: lines.join("\n"))

proc executeMotifsCommand*(jsonOutput: bool = false): CliExecResult =
  ## Exécute la sous-commande `motifs` listant les 8 motifs canoniques (SPEC 10).
  let infos = listMotifs()
  if jsonOutput:
    var arr = newJArray()
    for m in infos:
      arr.add(%*{"name": m.name, "description": m.description, "hasCycles": m.hasCycles})
    return CliExecResult(exitCode: 0, stdoutText: toCanonicalJsonString(canonicalJson(%*{"motifs": arr}), prettyMode = true))
  var names: seq[string] = @[]
  for m in infos:
    names.add(m.name)
  result = CliExecResult(
    exitCode: 0,
    stdoutText: "Motifs (" & $names.len & "): " & names.join(", ")
  )

proc executeValidateCommand*(graphPath: string, rolesDir: string,
                             hasRolesFlag: bool, jsonOutput: bool = false,
                             extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `validate` en mode fermé (I2, V1-V8).
  let secrets = mergeSecretLists(collectRedactionSecrets(getCurrentDir()), extraSecrets)
  let loadRes = loadAndParseJson(graphPath, "GraphDef")
  if not loadRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))

  let normRes = normalizeGraphJson(loadRes.doc)
  if not normRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(normRes.error, secrets))

  let roleRes = resolveRoles(normRes.graph, rolesDir, hasRolesFlag, getAppDir())
  if not roleRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(roleRes.error, secrets))

  if jsonOutput:
    let payload = canonicalJson(%*{
      "valid": true,
      "schemaVersion": normRes.graph.schemaVersion,
      "id": normRes.graph.id,
      "nodes": normRes.graph.nodes.len,
      "edges": normRes.graph.edges.len
    })
    return CliExecResult(exitCode: 0, stdoutText: redactSecrets(toCanonicalJsonString(payload, prettyMode = true), secrets))

  result = CliExecResult(
    exitCode: 0,
    stdoutText: redactSecrets(
      "VALID schemaVersion=" & normRes.graph.schemaVersion &
      " id=" & normRes.graph.id &
      " nodes=" & $normRes.graph.nodes.len &
      " edges=" & $normRes.graph.edges.len,
      secrets
    )
  )

proc executeInspectCommand*(artifactPath: string, jsonOutput: bool = false,
                            extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `inspect` sur un GraphDef, TraceFile ou Checkpoint JSON (I2).
  let secrets = mergeSecretLists(collectRedactionSecrets(getCurrentDir()), extraSecrets)
  let loadRes = loadAndParseJson(artifactPath, "Artifact")
  if not loadRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))

  let doc = loadRes.doc
  let sv = doc["schemaVersion"].getStr()
  var artKind = ""
  var summary = ""

  if doc.hasKey("nodes") and doc["nodes"].kind == JArray and doc.hasKey("edges") and doc["edges"].kind == JArray:
    artKind = "GraphDef"
    summary = "nodes=" & $doc["nodes"].len & " edges=" & $doc["edges"].len
  elif (doc.hasKey("events") or doc.hasKey("infoEvents")) and doc.hasKey("finalState"):
    artKind = "TraceFile"
    let evLen = if doc.hasKey("events") and doc["events"].kind == JArray: doc["events"].len
                elif doc.hasKey("infoEvents") and doc["infoEvents"].kind == JArray: doc["infoEvents"].len
                else: 0
    let st = if doc.hasKey("status") and doc["status"].kind == JString: doc["status"].getStr() else: "unknown"
    summary = "events=" & $evLen & " status=" & st
  elif (doc.hasKey("completedNodes") or doc.hasKey("readyNodes")) and doc.hasKey("state"):
    artKind = "Checkpoint"
    let stepVal = if doc.hasKey("step") and doc["step"].kind == JInt: doc["step"].getInt() else: 0
    let cLen = if doc.hasKey("completedNodes") and doc["completedNodes"].kind == JArray: doc["completedNodes"].len
               elif doc.hasKey("readyNodes") and doc["readyNodes"].kind == JArray: doc["readyNodes"].len
               else: 0
    let st = if doc.hasKey("status") and doc["status"].kind == JString: doc["status"].getStr() else: "unknown"
    summary = "step=" & $stepVal & " completedNodes=" & $cLen & " status=" & st
  else:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets("Unknown persisted artifact structure: " & artifactPath, secrets))

  if jsonOutput:
    let payload = canonicalJson(%*{
      "artifact": artKind,
      "schemaVersion": sv,
      "summary": summary
    })
    return CliExecResult(exitCode: 0, stdoutText: redactSecrets(toCanonicalJsonString(payload, prettyMode = true), secrets))

  result = CliExecResult(
    exitCode: 0,
    stdoutText: redactSecrets("Artifact: " & artKind & " schemaVersion=" & sv & " " & summary, secrets)
  )

proc decodeTraceInfoEvents(doc: JsonNode): tuple[ok: bool, events: seq[InfoEvent], error: string] =
  let evNode = if doc.hasKey("events"): doc["events"]
               elif doc.hasKey("infoEvents"): doc["infoEvents"]
               else: nil
  if evNode.isNil or evNode.kind != JArray:
    return (false, @[], "TraceFile missing 'events' or 'infoEvents' array")
  var events: seq[InfoEvent] = @[]
  for item in evNode.items:
    let evRes = infoEventFromJson(item)
    if evRes.issue.isSome:
      return (false, @[], evRes.issue.get().message)
    events.add(evRes.ev)
  result = (true, events, "")

proc validateReplayTraceDoc(doc: JsonNode): tuple[ok: bool, error: string] =
  if doc.isNil or doc.kind != JObject:
    return (false, "TraceFile root must be a JSON object")
  if not doc.hasKey("graphId") or doc["graphId"].kind != JString or doc["graphId"].getStr().strip().len == 0:
    return (false, "TraceFile missing non-empty string field 'graphId'")
  if not doc.hasKey("status") or doc["status"].kind != JString:
    return (false, "TraceFile missing string field 'status'")
  let statusVal = doc["status"].getStr()
  if statusVal notin ["ok", "error", "completed", "failed"]:
    return (false, "Invalid TraceFile.status '" & statusVal & "'; expected ok|error|completed|failed")
  if not doc.hasKey("finalState") or doc["finalState"].kind != JObject:
    return (false, "TraceFile missing object field 'finalState'")
  result = (true, "")

proc executeReplayCommand*(tracePath: string, layout: string, width: int,
                           noColor: bool, jsonOutput: bool = false,
                           noColorEnv: string = "",
                           extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `replay` sur un TraceFile JSON versionné (R28, R38).
  let secrets = mergeSecretLists(collectRedactionSecrets(getCurrentDir()), extraSecrets)
  let loadRes = loadAndParseJson(tracePath, "TraceFile")
  if not loadRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))

  let valRes = validateReplayTraceDoc(loadRes.doc)
  if not valRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(valRes.error, secrets))

  let decRes = decodeTraceInfoEvents(loadRes.doc)
  if not decRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(decRes.error, secrets))

  let displayEvents = filterDisplayAndTraceEvents(decRes.events, secrets)
  if jsonOutput:
    return CliExecResult(
      exitCode: 0,
      stdoutText: toCanonicalJsonString(redactJsonNode(loadRes.doc, secrets), prettyMode = true)
    )

  let rendered = redactSecrets(
    renderEvents(displayEvents, layout = layout, width = width,
                 noColor = noColor, noColorEnv = noColorEnv),
    secrets
  )
  result = CliExecResult(exitCode: 0, stdoutText: rendered)

proc executeRunCommand*(cmd: ParsedCommand, policy: ControlPolicy,
                        noColorEnv: string = "",
                        extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `run` sur un fichier GraphDef JSON.
  let wsRoot = if hasFlag(cmd, "--workspace"): getFlagStr(cmd, "--workspace") else: getCurrentDir()
  let keysPath = getFlagStr(cmd, "--keys")
  let secrets = mergeSecretLists(collectRedactionSecrets(wsRoot, keysPath), extraSecrets)
  let graphPath = cmd.positionals[0]
  let loadRes = loadAndParseJson(graphPath, "GraphDef")
  if not loadRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))

  let normRes = normalizeGraphJson(loadRes.doc)
  if not normRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(normRes.error, secrets))

  let hasRoles = hasFlag(cmd, "--roles")
  let rolesDir = getFlagStr(cmd, "--roles")
  let roleRes = resolveRoles(normRes.graph, rolesDir, hasRoles, getAppDir(), isDemo = false)
  if not roleRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(roleRes.error, secrets))

  let allowWrite = if policy.allowWrite: getFlagBool(cmd, "--allow-write", true) else: false
  let allowShell = if policy.allowShell: getFlagBool(cmd, "--allow-shell", true) else: false

  result = executeNormalizedGraph(
    g = normRes.graph,
    roles = roleRes.roles,
    mode = getFlagStr(cmd, "--mode", "mock"),
    layout = getFlagStr(cmd, "--layout", "juxtaposed"),
    width = getFlagInt(cmd, "--width", 100),
    noColor = getFlagBool(cmd, "--no-color", false),
    hasMaxBudget = hasFlag(cmd, "--max-budget-eur"),
    maxBudgetEur = getFlagFloat(cmd, "--max-budget-eur", DefaultMaxBudgetEur),
    concurrency = getFlagInt(cmd, "--concurrency", 2),
    prompt = getFlagStr(cmd, "--prompt", "Evaluate nimgraph workflow"),
    tracePath = getFlagStr(cmd, "--trace"),
    checkpointPath = getFlagStr(cmd, "--checkpoint"),
    workspaceRoot = wsRoot,
    allowWrite = allowWrite,
    allowShell = allowShell,
    allowLiveWeb = policy.allowLiveWeb,
    explicitKeysPath = keysPath,
    replayFilePath = getFlagStr(cmd, "--replay-file"),
    jsonOutput = getFlagBool(cmd, "--json", false),
    noColorEnv = noColorEnv,
    extraSecrets = secrets
  )

proc executeDemoCommand*(cmd: ParsedCommand, policy: ControlPolicy,
                         noColorEnv: string = "",
                         extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `demo` à partir des motifs composables (SPEC 10, P6).
  let wsRoot = if hasFlag(cmd, "--workspace"): getFlagStr(cmd, "--workspace") else: getCurrentDir()
  let keysPath = getFlagStr(cmd, "--keys")
  let secrets = mergeSecretLists(collectRedactionSecrets(wsRoot, keysPath), extraSecrets)
  let motifChoice = getFlagStr(cmd, "--motif", "panel")
  let prompt = getFlagStr(cmd, "--prompt", "Evaluate nimgraph workflow")
  let g = case motifChoice
    of "panel": buildConcurrentPanelMotif(prompt)
    of "debate": buildDebateMotif(prompt)
    of "devteam": buildSupervisorMotif(prompt)
    else:
      return CliExecResult(exitCode: 2, stderrText: redactSecrets("Invalid --motif '" & motifChoice & "'", secrets))

  let roleRes = resolveRoles(g, "", requireExplicit = false, getAppDir(), isDemo = true)
  if not roleRes.ok:
    return CliExecResult(exitCode: 1, stderrText: redactSecrets(roleRes.error, secrets))

  result = executeNormalizedGraph(
    g = g,
    roles = roleRes.roles,
    mode = getFlagStr(cmd, "--mode", "mock"),
    layout = getFlagStr(cmd, "--layout", "juxtaposed"),
    width = getFlagInt(cmd, "--width", 100),
    noColor = getFlagBool(cmd, "--no-color", false),
    hasMaxBudget = hasFlag(cmd, "--max-budget-eur"),
    maxBudgetEur = getFlagFloat(cmd, "--max-budget-eur", DefaultMaxBudgetEur),
    concurrency = getFlagInt(cmd, "--concurrency", 2),
    prompt = prompt,
    tracePath = getFlagStr(cmd, "--trace"),
    checkpointPath = getFlagStr(cmd, "--checkpoint"),
    workspaceRoot = wsRoot,
    allowWrite = policy.allowWrite,
    allowShell = policy.allowShell,
    allowLiveWeb = policy.allowLiveWeb,
    explicitKeysPath = keysPath,
    replayFilePath = "",
    jsonOutput = getFlagBool(cmd, "--json", false),
    noColorEnv = noColorEnv,
    extraSecrets = secrets
  )
