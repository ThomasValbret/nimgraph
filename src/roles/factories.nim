## Fabriques sans état de nœuds (ncStart, ncEnd, ncLlm, ncTool, ncRouter, ncMerge, ncSubgraph) (D1, D6, D7, I1, I4, I7, R2, R21, R29, R31, SPEC 5.4, SPEC 9).
import std/[json, options, algorithm, strutils, tables, math, locks]
import ../core/[ids, types, state, graph, validate, runtime]
import ../llm/types as llmTypes
import ../tools/types as toolTypes

const
  FactoryStart* = "start"
  FactoryEnd* = "end"
  FactoryLlm* = "llm"
  FactoryTool* = "tool"
  FactoryRouter* = "router"
  FactoryMerge* = "merge"
  FactorySubgraph* = "subgraph"
  DefaultMaxSubgraphDepth* = 4

type
  RoleRuntimeDeps* = object
    llmClient*: LlmClient
    toolProvider*: ToolProvider
    roles*: seq[RoleSpec]
    executor*: Executor
    channelRouterFactory*: proc(): ChannelRouter {.gcsafe.}
    subgraphs*: seq[tuple[id: string, graph: GraphDef]]
    maxSubgraphDepth*: int
    subgraphDepth*: int
    strictErrorPaths*: bool

  SerializedEdge = object
    id: EdgeId
    fromNode: NodeId
    toNode: NodeId
    kind: MessageKind
    channelId: ChannelId
    condition: string
    slotId: Option[SlotId]
    isErrorEdge: bool
    metaJson: string

  SerializedRole = object
    schemaVersion: string
    id: string
    name: string
    interlocutorId: InterlocutorId
    color: string
    systemPrompt: string
    model: string
    allowedTools: seq[string]
    temperature: float
    maxTokens: int
    metaJson: string

  IsolatedSlotDecl = object
    id: SlotId
    slotType: SlotType
    required: bool
    defaultValueJson: string
    conflictPolicy: Option[ConflictPolicy]

  IsolatedChannelDef = object
    id: ChannelId
    semantics: ChannelSemantics
    capacity: int
    allowedKinds: seq[MessageKind]
    metaJson: string

  IsolatedNodeDef = object
    id: NodeId
    category: NodeCategory
    factoryId: string
    roleId: string
    toolName: string
    interlocutorId: InterlocutorId
    reads: seq[SlotId]
    writes: seq[SlotId]
    configJson: string
    metaJson: string

  IsolatedGraph = object
    schemaVersion: string
    id: string
    name: string
    entryNode: NodeId
    maxSteps: int
    conflictPolicy: ConflictPolicy
    slots: seq[IsolatedSlotDecl]
    channels: seq[IsolatedChannelDef]
    nodes: seq[IsolatedNodeDef]
    edges: seq[SerializedEdge]
    metaJson: string

  SerializedSubgraph = object
    id: string
    graph: IsolatedGraph

  RoleLockObj = object
    lock: Lock
    initialized: bool

  RoleDepsBoxObj = object
    llmLock: RoleLockObj
    toolLock: RoleLockObj
    routerLock: RoleLockObj
    llmClient: LlmClient
    toolProvider: ToolProvider
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.}
    roles: seq[SerializedRole]
    subgraphs: seq[SerializedSubgraph]
    maxSubgraphDepth: int
    subgraphDepth: int
    strictErrorPaths: bool

  EdgeLookup = OrderedTable[string, seq[SerializedEdge]]
  RoleDepsBox = ref RoleDepsBoxObj
  EdgeLookupBox = ref EdgeLookup
  FixedEdgesBox = ref seq[SerializedEdge]

proc `=destroy`(l: RoleLockObj) =
  if l.initialized:
    deinitLock(l.lock)

proc initRoleLock(l: var RoleLockObj) =
  initLock(l.lock)
  l.initialized = true

proc getConfigNode(n: NodeDef, key: string): JsonNode =
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey(key) and n.config[key].kind != JNull:
    result = n.config[key]
  elif not n.meta.isNil and n.meta.kind == JObject and n.meta.hasKey(key) and n.meta[key].kind != JNull:
    result = n.meta[key]
  else:
    result = nil

proc getConfigStr(n: NodeDef, key: string, defaultVal: string = ""): string =
  let node = getConfigNode(n, key)
  if not node.isNil and node.kind == JString:
    result = node.getStr()
  else:
    result = defaultVal

proc getConfigInt(n: NodeDef, key: string, defaultVal: int = 0): int =
  let node = getConfigNode(n, key)
  if not node.isNil and node.kind == JInt:
    result = node.getInt()
  else:
    result = defaultVal

proc getConfigBool(n: NodeDef, key: string, defaultVal: bool = false): bool =
  let node = getConfigNode(n, key)
  if not node.isNil and node.kind == JBool:
    result = node.getBool()
  else:
    result = defaultVal

proc resolveOutputSlot(n: NodeDef): string =
  let cfgOut = getConfigStr(n, "outputSlot").strip()
  if cfgOut.len > 0:
    result = cfgOut
  elif n.writes.len > 0:
    result = $n.writes[0]
  else:
    result = ""

proc hasDeclaredSlot(s: State, slotId: SlotId): bool =
  for d in s.declaredSlots():
    if d.id == slotId:
      result = true
      return
  result = false

proc getDeclaredSlotType(s: State, slotId: SlotId): Option[SlotType] =
  for d in s.declaredSlots():
    if d.id == slotId:
      result = some(d.slotType)
      return
  result = none(SlotType)

proc jsonValueToText(v: JsonNode): string =
  if v.isNil or v.kind == JNull:
    result = ""
  elif v.kind == JString:
    result = v.getStr()
  elif v.kind == JInt:
    result = $v.getBiggestInt()
  elif v.kind == JFloat:
    result = $v.getFloat()
  elif v.kind == JBool:
    result = $v.getBool()
  else:
    result = toCanonicalJsonString(v)

proc sortedInbox(inbox: seq[Envelope]): seq[Envelope] =
  var res = inbox
  sort(res, proc(a, b: Envelope): int =
    result = cmp(a.fromNode, b.fromNode)
    if result == 0:
      result = cmp(a.id, b.id)
  )
  result = res

proc inboxToText(inbox: seq[Envelope]): string =
  let sorted = sortedInbox(inbox)
  if sorted.len == 0:
    result = ""
    return
  var arr = newJArray()
  for env in sorted:
    arr.add(canonicalJson(env.payload))
  result = toCanonicalJsonString(arr)

proc substituteTemplatePlaceholders*(tmpl: string, ctx: NodeContext): string =
  ## Substitue {{prompt}}, {{inbox}} et {{slot:<nom>}} avec sérialisation JSON triée (R12).
  let promptOpt = ctx.stateSnapshot.getSlot(SlotId("prompt"))
  let promptVal = if promptOpt.isSome: jsonValueToText(promptOpt.get()) else: ""
  var outStr = newStringOfCap(tmpl.len)
  var i = 0
  while i < tmpl.len:
    if i + 10 <= tmpl.len and tmpl[i ..< i + 10] == "{{prompt}}":
      outStr.add(promptVal)
      i = i + 10
    elif i + 9 <= tmpl.len and tmpl[i ..< i + 9] == "{{inbox}}":
      outStr.add(inboxToText(ctx.inbox))
      i = i + 9
    elif i + 7 <= tmpl.len and tmpl[i ..< i + 7] == "{{slot:":
      let closeIdx = tmpl.find("}}", i + 7)
      if closeIdx >= 0:
        let slotName = tmpl[i + 7 ..< closeIdx].strip()
        if slotName.len > 0:
          let vOpt = ctx.stateSnapshot.getSlot(SlotId(slotName))
          if vOpt.isSome:
            outStr.add(jsonValueToText(vOpt.get()))
        i = closeIdx + 2
      else:
        outStr.add(tmpl[i])
        i = i + 1
    else:
      outStr.add(tmpl[i])
      i = i + 1
  result = outStr

proc renderPromptTemplate*(tmpl: string, ctx: NodeContext): string =
  ## Rend un gabarit de prompt avec repli sur le slot prompt ou l'inbox si le gabarit est vide.
  if tmpl.len > 0:
    result = substituteTemplatePlaceholders(tmpl, ctx)
    return
  let promptOpt = ctx.stateSnapshot.getSlot(SlotId("prompt"))
  if promptOpt.isSome:
    let pText = jsonValueToText(promptOpt.get())
    if pText.len > 0:
      result = pText
      return
  result = inboxToText(ctx.inbox)

