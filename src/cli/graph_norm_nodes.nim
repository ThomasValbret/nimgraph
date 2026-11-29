## Normalisation des nœuds, slots et garde SCC des boucles de graphe CLI (V1-V8, C8, C11.1).
import std/[json, options, strutils, tables]
import ../core/[ids, types]
import ../roles/factories
import ./[cli_types, payload_norm, subgraph_norm]

type
  SubgraphNormStrictProc* = proc(raw: JsonNode, isSubgraph: bool, strictSub: bool): tuple[ok: bool, graph: GraphDef, error: string]

proc defaultFactoryForCategory*(cat: NodeCategory): string =
  ## Retourne l'identifiant de fabrique par défaut pour une catégorie de nœud (I4).
  case cat
  of ncStart: result = FactoryStart
  of ncEnd: result = FactoryEnd
  of ncLlm: result = FactoryLlm
  of ncTool: result = FactoryTool
  of ncRouter: result = FactoryRouter
  of ncMerge: result = FactoryMerge
  of ncSubgraph: result = FactorySubgraph
  of ncHuman: result = ""

proc ensureSlot*(slotMap: var OrderedTable[string, SlotDecl], name: string,
                 slotType: SlotType = stAny, defaultVal: JsonNode = nil) =
  ## Déclare un slot dans slotMap s'il est absent et non vide.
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

proc hasLoopGuard*(g: GraphDef): bool =
  ## Vérifie via Tarjan SCC que tout cycle du graphe est borné par maxIterations > 0 (V4).
  let nCount = g.nodes.len
  if nCount == 0:
    result = true
    return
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

