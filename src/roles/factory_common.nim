## Types partagés, gabarits et aides sans état des fabriques de nœuds (C11.2, I7, R12, R31).
import std/[json, options, algorithm, strutils, tables, locks]
import ../core/[ids, types, state, graph]
import ../llm/types as llmTypes
import ../tools/types as toolTypes
import ./factory_isolation

const
  FactoryStart* = "start"
  FactoryEnd* = "end"
  FactoryLlm* = "llm"
  FactoryTool* = "tool"
  FactoryRouter* = "router"
  FactoryMerge* = "merge"
  FactorySubgraph* = "subgraph"
  FactorySpeechEmit* = "speech.emit"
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
    toolRunnerWrapper*: proc(r: NodeRunner): NodeRunner {.gcsafe.}

  RoleLockObj* = object
    lock*: Lock
    initialized*: bool

  RoleDepsBoxObj* = object
    llmLock*: RoleLockObj
    toolLock*: RoleLockObj
    routerLock*: RoleLockObj
    llmClient*: LlmClient
    toolProvider*: ToolProvider
    channelRouterFactory*: proc(): ChannelRouter {.gcsafe.}
    roles*: seq[SerializedRole]
    subgraphs*: seq[SerializedSubgraph]
    maxSubgraphDepth*: int
    subgraphDepth*: int
    strictErrorPaths*: bool
    toolRunnerWrapper*: proc(r: NodeRunner): NodeRunner {.gcsafe.}

  EdgeLookup* = OrderedTable[string, seq[SerializedEdge]]
  RoleDepsBox* = ref RoleDepsBoxObj
  EdgeLookupBox* = ref EdgeLookup
  FixedEdgesBox* = ref seq[SerializedEdge]

proc `=destroy`*(l: RoleLockObj) =
  ## Libère le verrou natif d'un RoleLockObj lors de la destruction ORC.
  if l.initialized:
    deinitLock(l.lock)

proc initRoleLock*(l: var RoleLockObj) =
  ## Initialise un RoleLockObj pour synchroniser l'accès aux fournisseurs.
  initLock(l.lock)
  l.initialized = true

proc getConfigNode*(n: NodeDef, key: string): JsonNode =
  ## Lit une clé de configuration depuis NodeDef.config puis NodeDef.meta.
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey(key) and n.config[key].kind != JNull:
    result = n.config[key]
  elif not n.meta.isNil and n.meta.kind == JObject and n.meta.hasKey(key) and n.meta[key].kind != JNull:
    result = n.meta[key]
  else:
    result = nil

proc getConfigStr*(n: NodeDef, key: string, defaultVal: string = ""): string =
  ## Lit une chaîne de configuration sur un NodeDef avec valeur par défaut.
  let node = getConfigNode(n, key)
  if not node.isNil and node.kind == JString:
    result = node.getStr()
  else:
    result = defaultVal

proc getConfigInt*(n: NodeDef, key: string, defaultVal: int = 0): int =
  ## Lit un entier de configuration sur un NodeDef avec valeur par défaut.
  let node = getConfigNode(n, key)
  if not node.isNil and node.kind == JInt:
    result = node.getInt()
  else:
    result = defaultVal

proc getConfigBool*(n: NodeDef, key: string, defaultVal: bool = false): bool =
  ## Lit un booléen de configuration sur un NodeDef avec valeur par défaut.
  let node = getConfigNode(n, key)
  if not node.isNil and node.kind == JBool:
    result = node.getBool()
  else:
    result = defaultVal

proc resolveOutputSlot*(n: NodeDef): string =
  ## Détermine le slot de sortie déclaré d'un nœud (config.outputSlot ou premier writes).
  let cfgOut = getConfigStr(n, "outputSlot").strip()
  if cfgOut.len > 0:
    result = cfgOut
  elif n.writes.len > 0:
    result = $n.writes[0]
  else:
    result = ""

proc hasDeclaredSlot*(s: State, slotId: SlotId): bool =
  ## Indique si un SlotId figure parmi les slots déclarés dans State.
  for d in s.declaredSlots():
    if d.id == slotId:
      result = true
      return
  result = false

proc jsonValueToText*(v: JsonNode): string =
  ## Convertit un JsonNode scalaire ou structuré en représentation textuelle canonique.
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