proc renderJsonTemplates*(node: JsonNode, ctx: NodeContext): JsonNode =
  ## Applique récursivement la substitution de gabarits sur un JsonNode en triant les clés (R12).
  if node.isNil:
    result = newJNull()
  else:
    case node.kind
    of JString:
      result = newJString(substituteTemplatePlaceholders(node.getStr(), ctx))
    of JArray:
      var arr = newJArray()
      for item in node.items:
        arr.add(renderJsonTemplates(item, ctx))
      result = arr
    of JObject:
      var keys: seq[string] = @[]
      for k in node.keys:
        keys.add(k)
      sort(keys)
      var obj = newJObject()
      for k in keys:
        obj[k] = renderJsonTemplates(node[k], ctx)
      result = obj
    else:
      result = cloneJson(node)

proc freezeJsonStr(n: JsonNode): string =
  if n.isNil:
    result = ""
  else:
    result = toCanonicalJsonString(n)

proc thawJsonStr(s: string): JsonNode =
  if s.len == 0:
    result = nil
  else:
    try:
      result = parseJson(s)
    except CatchableError:
      result = newJNull()

proc freezeEdge(e: EdgeDef): SerializedEdge =
  result = SerializedEdge(
    id: e.id,
    fromNode: e.fromNode,
    toNode: e.toNode,
    kind: e.kind,
    channelId: e.channelId,
    condition: e.condition,
    slotId: e.slotId,
    isErrorEdge: e.isErrorEdge,
    metaJson: freezeJsonStr(e.meta)
  )

proc thawEdge(se: SerializedEdge): EdgeDef =
  result = EdgeDef(
    id: se.id,
    fromNode: se.fromNode,
    toNode: se.toNode,
    kind: se.kind,
    channelId: se.channelId,
    condition: se.condition,
    slotId: se.slotId,
    isErrorEdge: se.isErrorEdge,
    meta: thawJsonStr(se.metaJson)
  )

proc freezeSlotDecl(s: SlotDecl): IsolatedSlotDecl =
  result = IsolatedSlotDecl(
    id: s.id,
    slotType: s.slotType,
    required: s.required,
    defaultValueJson: freezeJsonStr(s.defaultValue),
    conflictPolicy: s.conflictPolicy
  )

proc thawSlotDecl(s: IsolatedSlotDecl): SlotDecl =
  result = SlotDecl(
    id: s.id,
    slotType: s.slotType,
    required: s.required,
    defaultValue: thawJsonStr(s.defaultValueJson),
    conflictPolicy: s.conflictPolicy
  )

proc freezeChannelDef(c: ChannelDef): IsolatedChannelDef =
  result = IsolatedChannelDef(
    id: c.id,
    semantics: c.semantics,
    capacity: c.capacity,
    allowedKinds: c.allowedKinds,
    metaJson: freezeJsonStr(c.meta)
  )

proc thawChannelDef(c: IsolatedChannelDef): ChannelDef =
  result = ChannelDef(
    id: c.id,
    semantics: c.semantics,
    capacity: c.capacity,
    allowedKinds: c.allowedKinds,
    meta: thawJsonStr(c.metaJson)
  )

proc freezeNodeDef(n: NodeDef): IsolatedNodeDef =
  result = IsolatedNodeDef(
    id: n.id,
    category: n.category,
    factoryId: n.factoryId,
    roleId: n.roleId,
    toolName: n.toolName,
    interlocutorId: n.interlocutorId,
    reads: n.reads,
    writes: n.writes,
    configJson: freezeJsonStr(n.config),
    metaJson: freezeJsonStr(n.meta)
  )

proc thawNodeDef(n: IsolatedNodeDef): NodeDef =
  result = NodeDef(
    id: n.id,
    category: n.category,
    factoryId: n.factoryId,
    roleId: n.roleId,
    toolName: n.toolName,
    interlocutorId: n.interlocutorId,
    reads: n.reads,
    writes: n.writes,
    config: thawJsonStr(n.configJson),
    meta: thawJsonStr(n.metaJson)
  )

proc freezeGraph(g: GraphDef): IsolatedGraph =
  var slots = newSeq[IsolatedSlotDecl](g.slots.len)
  for i in 0 ..< g.slots.len:
    slots[i] = freezeSlotDecl(g.slots[i])
  var channels = newSeq[IsolatedChannelDef](g.channels.len)
  for i in 0 ..< g.channels.len:
    channels[i] = freezeChannelDef(g.channels[i])
  var nodes = newSeq[IsolatedNodeDef](g.nodes.len)
  for i in 0 ..< g.nodes.len:
    nodes[i] = freezeNodeDef(g.nodes[i])
  var edges = newSeq[SerializedEdge](g.edges.len)
  for i in 0 ..< g.edges.len:
    edges[i] = freezeEdge(g.edges[i])
  result = IsolatedGraph(
    schemaVersion: g.schemaVersion,
    id: g.id,
    name: g.name,
    entryNode: g.entryNode,
    maxSteps: g.maxSteps,
    conflictPolicy: g.conflictPolicy,
    slots: slots,
    channels: channels,
    nodes: nodes,
    edges: edges,
    metaJson: freezeJsonStr(g.meta)
  )

proc thawGraph(ig: IsolatedGraph): GraphDef =
  var slots = newSeq[SlotDecl](ig.slots.len)
  for i in 0 ..< ig.slots.len:
    slots[i] = thawSlotDecl(ig.slots[i])
  var channels = newSeq[ChannelDef](ig.channels.len)
  for i in 0 ..< ig.channels.len:
    channels[i] = thawChannelDef(ig.channels[i])
  var nodes = newSeq[NodeDef](ig.nodes.len)
  for i in 0 ..< ig.nodes.len:
    nodes[i] = thawNodeDef(ig.nodes[i])
  var edges = newSeq[EdgeDef](ig.edges.len)
  for i in 0 ..< ig.edges.len:
    edges[i] = thawEdge(ig.edges[i])
  result = GraphDef(
    schemaVersion: ig.schemaVersion,
    id: ig.id,
    name: ig.name,
    entryNode: ig.entryNode,
    maxSteps: ig.maxSteps,
    conflictPolicy: ig.conflictPolicy,
    slots: slots,
    channels: channels,
    nodes: nodes,
    edges: edges,
    meta: thawJsonStr(ig.metaJson)
  )

proc cloneGraphDef*(g: GraphDef): GraphDef =
  ## Clone profondément un GraphDef et tous ses JsonNode pour isoler les threads sous ORC (R11).
  result = thawGraph(freezeGraph(g))

proc freezeRole(r: RoleSpec): SerializedRole =
  result = SerializedRole(
    schemaVersion: r.schemaVersion,
    id: r.id,
    name: r.name,
    interlocutorId: r.interlocutorId,
    color: r.color,
    systemPrompt: r.systemPrompt,
    model: r.model,
    allowedTools: r.allowedTools,
    temperature: r.temperature,
    maxTokens: r.maxTokens,
    metaJson: freezeJsonStr(r.meta)
  )

proc newDepsBox(deps: RoleRuntimeDeps): RoleDepsBox =
  var res: RoleDepsBox
  new(res)
  initRoleLock(res.llmLock)
  initRoleLock(res.toolLock)
  initRoleLock(res.routerLock)
  res.llmClient = deps.llmClient
  res.toolProvider = deps.toolProvider
  res.channelRouterFactory = deps.channelRouterFactory
  res.roles = newSeq[SerializedRole](deps.roles.len)
  for i in 0 ..< deps.roles.len:
    res.roles[i] = freezeRole(deps.roles[i])
  res.subgraphs = newSeq[SerializedSubgraph](deps.subgraphs.len)
  for i in 0 ..< deps.subgraphs.len:
    res.subgraphs[i] = SerializedSubgraph(
      id: deps.subgraphs[i].id,
      graph: freezeGraph(deps.subgraphs[i].graph)
    )
  res.maxSubgraphDepth = deps.maxSubgraphDepth
  res.subgraphDepth = deps.subgraphDepth
  res.strictErrorPaths = deps.strictErrorPaths
  result = res

proc newEdgeLookupBox(edgeMap: EdgeLookup): EdgeLookupBox =
  var res: EdgeLookupBox
  new(res)
  res[] = edgeMap
  result = res

proc newFixedEdgesBox(edges: seq[EdgeDef]): FixedEdgesBox =
  var res: FixedEdgesBox
  new(res)
  var serialized = newSeq[SerializedEdge](edges.len)
  for i in 0 ..< edges.len:
    serialized[i] = freezeEdge(edges[i])
  res[] = serialized
  result = res

proc findRoleIdx(roles: seq[SerializedRole], id: string): int =
  for i in 0 ..< roles.len:
    if roles[i].id == id:
      result = i
      return
  result = -1