proc normalizeNodesList*(rawNodes: JsonNode, rawVer: string,
                         isSubgraph, strictSubgraph, skipAutoSlot: bool,
                         slotMap: var OrderedTable[string, SlotDecl],
                         normSubFn: SubgraphNormStrictProc):
    tuple[ok: bool, nodes: seq[NodeDef], error: string] =
  ## Normalise le tableau nodes d'un GraphDef JSON en résolvant fabriques, slots et sous-graphes (C1, C8, I6).
  var nodes: seq[NodeDef] = @[]
  var seenNodeIds: seq[string] = @[]
  for item in rawNodes.items:
    if item.kind != JObject:
      result = (false, @[], "Each node must be a JSON object")
      return
    if not item.hasKey("id") or item["id"].kind != JString or item["id"].getStr().strip().len == 0:
      result = (false, @[], "Node missing non-empty string 'id'")
      return
    let nidStr = item["id"].getStr()
    if nidStr in seenNodeIds:
      result = (false, @[], "Duplicate NodeId '" & nidStr & "'")
      return
    seenNodeIds.add(nidStr)

    if not item.hasKey("category") or item["category"].kind != JString:
      result = (false, @[], "Node '" & nidStr & "' missing string 'category'")
      return
    let catOpt = parseNodeCategoryFlex(item["category"].getStr())
    if catOpt.isNone:
      result = (false, @[], "Unknown NodeCategory '" & item["category"].getStr() & "' on node '" & nidStr & "'")
      return
    let cat = catOpt.get()

    var factoryId = ""
    if item.hasKey("factoryId") and item["factoryId"].kind != JNull:
      if item["factoryId"].kind != JString:
        result = (false, @[], "Node.factoryId must be a string")
        return
      factoryId = item["factoryId"].getStr()
    if factoryId.len == 0:
      factoryId = defaultFactoryForCategory(cat)

    var roleId = ""
    if item.hasKey("roleId") and item["roleId"].kind != JNull:
      if item["roleId"].kind != JString:
        result = (false, @[], "Node.roleId must be a string")
        return
      roleId = item["roleId"].getStr()

    var toolName = ""
    if item.hasKey("toolName") and item["toolName"].kind != JNull:
      if item["toolName"].kind != JString:
        result = (false, @[], "Node.toolName must be a string")
        return
      toolName = item["toolName"].getStr()

    var iid = InterlocutorId("")
    if item.hasKey("interlocutorId") and item["interlocutorId"].kind != JNull:
      if item["interlocutorId"].kind != JString:
        result = (false, @[], "Node.interlocutorId must be a string")
        return
      iid = InterlocutorId(item["interlocutorId"].getStr())

    var reads: seq[SlotId] = @[]
    if item.hasKey("reads") and item["reads"].kind != JNull:
      if item["reads"].kind != JArray:
        result = (false, @[], "Node.reads must be an array")
        return
      for r in item["reads"].items:
        if r.kind != JString:
          result = (false, @[], "Node.reads items must be strings")
          return
        reads.add(SlotId(r.getStr()))
        if not skipAutoSlot and not isSubgraph:
          ensureSlot(slotMap, r.getStr())

    var writes: seq[SlotId] = @[]
    if item.hasKey("writes") and item["writes"].kind != JNull:
      if item["writes"].kind != JArray:
        result = (false, @[], "Node.writes must be an array")
        return
      for w in item["writes"].items:
        if w.kind != JString:
          result = (false, @[], "Node.writes items must be strings")
          return
        writes.add(SlotId(w.getStr()))
        if not skipAutoSlot and not isSubgraph:
          ensureSlot(slotMap, w.getStr())

    let hasExplicitConfig = item.hasKey("config") and item["config"].kind != JNull
    var cfg = newJObject()
    if hasExplicitConfig:
      if item["config"].kind != JObject:
        result = (false, @[], "Node.config must be a JSON object")
        return
      cfg = canonicalJson(item["config"])

    const promotedKeys = [
      "promptTemplate", "model", "systemPrompt", "timeoutMs",
      "toolName", "toolArgs", "routes", "defaultTarget",
      "maxIterations", "approveOnIteration", "iterationSlot",
      "approvedSlot", "outputSlot", "captureToolError",
      "mergeMode", "sourceSlots", "asJsonString",
      "subgraphId", "subgraph", "graph", "inputMap", "outputMap",
      "allowBudgetOverrun", "maxBudgetEur", "joinPolicy", "quorum", "prompt"
    ]
    for pk in promotedKeys:
      if item.hasKey(pk) and item[pk].kind != JNull and not cfg.hasKey(pk):
        if pk == "toolName" and item[pk].kind == JString and item[pk].getStr().len == 0:
          continue
        cfg[pk] = canonicalJson(item[pk])

    if not hasExplicitConfig and item.hasKey("maxIterations") and item["maxIterations"].kind == JInt:
      let mi = item["maxIterations"].getInt()
      if mi > 0:
        let hasApp = cfg.hasKey("approveOnIteration") and cfg["approveOnIteration"].kind == JInt
        if not hasApp or cfg["approveOnIteration"].getInt() < mi:
          cfg["approveOnIteration"] = %mi

    let isStrictSub = strictSubgraph or (rawVer == "1.1") or cfg.hasKey("graph") or cfg.hasKey("subgraphId") or
      (item.hasKey("meta") and item["meta"].kind == JObject and
       (item["meta"].hasKey("graph") or item["meta"].hasKey("subgraphId")))
    let normSubCb = proc(subRaw: JsonNode, isSub: bool): tuple[ok: bool, graph: GraphDef, error: string] =
      result = normSubFn(subRaw, isSub, isStrictSub)

    let cfgSubErr = normalizeInlineSubgraphsOnContainer(cfg, nidStr, normSubCb)
    if cfgSubErr.len > 0:
      result = (false, @[], cfgSubErr)
      return

    if toolName.len == 0 and cfg.hasKey("toolName") and cfg["toolName"].kind == JString:
      toolName = cfg["toolName"].getStr()

    if cat == ncTool:
      if not (toolName in CanonicalTools):
        result = (false, @[], "Node '" & nidStr & "' references unknown toolName '" & toolName & "'")
        return

    if not skipAutoSlot:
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
        result = (false, @[], "Node.meta must be a JSON object")
        return
      nodeMeta = canonicalJson(item["meta"])
      let metaSubErr = normalizeInlineSubgraphsOnContainer(nodeMeta, nidStr, normSubCb)
      if metaSubErr.len > 0:
        result = (false, @[], metaSubErr)
        return

    let nodePcRes = parseOptionalPayloadContract(item, "Node '" & nidStr & "'")
    if not nodePcRes.ok:
      result = (false, @[], nodePcRes.error)
      return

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
      payloadContract: nodePcRes.contract,
      meta: canonicalJson(nodeMeta)
    ))
  result = (true, nodes, "")