proc sortedInbox*(inbox: seq[Envelope]): seq[Envelope] =
  ## Trie déterministement une boîte de réception par (fromNode, id) (R12).
  var res = inbox
  sort(res, proc(a, b: Envelope): int =
    result = cmp(a.fromNode, b.fromNode)
    if result == 0:
      result = cmp(a.id, b.id)
  )
  result = res

proc inboxToText*(inbox: seq[Envelope]): string =
  ## Sérialise canoniquement les charges de la boîte de réception triée (R12).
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

proc newDepsBox*(deps: RoleRuntimeDeps): RoleDepsBox =
  ## Emballe et fige RoleRuntimeDeps dans une boîte thread-safe sous ORC.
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
  res.toolRunnerWrapper = deps.toolRunnerWrapper
  result = res

proc newEdgeLookupBox*(edgeMap: EdgeLookup): EdgeLookupBox =
  ## Emballe un EdgeLookup dans une référence dédiée.
  var res: EdgeLookupBox
  new(res)
  res[] = edgeMap
  result = res

proc newFixedEdgesBox*(edges: seq[EdgeDef]): FixedEdgesBox =
  ## Emballe et fige une liste statique d'arêtes dans une référence dédiée.
  var res: FixedEdgesBox
  new(res)
  var serialized = newSeq[SerializedEdge](edges.len)
  for i in 0 ..< edges.len:
    serialized[i] = freezeEdge(edges[i])
  res[] = serialized
  result = res

proc findRoleIdx*(roles: seq[SerializedRole], id: string): int =
  ## Recherche l'indice d'un rôle figé par identifiant ou retourne -1.
  for i in 0 ..< roles.len:
    if roles[i].id == id:
      result = i
      return
  result = -1

proc buildEdgeLookup*(g: GraphDef): EdgeLookup =
  ## Construit l'index des arêtes sortantes par NodeId trié (R12).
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

proc buildIncomingEdgeLookup*(g: GraphDef): EdgeLookup =
  ## Construit l'index des arêtes entrantes par NodeId trié (R12).
  var lookup = initOrderedTable[string, seq[SerializedEdge]]()
  var sortedNodes = g.nodes
  sort(sortedNodes, proc(a, b: NodeDef): int = cmp(a.id, b.id))
  for n in sortedNodes:
    let rawEdges = g.incomingEdges(n.id)
    var serialized = newSeq[SerializedEdge](rawEdges.len)
    for i in 0 ..< rawEdges.len:
      serialized[i] = freezeEdge(rawEdges[i])
    lookup[$n.id] = serialized
  result = lookup

proc nonErrorEdgesFor*(edges: seq[EdgeDef]): seq[EdgeDef] =
  ## Filtre les arêtes non-erreur d'une liste d'arêtes.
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

proc resolveInterlocutor*(n: NodeDef, roles: seq[SerializedRole], roleIdx: int): InterlocutorId =
  ## Résout l'InterlocutorId effectif d'un nœud depuis NodeDef, RoleSpec ou NodeId.
  if not n.interlocutorId.isEmpty():
    result = n.interlocutorId
  elif roleIdx >= 0 and not roles[roleIdx].interlocutorId.isEmpty():
    result = roles[roleIdx].interlocutorId
  elif n.roleId.strip().len > 0:
    result = InterlocutorId(n.roleId.strip())
  else:
    result = InterlocutorId($n.id)

proc mapLlmErrorKind*(k: LlmErrorKind, code: string = "", meta: JsonNode = nil): ErrorKind =
  ## Mappe un LlmErrorKind (ou erreur EventSink/NDJSON) vers ErrorKind du noyau.
  let hasChanMeta = not meta.isNil and meta.kind == JObject and
    meta.hasKey("runtimeErrorKind") and meta["runtimeErrorKind"].kind == JString and
    meta["runtimeErrorKind"].getStr() == $ekChannel
  if hasChanMeta or code.startsWith("errEventSink") or code.startsWith("errNdjson"):
    result = ekChannel
    return
  case k
  of lekBudget: result = ekBudget
  of lekTimeout: result = ekTimeout
  of lekVersion: result = ekVersion
  of lekInvalidRequest: result = ekContract
  else: result = ekNode

proc lookupEdgesFor*(edgeMap: ptr EdgeLookup, fixedEdges: ptr seq[SerializedEdge], nid: NodeId): seq[EdgeDef] =
  ## Extrait et dégèle les arêtes associées à un NodeId depuis la table ou la liste fixe.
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