proc buildEdgeLookup(g: GraphDef): EdgeLookup =
  var lookup = initOrderedTable[string, seq[SerializedEdge]]()
  var sortedNodes = g.nodes
  sort(sortedNodes, proc(a, b: NodeDef): int = cmp(a.id, b.id))
  for n in sortedNodes:
    let rawEdges = g.outgoingEdges(n.id)
    var serialized = newSeq[SerializedEdge](rawEdges.len)
    for i in 0 ..< rawEdges.len:
      serialized[i] = freezeEdge(rawEdges[i])
    lookup[$n.id] = serialized
  result = lookup

proc nonErrorEdgesFor(edges: seq[EdgeDef]): seq[EdgeDef] =
  var res: seq[EdgeDef] = @[]
  for e in edges:
    if e.kind != mkError and not e.isErrorEdge:
      res.add(e)
  result = res

proc buildNonErrorOutbound*(fromNode: NodeId, step: int, interlocutor: InterlocutorId,
                            edges: seq[EdgeDef], payload: JsonNode,
                            targetFilter: Option[NodeId] = none(NodeId)): seq[Envelope] =
  ## Construit les enveloppes sortantes clonées sur les arêtes non-erreur (D1, R7-R9).
  let safePayload = if payload.isNil: newJObject() else: canonicalJson(payload)
  var outEnvs: seq[Envelope] = @[]
  var idx = 0
  for edge in edges:
    if edge.kind == mkError or edge.isErrorEdge:
      continue
    if targetFilter.isSome and edge.toNode != targetFilter.get():
      continue
    outEnvs.add(Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: $fromNode & "-" & $step & "-" & $edge.id & "-" & $idx,
      kind: edge.kind,
      channelId: edge.channelId,
      fromNode: fromNode,
      toNode: some(edge.toNode),
      step: step,
      payload: cloneJson(safePayload),
      interlocutorId: interlocutor,
      meta: newJNull()
    ))
    idx = idx + 1
  result = outEnvs

proc resolveInterlocutor(n: NodeDef, roles: seq[SerializedRole], roleIdx: int): InterlocutorId =
  if not n.interlocutorId.isEmpty():
    result = n.interlocutorId
  elif roleIdx >= 0 and not roles[roleIdx].interlocutorId.isEmpty():
    result = roles[roleIdx].interlocutorId
  elif n.roleId.strip().len > 0:
    result = InterlocutorId(n.roleId.strip())
  else:
    result = InterlocutorId($n.id)

proc mapLlmErrorKind(k: LlmErrorKind): ErrorKind =
  case k
  of lekBudget: result = ekBudget
  of lekTimeout: result = ekTimeout
  of lekVersion: result = ekVersion
  else: result = ekNode

proc lookupEdgesFor(edgeMap: ptr EdgeLookup, fixedEdges: ptr seq[SerializedEdge], nid: NodeId): seq[EdgeDef] =
  let key = $nid
  if not edgeMap.isNil and edgeMap[].hasKey(key):
    let src = addr edgeMap[][key]
    var thawed = newSeq[EdgeDef](src[].len)
    for i in 0 ..< src[].len:
      thawed[i] = thawEdge(src[][i])
    result = thawed
  elif not fixedEdges.isNil:
    var thawed = newSeq[EdgeDef](fixedEdges[].len)
    for i in 0 ..< fixedEdges[].len:
      thawed[i] = thawEdge(fixedEdges[][i])
    result = thawed
  else:
    result = @[]

proc makeStartRunner*(edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncStart émettant sur les arêtes sortantes.
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      let outEnvs = buildNonErrorOutbound(
        ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, newJObject()
      )
      result = NodeOutcome(outbound: outEnvs)
  )

proc makeStartRunnerWithMap(mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      let outEnvs = buildNonErrorOutbound(
        ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, newJObject()
      )
      result = NodeOutcome(outbound: outEnvs)
  )

proc makeEndRunner*(): NodeRunner =
  ## Construit un NodeRunner sans état pour ncEnd.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      discard ctx
      result = NodeOutcome()
  )

proc executeLlmNode(depsPtr: ptr RoleDepsBoxObj, nodeEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  let roleId = ctx.node.roleId.strip()
  var roleIdx = -1
  if roleId.len > 0:
    roleIdx = findRoleIdx(depsPtr[].roles, roleId)
    if roleIdx < 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errUnknownRole",
          "Unknown roleId '" & roleId & "' on node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
      )
      return

  if depsPtr[].llmClient.generate.isNil:
    result = NodeOutcome(
      err: some(makeError(ekContract, "errMissingLlmClient",
        "LlmClient.generate is nil for node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
    )
    return

  let iid = resolveInterlocutor(ctx.node, depsPtr[].roles, roleIdx)
  let rawRoleModel = if roleIdx >= 0 and depsPtr[].roles[roleIdx].model.len > 0: depsPtr[].roles[roleIdx].model
                     else: getConfigStr(ctx.node, "model", depsPtr[].llmClient.model)
  # Évite d'envoyer le modèle fictif "mock-model" vers un fournisseur LLM live (Gemini, OpenAI-compat, etc.)
  let roleModel = if depsPtr[].llmClient.kind notin {lpMock, lpReplay} and
                     rawRoleModel == "mock-model" and depsPtr[].llmClient.model.len > 0:
                    depsPtr[].llmClient.model
                  else:
                    rawRoleModel
  let sysPrompt = if roleIdx >= 0: depsPtr[].roles[roleIdx].systemPrompt
                  else: getConfigStr(ctx.node, "systemPrompt")
  let tempOpt = if roleIdx >= 0 and depsPtr[].roles[roleIdx].temperature >= 0.0: some(depsPtr[].roles[roleIdx].temperature)
                else: none(float)
  let maxTokOpt = if roleIdx >= 0 and depsPtr[].roles[roleIdx].maxTokens > 0: some(depsPtr[].roles[roleIdx].maxTokens)
                  else: none(int)

  var toolSpecsSer: seq[tuple[name, description, schemaJson: string]] = @[]
  if roleIdx >= 0 and depsPtr[].roles[roleIdx].allowedTools.len > 0:
    acquire(depsPtr[].toolLock.lock)
    try:
      if not depsPtr[].toolProvider.listTools.isNil:
        var available = depsPtr[].toolProvider.listTools()
        try:
          for spec in available:
            if spec.name in depsPtr[].roles[roleIdx].allowedTools:
              let sJson = if spec.inputSchema.isNil: "{}" else: toCanonicalJsonString(spec.inputSchema)
              toolSpecsSer.add((name: spec.name, description: spec.description, schemaJson: sJson))
        finally:
          available = @[]
    finally:
      release(depsPtr[].toolLock.lock)

  var reqTools: seq[LlmToolSpec] = @[]
  for ts in toolSpecsSer:
    var schemaNode: JsonNode
    try:
      schemaNode = parseJson(ts.schemaJson)
    except CatchableError:
      schemaNode = newJObject()
    reqTools.add(LlmToolSpec(
      name: ts.name,
      description: ts.description,
      parameters: canonicalJson(schemaNode)
    ))
  sort(reqTools, proc(a, b: LlmToolSpec): int = cmp(a.name, b.name))

  let tmpl = getConfigStr(ctx.node, "promptTemplate")
  let promptText = renderPromptTemplate(tmpl, ctx)
  let timeoutMs = getConfigInt(ctx.node, "timeoutMs", 60000)

  let req = LlmRequest(
    model: roleModel,
    systemPrompt: sysPrompt,
    messages: @[LlmMessage(role: lrUser, content: promptText)],
    tools: reqTools,
    temperature: tempOpt,
    maxTokens: maxTokOpt,
    timeoutMs: timeoutMs,
    responseSchema: newJNull(),
    meta: canonicalJson(%*{"nodeId": $ctx.node.id, "roleId": roleId})
  )

  var llmCallRaised = false
  var llmCallErrMsg = ""
  var llmOkFlag = false
  var errKind = lekProvider
  var errCode = "errLlmFailed"
  var errMsg = "LLM call failed without error details"
  var errHttpStatus = 0
  var respContent = ""
  var respModel = ""
  var respFinishReason = ""
  var respUsage = LlmUsage()
  var respToolCalls: seq[tuple[id, name, argsJson: string]] = @[]

  acquire(depsPtr[].llmLock.lock)
  try:
    var llmRes: LlmResult
    try:
      try:
        llmRes = depsPtr[].llmClient.generate(req)
        llmOkFlag = llmRes.ok
        if not llmRes.ok:
          if llmRes.error.isSome:
            let lErr = llmRes.error.get()
            errKind = lErr.kind
            errCode = lErr.code
            errMsg = lErr.message
            errHttpStatus = lErr.httpStatus
        else:
          respContent = llmRes.response.content
          respModel = llmRes.response.model
          respFinishReason = llmRes.response.finishReason
          respUsage = llmRes.response.usage
          for tc in llmRes.response.toolCalls:
            let aJson = if tc.arguments.isNil: "{}" else: toCanonicalJsonString(tc.arguments)
            respToolCalls.add((id: tc.id, name: tc.name, argsJson: aJson))
      except CatchableError as e:
        llmCallRaised = true
        llmCallErrMsg = e.msg
    finally:
      llmRes = LlmResult()
  finally:
    release(depsPtr[].llmLock.lock)

  if llmCallRaised:
    result = NodeOutcome(
      err: some(makeError(ekNode, "errLlmCallException", llmCallErrMsg, ctx.node.id, ctx.step))
    )
    return

  if not llmOkFlag:
    result = NodeOutcome(
      err: some(makeError(
        mapLlmErrorKind(errKind),
        errCode,
        errMsg,
        ctx.node.id,
        ctx.step,
        meta = canonicalJson(%*{
          "httpStatus": errHttpStatus,
          "llmErrorKind": $errKind
        })
      ))
    )
    return

  let roleName = if roleIdx >= 0 and depsPtr[].roles[roleIdx].name.len > 0: depsPtr[].roles[roleIdx].name
                 elif roleId.len > 0: roleId
                 else: $iid
  let color = if roleIdx >= 0: depsPtr[].roles[roleIdx].color else: ""

  var effectiveContent = respContent
  if effectiveContent.strip().len == 0 and respToolCalls.len > 0:
    var tcSummaries: seq[string] = @[]
    for tc in respToolCalls:
      tcSummaries.add(tc.name & "(" & tc.argsJson & ")")
    effectiveContent = "[tool_call] " & tcSummaries.join(", ")

  let utteranceEv = InfoEvent(
    nodeId: ctx.node.id,
    interlocutorId: iid,
    kind: "utterance",
    text: effectiveContent,
    meta: canonicalJson(%*{
      "color": color,
      "estimatedCostEur": respUsage.estimatedCostEur,
      "finishReason": respFinishReason,
      "inputTokens": respUsage.inputTokens,
      "model": respModel,
      "outputTokens": respUsage.outputTokens,
      "roleId": roleId,
      "roleName": roleName,
      "totalTokens": respUsage.totalTokens
    })
  )
  let usageEv = InfoEvent(
    nodeId: ctx.node.id,
    interlocutorId: iid,
    kind: "usage",
    text: "tokens=" & $respUsage.totalTokens,
    meta: canonicalJson(%*{
      "estimatedCostEur": respUsage.estimatedCostEur,
      "inputTokens": respUsage.inputTokens,
      "model": respModel,
      "outputTokens": respUsage.outputTokens,
      "roleId": roleId,
      "totalTokens": respUsage.totalTokens
    })
  )

  var deltas: seq[Delta] = @[]
  var deltaSeq = 0
  let outSlot = resolveOutputSlot(ctx.node)
  if outSlot.len > 0:
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: deltaSeq,
      slotId: SlotId(outSlot),
      op: doSet,
      value: %effectiveContent,
      step: ctx.step,
      reason: "llm_output"
    ))
    deltaSeq = deltaSeq + 1

  var iterSlot = getConfigStr(ctx.node, "iterationSlot").strip()
  var approvedSlot = getConfigStr(ctx.node, "approvedSlot").strip()
  let maxIter = getConfigInt(ctx.node, "maxIterations", 0)
  let approveOn = getConfigInt(ctx.node, "approveOnIteration", maxIter)

  if maxIter > 0:
    if iterSlot.len == 0 and hasDeclaredSlot(ctx.stateSnapshot, SlotId("iteration")):
      iterSlot = "iteration"
    if approvedSlot.len == 0 and hasDeclaredSlot(ctx.stateSnapshot, SlotId("approved")):
      approvedSlot = "approved"

  var isApproved = true
  if iterSlot.len > 0:
    if approvedSlot.len > 0 and approveOn <= 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidLoopConfig",
          "Loop node '" & $ctx.node.id & "' with iterationSlot/approvedSlot requires maxIterations > 0 or approveOnIteration > 0",
          ctx.node.id, ctx.step))
      )
      return
    var curIter = 0
    let iterOpt = ctx.stateSnapshot.getSlot(SlotId(iterSlot))
    if iterOpt.isSome and iterOpt.get().kind == JInt:
      curIter = iterOpt.get().getInt()
    let nextIter = curIter + 1
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: deltaSeq,
      slotId: SlotId(iterSlot),
      op: doSet,
      value: %nextIter,
      step: ctx.step,
      reason: "loop_iteration"
    ))
    deltaSeq = deltaSeq + 1
    isApproved = (approveOn > 0 and nextIter >= approveOn)
    if approvedSlot.len > 0:
      deltas.add(Delta(
        sourceNode: ctx.node.id,
        seqInNode: deltaSeq,
        slotId: SlotId(approvedSlot),
        op: doSet,
        value: %isApproved,
        step: ctx.step,
        reason: "loop_approved"
      ))
      deltaSeq = deltaSeq + 1

  var hasLoopMeta = false
  for e in nodeEdges:
    if e.kind != mkError and not e.isErrorEdge and not e.meta.isNil and e.meta.kind == JObject:
      if e.meta.hasKey("loopBack") or e.meta.hasKey("onApproved"):
        hasLoopMeta = true
        break

  var selectedEdges: seq[EdgeDef] = @[]
  if hasLoopMeta and maxIter > 0:
    for e in nodeEdges:
      if e.kind == mkError or e.isErrorEdge:
        continue
      let isLoopBack = not e.meta.isNil and e.meta.kind == JObject and
                       e.meta.hasKey("loopBack") and e.meta["loopBack"].kind == JBool and
                       e.meta["loopBack"].getBool()
      if (isLoopBack and not isApproved) or (not isLoopBack and isApproved):
        selectedEdges.add(e)
  else:
    selectedEdges = nonErrorEdgesFor(nodeEdges)

  var toolCallsArr = newJArray()
  for tc in respToolCalls:
    var argsNode: JsonNode
    try:
      argsNode = parseJson(tc.argsJson)
    except CatchableError:
      argsNode = newJObject()
    toolCallsArr.add(canonicalJson(%*{
      "arguments": argsNode,
      "id": tc.id,
      "name": tc.name
    }))

  let outPayload = canonicalJson(%*{
    "content": respContent,
    "finishReason": respFinishReason,
    "model": respModel,
    "roleId": roleId,
    "slot": outSlot,
    "toolCalls": toolCallsArr
  })
  let outEnvs = buildNonErrorOutbound(ctx.node.id, ctx.step, iid, selectedEdges, outPayload)

  result = NodeOutcome(
    deltas: deltas,
    outbound: outEnvs,
    info: @[utteranceEv, usageEv],
    err: none(RuntimeError)
  )

proc makeLlmRunner*(deps: RoleRuntimeDeps, edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncLlm (I8, R31, SPEC 5.4).
  let depsBox = newDepsBox(deps)
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      result = executeLlmNode(addr depsBox[], nodeEdges, ctx)
  )

proc makeLlmRunnerWithMap(depsBox: RoleDepsBox, mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeLlmNode(addr depsBox[], nodeEdges, ctx)
  )

proc makeLlmRunnerWithPtr(depsPtr: ptr RoleDepsBoxObj, mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeLlmNode(depsPtr, nodeEdges, ctx)
  )

proc executeToolNode(depsPtr: ptr RoleDepsBoxObj, nodeEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  let toolName = if ctx.node.toolName.strip().len > 0: ctx.node.toolName.strip()
                 else: getConfigStr(ctx.node, "toolName").strip()
  if toolName.len == 0:
    result = NodeOutcome(
      err: some(makeError(ekValidation, "errMissingToolName",
        "Tool node '" & $ctx.node.id & "' missing toolName", ctx.node.id, ctx.step))
    )
    return

  if depsPtr[].toolProvider.run.isNil:
    result = NodeOutcome(
      err: some(makeError(ekContract, "errMissingToolProvider",
        "ToolProvider.run is nil for node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
    )
    return

  let roleId = ctx.node.roleId.strip()
  var roleIdx = -1
  if roleId.len > 0:
    roleIdx = findRoleIdx(depsPtr[].roles, roleId)
    if roleIdx < 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errUnknownRole",
          "Unknown roleId '" & roleId & "' on tool node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
      )
      return
    if not (toolName in depsPtr[].roles[roleIdx].allowedTools):
      result = NodeOutcome(
        err: some(makeError(ekContract, "errToolNotAllowedForRole",
          "Tool '" & toolName & "' is not allowed for role '" & roleId & "'", ctx.node.id, ctx.step))
      )
      return

  let iid = resolveInterlocutor(ctx.node, depsPtr[].roles, roleIdx)
  var argsObj = newJObject()
  let cfgArgs = getConfigNode(ctx.node, "toolArgs")
  if not cfgArgs.isNil and cfgArgs.kind != JNull:
    if cfgArgs.kind != JObject:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidToolArgs",
          "toolArgs on node '" & $ctx.node.id & "' must be a JSON object", ctx.node.id, ctx.step))
      )
      return
    argsObj = renderJsonTemplates(cfgArgs, ctx)

  for env in sortedInbox(ctx.inbox):
    if not env.payload.isNil and env.payload.kind == JObject:
      for keyName in ["toolArgs", "arguments"]:
        if env.payload.hasKey(keyName) and env.payload[keyName].kind == JObject:
          var keys: seq[string] = @[]
          for k in env.payload[keyName].keys:
            keys.add(k)
          sort(keys)
          for k in keys:
            if not argsObj.hasKey(k):
              argsObj[k] = cloneJson(env.payload[keyName][k])

  let canonicalArgs = canonicalJson(argsObj)
  var tOk = false
  var tErr = ""
  var resJsonStr = ""

  acquire(depsPtr[].toolLock.lock)
  try:
    var tRes: ToolResult
    try:
      try:
        tRes = depsPtr[].toolProvider.run(toolName, canonicalArgs)
      except CatchableError as e:
        tRes = toolErr("Unhandled tool exception: " & e.msg)
      tOk = tRes.ok
      tErr = tRes.error
      resJsonStr = toCanonicalJsonString(toolResultToJson(tRes))
    finally:
      tRes = ToolResult()
  finally:
    release(depsPtr[].toolLock.lock)

  var resJson: JsonNode
  try:
    resJson = parseJson(resJsonStr)
    if resJson.isNil or resJson.kind != JObject or not resJson.hasKey("data"):
      tOk = false
      if tErr.len == 0:
        tErr = "Tool result JSON missing required object/data field"
      resJson = canonicalJson(toolResultToJson(toolErr(tErr)))
  except CatchableError as e:
    tOk = false
    if tErr.len == 0:
      tErr = "Tool result JSON round-trip failed: " & e.msg
    else:
      tErr = tErr & " (JSON round-trip failed: " & e.msg & ")"
    resJson = canonicalJson(toolResultToJson(toolErr(tErr)))

  let toolText = if tOk: toolName & ": " & toCanonicalJsonString(resJson["data"])
                 else: toolName & " error: " & tErr
  let toolEv = InfoEvent(
    nodeId: ctx.node.id,
    interlocutorId: iid,
    kind: "tool",
    text: toolText,
    meta: resJson
  )

  let captureErr = getConfigBool(ctx.node, "captureToolError", false)
  if not tOk and not captureErr:
    let errMsg = if tErr.len > 0: tErr else: "Tool '" & toolName & "' failed"
    result = NodeOutcome(
      info: @[toolEv],
      err: some(makeError(ekNode, "errToolFailed", errMsg, ctx.node.id, ctx.step, meta = resJson))
    )
    return

  var deltas: seq[Delta] = @[]
  let outSlot = resolveOutputSlot(ctx.node)
  if outSlot.len > 0:
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: 0,
      slotId: SlotId(outSlot),
      op: doSet,
      value: resJson,
      step: ctx.step,
      reason: "tool_output"
    ))

  let outEnvs = buildNonErrorOutbound(ctx.node.id, ctx.step, iid, nodeEdges, resJson)
  result = NodeOutcome(
    deltas: deltas,
    outbound: outEnvs,
    info: @[toolEv],
    err: none(RuntimeError)
  )

proc makeToolRunner*(deps: RoleRuntimeDeps, edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncTool avec contrôle allowedTools et D6/R21/R29.
  let depsBox = newDepsBox(deps)
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      result = executeToolNode(addr depsBox[], nodeEdges, ctx)
  )

proc makeToolRunnerWithMap(depsBox: RoleDepsBox, mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeToolNode(addr depsBox[], nodeEdges, ctx)
  )

proc makeToolRunnerWithPtr(depsPtr: ptr RoleDepsBoxObj, mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeToolNode(depsPtr, nodeEdges, ctx)
  )

proc drillJsonPath(root: JsonNode, pathStr: string): Option[JsonNode] =
  if root.isNil:
    result = none(JsonNode)
    return
  let trimmed = pathStr.strip()
  if trimmed.len == 0:
    result = some(root)
    return
  var cur = root
  for part in trimmed.split('.'):
    if cur.isNil or cur.kind != JObject or not cur.hasKey(part):
      result = none(JsonNode)
      return
    cur = cur[part]
  result = some(cur)

proc asFloatVal(n: JsonNode): Option[float] =
  if n.isNil:
    result = none(float)
  elif n.kind == JInt:
    result = some(float(n.getBiggestInt()))
  elif n.kind == JFloat:
    result = some(n.getFloat())
  else:
    result = none(float)

proc isTruthyJson(vOpt: Option[JsonNode]): bool =
  if vOpt.isNone:
    result = false
    return
  let v = vOpt.get()
  if v.isNil or v.kind == JNull:
    result = false
  elif v.kind == JBool:
    result = v.getBool()
  elif v.kind == JInt:
    result = v.getBiggestInt() != 0
  elif v.kind == JFloat:
    result = v.getFloat() != 0.0
  elif v.kind == JString:
    result = v.getStr().len > 0
  elif v.kind == JArray or v.kind == JObject:
    result = v.len > 0
  else:
    result = true

proc matchPredicate(valOpt: Option[JsonNode], rule: JsonNode): bool =
  var hasExplicitOp = false
  if rule.hasKey("exists"):
    hasExplicitOp = true
    if rule["exists"].kind != JBool:
      result = false
      return
    let isPresent = valOpt.isSome and not valOpt.get().isNil and valOpt.get().kind != JNull
    if isPresent != rule["exists"].getBool():
      result = false
      return

  if rule.hasKey("equals"):
    hasExplicitOp = true
    if valOpt.isNone:
      result = false
      return
    if canonicalJson(valOpt.get()) != canonicalJson(rule["equals"]):
      result = false
      return

  if rule.hasKey("notEquals"):
    hasExplicitOp = true
    if valOpt.isNone:
      result = false
      return
    if canonicalJson(valOpt.get()) == canonicalJson(rule["notEquals"]):
      result = false
      return

  if rule.hasKey("contains"):
    hasExplicitOp = true
    if valOpt.isNone:
      result = false
      return
    let v = valOpt.get()
    let needle = rule["contains"]
    if v.kind == JString and needle.kind == JString:
      if not (needle.getStr() in v.getStr()):
        result = false
        return
    elif v.kind == JArray:
      var found = false
      let cNeedle = canonicalJson(needle)
      for item in v.items:
        if canonicalJson(item) == cNeedle:
          found = true
          break
      if not found:
        result = false
        return
    else:
      result = false
      return

  for opKey in ["gt", "gte", "lt", "lte"]:
    if rule.hasKey(opKey):
      hasExplicitOp = true
      if valOpt.isNone:
        result = false
        return
      let lhs = asFloatVal(valOpt.get())
      let rhs = asFloatVal(rule[opKey])
      if lhs.isNone or rhs.isNone:
        result = false
        return
      case opKey
      of "gt":
        if not (lhs.get() > rhs.get()):
          result = false
          return
      of "gte":
        if not (lhs.get() >= rhs.get()):
          result = false
          return
      of "lt":
        if not (lhs.get() < rhs.get()):
          result = false
          return
      of "lte":
        if not (lhs.get() <= rhs.get()):
          result = false
          return
      else:
        discard

  if not hasExplicitOp:
    result = isTruthyJson(valOpt)
  else:
    result = true

proc validateRouteRule(rule: JsonNode): Option[string] =
  if rule.isNil or rule.kind != JObject:
    result = some("Router rule must be a JSON object")
    return
  if not rule.hasKey("target") or rule["target"].kind != JString or rule["target"].getStr().strip().len == 0:
    result = some("Router rule requires non-empty string 'target'")
    return
  if rule.hasKey("whenInboxKind"):
    if rule["whenInboxKind"].kind != JString or rule["whenInboxKind"].getStr().strip().len == 0:
      result = some("Router rule 'whenInboxKind' must be a non-empty string")
      return
  if rule.hasKey("whenSlot"):
    if rule["whenSlot"].kind != JString or rule["whenSlot"].getStr().strip().len == 0:
      result = some("Router rule 'whenSlot' must be a non-empty string")
      return
  if rule.hasKey("whenPayloadField"):
    if rule["whenPayloadField"].kind != JString or rule["whenPayloadField"].getStr().strip().len == 0:
      result = some("Router rule 'whenPayloadField' must be a non-empty string")
      return
  if rule.hasKey("path"):
    if rule["path"].kind != JString:
      result = some("Router rule 'path' must be a string")
      return
  if not rule.hasKey("whenSlot") and not rule.hasKey("whenPayloadField") and not rule.hasKey("whenInboxKind"):
    result = some("Router rule requires at least one condition ('whenSlot', 'whenPayloadField', or 'whenInboxKind')")
    return
  if rule.hasKey("exists") and rule["exists"].kind != JBool:
    result = some("Router rule 'exists' must be a boolean")
    return
  for opKey in ["gt", "gte", "lt", "lte"]:
    if rule.hasKey(opKey):
      let opNode = rule[opKey]
      if opNode.kind == JInt:
        discard
      elif opNode.kind == JFloat:
        if classify(opNode.getFloat()) in {fcNan, fcInf, fcNegInf}:
          result = some("Router rule '" & opKey & "' must be a finite number")
          return
      else:
        result = some("Router rule '" & opKey & "' must be a number")
        return
  result = none(string)

proc evaluateRouteRule(rule: JsonNode, ctx: NodeContext, inboxSorted: seq[Envelope]): bool =
  if rule.isNil or rule.kind != JObject:
    result = false
    return
  let pathStr = if rule.hasKey("path") and rule["path"].kind == JString: rule["path"].getStr() else: ""

  if rule.hasKey("whenInboxKind"):
    if rule["whenInboxKind"].kind != JString:
      result = false
      return
    let expectedKind = rule["whenInboxKind"].getStr().strip()
    if expectedKind.len == 0 or inboxSorted.len == 0 or $inboxSorted[0].kind != expectedKind:
      result = false
      return

  if rule.hasKey("whenSlot"):
    if rule["whenSlot"].kind != JString:
      result = false
      return
    let sName = rule["whenSlot"].getStr().strip()
    let rawSlot = if sName.len > 0: ctx.stateSnapshot.getSlot(SlotId(sName)) else: none(JsonNode)
    let valOpt = if rawSlot.isSome and pathStr.len > 0: drillJsonPath(rawSlot.get(), pathStr)
                 else: rawSlot
    result = matchPredicate(valOpt, rule)
  elif rule.hasKey("whenPayloadField"):
    if rule["whenPayloadField"].kind != JString:
      result = false
      return
    let fPath = rule["whenPayloadField"].getStr().strip()
    let valOpt = if inboxSorted.len > 0: drillJsonPath(inboxSorted[0].payload, fPath)
                 else: none(JsonNode)
    result = matchPredicate(valOpt, rule)
  elif rule.hasKey("whenInboxKind"):
    result = true
  else:
    result = false

proc executeRouterNode(nodeEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  let inboxSorted = sortedInbox(ctx.inbox)
  var targetName = ""
  let routesNode = getConfigNode(ctx.node, "routes")
  if not routesNode.isNil:
    if routesNode.kind != JArray:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidRouterRoutes",
          "Router routes must be a JSON array on '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
      )
      return
    for rule in routesNode.items:
      let ruleErr = validateRouteRule(rule)
      if ruleErr.isSome:
        result = NodeOutcome(
          err: some(makeError(ekValidation, "errInvalidRouteRule",
            ruleErr.get(), ctx.node.id, ctx.step))
        )
        return
    for rule in routesNode.items:
      if evaluateRouteRule(rule, ctx, inboxSorted):
        targetName = rule["target"].getStr().strip()
        break

  if targetName.len == 0:
    targetName = getConfigStr(ctx.node, "defaultTarget").strip()

  if targetName.len == 0:
    result = NodeOutcome(
      err: some(makeError(ekContract, "errNoMatchingRoute",
        "Router '" & $ctx.node.id & "' matched no route and has no defaultTarget", ctx.node.id, ctx.step))
    )
    return

  let targetId = NodeId(targetName)
  var hasEdgeToTarget = false
  for e in nodeEdges:
    if e.kind != mkError and not e.isErrorEdge and e.toNode == targetId:
      hasEdgeToTarget = true
      break
  if not hasEdgeToTarget:
    result = NodeOutcome(
      err: some(makeError(ekChannel, "errUndeclaredRouteTarget",
        "Router '" & $ctx.node.id & "' has no outgoing non-error edge to '" & targetName & "'",
        ctx.node.id, ctx.step))
    )
    return

  let fwdPayload = if inboxSorted.len > 0: cloneJson(inboxSorted[0].payload)
                   else: canonicalJson(%*{"routedTo": targetName})
  let outEnvs = buildNonErrorOutbound(
    ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, fwdPayload, some(targetId)
  )
  result = NodeOutcome(outbound: outEnvs)

proc makeRouterRunner*(edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncRouter avec routage déterministe (D6, R12, R31).
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      result = executeRouterNode(nodeEdges, ctx)
  )

proc makeRouterRunnerWithMap(mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeRouterNode(nodeEdges, ctx)
  )

proc executeMergeNode(nodeEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  let inboxSorted = sortedInbox(ctx.inbox)
  let mergeModeNode = getConfigNode(ctx.node, "mergeMode")
  var mergeMode = "object"
  if not mergeModeNode.isNil:
    if mergeModeNode.kind != JString:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidMergeMode",
          "mergeMode must be a string on node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
      )
      return
    mergeMode = mergeModeNode.getStr().strip()
  let outSlot = resolveOutputSlot(ctx.node)
  var iterSlot = getConfigStr(ctx.node, "iterationSlot").strip()
  var approvedSlot = getConfigStr(ctx.node, "approvedSlot").strip()
  let maxIter = getConfigInt(ctx.node, "maxIterations", 0)
  let approveOn = getConfigInt(ctx.node, "approveOnIteration", maxIter)

  var deltas: seq[Delta] = @[]
  var deltaSeq = 0

  if mergeMode == "passthrough":
    if iterSlot.len > 0:
      if approvedSlot.len > 0 and approveOn <= 0:
        result = NodeOutcome(
          err: some(makeError(ekValidation, "errInvalidLoopConfig",
            "Merge node '" & $ctx.node.id & "' with iterationSlot/approvedSlot requires maxIterations > 0 or approveOnIteration > 0",
            ctx.node.id, ctx.step))
        )
        return
      var curIter = 0
      let iterOpt = ctx.stateSnapshot.getSlot(SlotId(iterSlot))
      if iterOpt.isSome and iterOpt.get().kind == JInt:
        curIter = iterOpt.get().getInt()
      let nextIter = curIter + 1
      deltas.add(Delta(
        sourceNode: ctx.node.id,
        seqInNode: deltaSeq,
        slotId: SlotId(iterSlot),
        op: doSet,
        value: %nextIter,
        step: ctx.step,
        reason: "merge_iteration"
      ))
      deltaSeq = deltaSeq + 1
      if approvedSlot.len > 0:
        let isApproved = (approveOn > 0 and nextIter >= approveOn)
        deltas.add(Delta(
          sourceNode: ctx.node.id,
          seqInNode: deltaSeq,
          slotId: SlotId(approvedSlot),
          op: doSet,
          value: %isApproved,
          step: ctx.step,
          reason: "merge_approved"
        ))
        deltaSeq = deltaSeq + 1

    let fwdPayload = if inboxSorted.len > 0: cloneJson(inboxSorted[0].payload) else: newJObject()
    let outEnvs = buildNonErrorOutbound(ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, fwdPayload)
    result = NodeOutcome(deltas: deltas, outbound: outEnvs)
    return

  if not (mergeMode in ["object", "", "array", "concat"]):
    result = NodeOutcome(
      err: some(makeError(ekValidation, "errInvalidMergeMode",
        "Unknown mergeMode '" & mergeMode & "' on node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
    )
    return

  var sourceSlots: seq[SlotId] = @[]
  if ctx.node.reads.len > 0:
    for r in ctx.node.reads:
      let rStr = $r
      if rStr != outSlot and rStr != iterSlot and rStr != approvedSlot:
        sourceSlots.add(r)
    sort(sourceSlots)
  else:
    let srcCfg = getConfigNode(ctx.node, "sourceSlots")
    if not srcCfg.isNil and srcCfg.kind == JArray:
      for item in srcCfg.items:
        if item.kind == JString and item.getStr().strip().len > 0:
          sourceSlots.add(SlotId(item.getStr().strip()))
      sort(sourceSlots)
    else:
      for sk in ctx.stateSnapshot.slotKeys():
        let sStr = $sk
        if sStr != outSlot and sStr != "prompt" and sStr != iterSlot and
           sStr != approvedSlot and not sStr.startsWith("__"):
          sourceSlots.add(sk)
      sort(sourceSlots)

  var mergedNode: JsonNode
  case mergeMode
  of "array":
    var arr = newJArray()
    for sk in sourceSlots:
      let vOpt = ctx.stateSnapshot.getSlot(sk)
      if vOpt.isSome:
        arr.add(canonicalJson(vOpt.get()))
    if arr.len == 0:
      for env in inboxSorted:
        arr.add(canonicalJson(env.payload))
    mergedNode = arr
  of "concat":
    var parts: seq[string] = @[]
    for sk in sourceSlots:
      let vOpt = ctx.stateSnapshot.getSlot(sk)
      if vOpt.isSome:
        let txt = jsonValueToText(vOpt.get())
        if txt.len > 0:
          parts.add(txt)
    if parts.len == 0:
      for env in inboxSorted:
        let txt = jsonValueToText(env.payload)
        if txt.len > 0:
          parts.add(txt)
    mergedNode = newJString(parts.join("\n"))
  of "object", "":
    var obj = newJObject()
    for sk in sourceSlots:
      let vOpt = ctx.stateSnapshot.getSlot(sk)
      if vOpt.isSome:
        obj[$sk] = canonicalJson(vOpt.get())
    if obj.len == 0:
      for idx, env in inboxSorted:
        let k = if obj.hasKey($env.fromNode): $env.fromNode & "_" & $idx else: $env.fromNode
        obj[k] = canonicalJson(env.payload)
    mergedNode = canonicalJson(obj)
  else:
    result = NodeOutcome(
      err: some(makeError(ekValidation, "errInvalidMergeMode",
        "Unknown mergeMode '" & mergeMode & "' on node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
    )
    return

  if outSlot.len > 0:
    let explicitStrNode = getConfigNode(ctx.node, "asJsonString")
    let declType = getDeclaredSlotType(ctx.stateSnapshot, SlotId(outSlot))
    let storedVal =
      if mergeMode == "concat":
        mergedNode
      elif not explicitStrNode.isNil and explicitStrNode.kind == JBool:
        if explicitStrNode.getBool(): newJString(toCanonicalJsonString(mergedNode))
        else: mergedNode
      elif declType == some(stJsonObject) or declType == some(stJsonArray):
        mergedNode
      else:
        newJString(toCanonicalJsonString(mergedNode))
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: deltaSeq,
      slotId: SlotId(outSlot),
      op: doSet,
      value: storedVal,
      step: ctx.step,
      reason: "merge_output"
    ))
    deltaSeq = deltaSeq + 1

  if iterSlot.len > 0:
    if approvedSlot.len > 0 and approveOn <= 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidLoopConfig",
          "Merge node '" & $ctx.node.id & "' with iterationSlot/approvedSlot requires maxIterations > 0 or approveOnIteration > 0",
          ctx.node.id, ctx.step))
      )
      return
    var curIter = 0
    let iterOpt = ctx.stateSnapshot.getSlot(SlotId(iterSlot))
    if iterOpt.isSome and iterOpt.get().kind == JInt:
      curIter = iterOpt.get().getInt()
    let nextIter = curIter + 1
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: deltaSeq,
      slotId: SlotId(iterSlot),
      op: doSet,
      value: %nextIter,
      step: ctx.step,
      reason: "merge_iteration"
    ))
    deltaSeq = deltaSeq + 1
    if approvedSlot.len > 0:
      let isApproved = (approveOn > 0 and nextIter >= approveOn)
      deltas.add(Delta(
        sourceNode: ctx.node.id,
        seqInNode: deltaSeq,
        slotId: SlotId(approvedSlot),
        op: doSet,
        value: %isApproved,
        step: ctx.step,
        reason: "merge_approved"
      ))
      deltaSeq = deltaSeq + 1

  let outPayload = canonicalJson(%*{
    "merged": mergedNode,
    "slot": outSlot
  })
  let outEnvs = buildNonErrorOutbound(ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, outPayload)
  result = NodeOutcome(deltas: deltas, outbound: outEnvs)

proc makeMergeRunner*(edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncMerge agrégrant déterministement slots/inbox (R12, R31).
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      result = executeMergeNode(nodeEdges, ctx)
  )

proc makeMergeRunnerWithMap(mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeMergeNode(nodeEdges, ctx)
  )

proc mixLocalSeed64(x: uint64): uint64 =
  var z = x + 0x9e3779b97f4a7c15'u64
  z = (z xor (z shr 30)) * 0xbf58476d1ce4e5b9'u64
  z = (z xor (z shr 27)) * 0x94d049bb133111eb'u64
  result = z xor (z shr 31)

proc makeLocalChildRng(seed: uint64): Rng =
  var s = if seed == 0'u64: 0x9e3779b97f4a7c15'u64 else: seed
  result = Rng(
    nextInt: proc(bound: int): int {.gcsafe.} =
      if bound <= 0:
        result = 0
      else:
        s = s + 0x9e3779b97f4a7c15'u64
        let z = mixLocalSeed64(s)
        result = int(z mod uint64(bound)),
    nextFloat: proc(): float {.gcsafe.} =
      s = s + 0x9e3779b97f4a7c15'u64
      let z = mixLocalSeed64(s)
      result = float((z shr 11) and 0x1FFFFFFFFFFFFF'u64) / float(0x20000000000000'u64)
  )

proc buildSubgraphRegistry(depsPtr: ptr RoleDepsBoxObj, childDepth: int, graph: GraphDef): NodeRegistry {.gcsafe.}

proc executeSubgraphNode(depsPtr: ptr RoleDepsBoxObj, currentDepth: int,
                         nodeEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  let maxDepth = if depsPtr[].maxSubgraphDepth > 0: depsPtr[].maxSubgraphDepth else: DefaultMaxSubgraphDepth
  if currentDepth >= maxDepth:
    result = NodeOutcome(
      err: some(makeError(ekContract, "errSubgraphDepthExceeded",
        "Subgraph recursion depth " & $currentDepth & " exceeds limit " & $maxDepth,
        ctx.node.id, ctx.step))
    )
    return

  var childGraph: GraphDef
  let inlineSub = getConfigNode(ctx.node, "subgraph")
  if not inlineSub.isNil:
    let decRes = graphFromJson(inlineSub)
    if decRes.issue.isSome:
      let iss = decRes.issue.get()
      let ek = if iss.clause in ["I2/R9", "V1"]: ekVersion else: ekValidation
      result = NodeOutcome(err: some(makeError(ek, iss.code, iss.message, ctx.node.id, ctx.step)))
      return
    childGraph = decRes.graph
  else:
    let subId = getConfigStr(ctx.node, "subgraphId").strip()
    if subId.len == 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errMissingSubgraphDef",
          "Subgraph node '" & $ctx.node.id & "' missing 'subgraph' or 'subgraphId'",
          ctx.node.id, ctx.step))
      )
      return
    var foundIdx = -1
    for i in 0 ..< depsPtr[].subgraphs.len:
      if depsPtr[].subgraphs[i].id == subId:
        foundIdx = i
        break
    if foundIdx < 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errUnknownSubgraph",
          "Unknown subgraphId '" & subId & "'", ctx.node.id, ctx.step))
      )
      return
    childGraph = thawGraph(depsPtr[].subgraphs[foundIdx].graph)

  let valRes = validateGraph(childGraph, depsPtr[].strictErrorPaths)
  if not valRes.ok:
    let iss = valRes.issues[0]
    let ek = if iss.clause == "V1": ekVersion else: ekValidation
    result = NodeOutcome(err: some(makeError(ek, iss.code, iss.message, ctx.node.id, ctx.step)))
    return

  var childInit: seq[tuple[slotId: SlotId, value: JsonNode]] = @[]
  var boundChildSlots: seq[string] = @[]

  let inputMapNode = getConfigNode(ctx.node, "inputMap")
  if not inputMapNode.isNil:
    if inputMapNode.kind != JObject:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidSubgraphInputMap",
          "inputMap must be a JSON object", ctx.node.id, ctx.step))
      )
      return
    var keys: seq[string] = @[]
    for k in inputMapNode.keys:
      keys.add(k)
    sort(keys)
    for childSlotStr in keys:
      if inputMapNode[childSlotStr].kind != JString:
        result = NodeOutcome(
          err: some(makeError(ekValidation, "errInvalidSubgraphInputMap",
            "inputMap values must be slot name strings", ctx.node.id, ctx.step))
        )
        return
      let parentSlotId = SlotId(inputMapNode[childSlotStr].getStr())
      let vOpt = ctx.stateSnapshot.getSlot(parentSlotId)
      if vOpt.isSome:
        childInit.add((slotId: SlotId(childSlotStr), value: cloneJson(vOpt.get())))
        boundChildSlots.add(childSlotStr)

  var sortedReads = ctx.node.reads
  sort(sortedReads)
  for r in sortedReads:
    if not ($r in boundChildSlots) and childGraph.findSlot(r).isSome:
      let vOpt = ctx.stateSnapshot.getSlot(r)
      if vOpt.isSome:
        childInit.add((slotId: r, value: cloneJson(vOpt.get())))
        boundChildSlots.add($r)

  if not ("prompt" in boundChildSlots) and childGraph.findSlot(SlotId("prompt")).isSome:
    let pOpt = ctx.stateSnapshot.getSlot(SlotId("prompt"))
    if pOpt.isSome:
      childInit.add((slotId: SlotId("prompt"), value: cloneJson(pOpt.get())))

  let childReg = buildSubgraphRegistry(depsPtr, currentDepth + 1, childGraph)
  var childRouterOpt = none(ChannelRouter)
  acquire(depsPtr[].routerLock.lock)
  try:
    if not depsPtr[].channelRouterFactory.isNil:
      childRouterOpt = some(depsPtr[].channelRouterFactory())
  finally:
    release(depsPtr[].routerLock.lock)

  var childRngSeed = 0x12345678'u64
  if not ctx.rng.nextInt.isNil:
    let hi = uint64(ctx.rng.nextInt(0x3FFFFFFF))
    let lo = uint64(ctx.rng.nextInt(0x3FFFFFFF))
    childRngSeed = mixLocalSeed64((hi shl 30) xor lo)
  let childRng = makeLocalChildRng(childRngSeed)

  let childCfg = RunConfig(
    runId: RunId($ctx.runId & "/" & $ctx.node.id),
    rng: childRng,
    clock: defaultClock(),
    executor: sequentialExecutor(),
    channelRouter: childRouterOpt,
    initialValues: childInit,
    strictErrorPaths: depsPtr[].strictErrorPaths
  )
  let childRes = runGraph(childGraph, childReg, childCfg)

  var forwardedInfo: seq[InfoEvent] = @[]
  for ev in childRes.trace.infoEvents:
    var fwd = ev
    fwd.seq = 0'i64
    fwd.timestampMs = 0'i64
    fwd.meta = cloneJson(ev.meta)
    forwardedInfo.add(fwd)

  if childRes.status != rsCompleted or childRes.error.isSome:
    let cErr = if childRes.error.isSome: childRes.error.get()
               else: makeError(ekNode, "errSubgraphFailed", "Subgraph failed", ctx.node.id, ctx.step)
    result = NodeOutcome(
      info: forwardedInfo,
      err: some(makeError(
        cErr.kind,
        cErr.code,
        cErr.message,
        ctx.node.id,
        ctx.step,
        cErr.recoverable,
        canonicalJson(%*{"childNodeId": $cErr.nodeId, "childError": runtimeErrorToJson(cErr)})
      ))
    )
    return

  var deltas: seq[Delta] = @[]
  var deltaSeq = 0
  var writtenParentSlots: seq[string] = @[]

  let outputMapNode = getConfigNode(ctx.node, "outputMap")
  if not outputMapNode.isNil:
    if outputMapNode.kind != JObject:
      result = NodeOutcome(
        info: forwardedInfo,
        err: some(makeError(ekValidation, "errInvalidSubgraphOutputMap",
          "outputMap must be a JSON object", ctx.node.id, ctx.step))
      )
      return
    var keys: seq[string] = @[]
    for k in outputMapNode.keys:
      keys.add(k)
    sort(keys)
    for parentSlotStr in keys:
      if outputMapNode[parentSlotStr].kind != JString:
        result = NodeOutcome(
          info: forwardedInfo,
          err: some(makeError(ekValidation, "errInvalidSubgraphOutputMap",
            "outputMap values must be slot name strings", ctx.node.id, ctx.step))
        )
        return
      let childSlotId = SlotId(outputMapNode[parentSlotStr].getStr())
      let vOpt = childRes.finalState.getSlot(childSlotId)
      if vOpt.isSome:
        deltas.add(Delta(
          sourceNode: ctx.node.id,
          seqInNode: deltaSeq,
          slotId: SlotId(parentSlotStr),
          op: doSet,
          value: cloneJson(vOpt.get()),
          step: ctx.step,
          reason: "subgraph_output"
        ))
        deltaSeq = deltaSeq + 1
        writtenParentSlots.add(parentSlotStr)

  var sortedWrites = ctx.node.writes
  sort(sortedWrites)
  for w in sortedWrites:
    if not ($w in writtenParentSlots):
      let vOpt = childRes.finalState.getSlot(w)
      if vOpt.isSome:
        deltas.add(Delta(
          sourceNode: ctx.node.id,
          seqInNode: deltaSeq,
          slotId: w,
          op: doSet,
          value: cloneJson(vOpt.get()),
          step: ctx.step,
          reason: "subgraph_output"
        ))
        deltaSeq = deltaSeq + 1
        writtenParentSlots.add($w)

  var outPayload = newJObject()
  for d in deltas:
    outPayload[$d.slotId] = cloneJson(d.value)
  let outEnvs = buildNonErrorOutbound(
    ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, canonicalJson(outPayload)
  )
  result = NodeOutcome(
    deltas: deltas,
    outbound: outEnvs,
    info: forwardedInfo,
    err: none(RuntimeError)
  )

proc makeSubgraphRunner*(deps: RoleRuntimeDeps, edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncSubgraph (SPEC 9, D6, V1-V8).
  let depsBox = newDepsBox(deps)
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      result = executeSubgraphNode(addr depsBox[], depsBox.subgraphDepth, nodeEdges, ctx)
  )

proc makeSubgraphRunnerWithMap(depsBox: RoleDepsBox, mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeSubgraphNode(addr depsBox[], depsBox.subgraphDepth, nodeEdges, ctx)
  )

proc makeSubgraphRunnerWithPtr(depsPtr: ptr RoleDepsBoxObj, depth: int, mapBox: EdgeLookupBox): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeSubgraphNode(depsPtr, depth, nodeEdges, ctx)
  )

proc assembleRegistry(startRunner, endRunner, llmRunner, toolRunner,
                      routerRunner, mergeRunner, subgraphRunner: NodeRunner): NodeRegistry =
  result = @[
    (FactoryStart, startRunner),
    (FactoryEnd, endRunner),
    (FactoryLlm, llmRunner),
    (FactoryTool, toolRunner),
    (FactoryRouter, routerRunner),
    (FactoryMerge, mergeRunner),
    (FactorySubgraph, subgraphRunner),
    ("role.llm", llmRunner),
    ("role.tool", toolRunner),
    ("role.router", routerRunner),
    ("role.merge", mergeRunner),
    ("role.subgraph", subgraphRunner),
    ("ncStart", startRunner),
    ("ncEnd", endRunner),
    ("ncLlm", llmRunner),
    ("ncTool", toolRunner),
    ("ncRouter", routerRunner),
    ("ncMerge", mergeRunner),
    ("ncSubgraph", subgraphRunner)
  ]

proc buildNodeRegistry*(deps: RoleRuntimeDeps, graph: Option[GraphDef] = none(GraphDef)): NodeRegistry {.gcsafe.} =
  ## Construit le registre complet des NodeRunner pour les 7 catégories de nœuds (I4, R31).
  let depsBox = newDepsBox(deps)
  let edgeMap = if graph.isSome: buildEdgeLookup(graph.get())
                else: initOrderedTable[string, seq[SerializedEdge]]()
  let mapBox = newEdgeLookupBox(edgeMap)
  let startRunner = makeStartRunnerWithMap(mapBox)
  let endRunner = makeEndRunner()
  let llmRunner = makeLlmRunnerWithMap(depsBox, mapBox)
  let toolRunner = makeToolRunnerWithMap(depsBox, mapBox)
  let routerRunner = makeRouterRunnerWithMap(mapBox)
  let mergeRunner = makeMergeRunnerWithMap(mapBox)
  let subgraphRunner = makeSubgraphRunnerWithMap(depsBox, mapBox)
  result = assembleRegistry(startRunner, endRunner, llmRunner, toolRunner,
                            routerRunner, mergeRunner, subgraphRunner)

proc buildNodeRegistry*(deps: RoleRuntimeDeps, graph: GraphDef): NodeRegistry =
  ## Surcharge construisant le registre des NodeRunner à partir d'un GraphDef (I4, R31).
  result = buildNodeRegistry(deps, some(graph))

proc buildSubgraphRegistry(depsPtr: ptr RoleDepsBoxObj, childDepth: int, graph: GraphDef): NodeRegistry {.gcsafe.} =
  let mapBox = newEdgeLookupBox(buildEdgeLookup(graph))
  let startRunner = makeStartRunnerWithMap(mapBox)
  let endRunner = makeEndRunner()
  let llmRunner = makeLlmRunnerWithPtr(depsPtr, mapBox)
  let toolRunner = makeToolRunnerWithPtr(depsPtr, mapBox)
  let routerRunner = makeRouterRunnerWithMap(mapBox)
  let mergeRunner = makeMergeRunnerWithMap(mapBox)
  let subgraphRunner = makeSubgraphRunnerWithPtr(depsPtr, childDepth, mapBox)
  result = assembleRegistry(startRunner, endRunner, llmRunner, toolRunner,
                            routerRunner, mergeRunner, subgraphRunner)
