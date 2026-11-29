## Validation statique de graphe (V1-V8, D6, I2, SPEC 5.4).
import std/[json, options, tables, algorithm]
import ./[ids, types, graph, payload, joins, subgraph_val, condition_val]

proc validateGraphImpl(g: GraphDef, strictErrorPaths: bool = false,
                       activeSubIds: seq[string] = @[]): ValidationResult {.gcsafe.} =
  ## Valide statiquement un GraphDef et ses sous-graphes selon V1-V8, C7, C8 et SPEC 5.4.
  var issues: seq[ValidationIssue] = @[]
  var hasCycles = false

  # V1 : schemaVersion in {"1.0", "1.1"}
  if not isSupportedSchemaVersion(g.schemaVersion):
    issues.add(makeIssue("V1", "errUnsupportedSchemaVersion",
      "Graph schemaVersion must be '1.0' or '1.1', got '" & g.schemaVersion & "'"))

  # V6 : maxSteps > 0
  if g.maxSteps <= 0:
    issues.add(makeIssue("V6", "errInvalidMaxSteps",
      "Graph maxSteps must be > 0 to bound execution"))

  # V2 : non-vacuité et unicité des identifiants
  if g.nodes.len == 0:
    issues.add(makeIssue("V2", "errEmptyGraph", "Graph must contain at least one node"))

  var nodeIds: seq[string] = @[]
  var startNodes: seq[NodeId] = @[]
  var endNodes: seq[NodeId] = @[]
  for n in g.nodes:
    if n.id.isEmpty():
      issues.add(makeIssue("V2", "errEmptyNodeId", "NodeId cannot be empty"))
    elif $n.id in nodeIds:
      issues.add(makeIssue("V2", "errDuplicateNodeId",
        "Duplicate NodeId '" & $n.id & "'", n.id))
    else:
      nodeIds.add($n.id)
      if n.category == ncStart:
        startNodes.add(n.id)
      elif n.category == ncEnd:
        endNodes.add(n.id)

  var slotIds: seq[string] = @[]
  for s in g.slots:
    if s.id.isEmpty():
      issues.add(makeIssue("V2", "errEmptySlotId", "SlotId cannot be empty"))
    elif $s.id in slotIds:
      issues.add(makeIssue("V2", "errDuplicateSlotId",
        "Duplicate SlotId '" & $s.id & "'"))
    else:
      slotIds.add($s.id)

  var channelIds: seq[string] = @[]
  for c in g.channels:
    if c.id.isEmpty():
      issues.add(makeIssue("V2", "errEmptyChannelId", "ChannelId cannot be empty"))
    elif $c.id in channelIds:
      issues.add(makeIssue("V2", "errDuplicateChannelId",
        "Duplicate ChannelId '" & $c.id & "'"))
    else:
      channelIds.add($c.id)
    # SPEC 5.4 : aucun canal n'autorise mkInfo
    if mkInfo in c.allowedKinds:
      issues.add(makeIssue("SPEC 5.4", "errInfoPlaneChannelViolation",
        "Channel '" & $c.id & "' cannot allow mkInfo"))
    # V6 : csQueue exige capacity > 0 ; C7.5 : queueWaitMs >= 0
    if c.semantics == csQueue and c.capacity <= 0:
      issues.add(makeIssue("V6", "errInvalidQueueCapacity",
        "Queue channel '" & $c.id & "' requires capacity > 0"))
    if c.queueWaitMs < 0:
      issues.add(makeIssue("C7.5", "errInvalidQueueWaitMs",
        "Channel '" & $c.id & "' queueWaitMs must be >= 0"))

  var edgeIds: seq[string] = @[]
  for e in g.edges:
    if e.id.isEmpty():
      issues.add(makeIssue("V2", "errEmptyEdgeId", "EdgeId cannot be empty"))
    elif $e.id in edgeIds:
      issues.add(makeIssue("V2", "errDuplicateEdgeId",
        "Duplicate EdgeId '" & $e.id & "'", edgeId = e.id))
    else:
      edgeIds.add($e.id)

  # V3 : présence de ncStart et ncEnd, cohérence de entryNode
  if startNodes.len == 0:
    issues.add(makeIssue("V3", "errMissingStartNode", "Graph must contain at least one ncStart node"))
  if endNodes.len == 0:
    issues.add(makeIssue("V3", "errMissingEndNode", "Graph must contain at least one ncEnd node"))
  if not g.entryNode.isEmpty():
    let entryOpt = g.findNode(g.entryNode)
    if entryOpt.isNone:
      issues.add(makeIssue("V3", "errMissingEntryNode",
        "entryNode '" & $g.entryNode & "' does not exist", g.entryNode))
    elif entryOpt.get().category != ncStart:
      issues.add(makeIssue("V3", "errInvalidEntryNodeCategory",
        "entryNode '" & $g.entryNode & "' must have category ncStart", g.entryNode))

  # V5 : vérification des slots lus/écrits par les nœuds
  for n in g.nodes:
    for r in n.reads:
      if not ($r in slotIds):
        issues.add(makeIssue("V5", "errUndeclaredReadSlot",
          "Node '" & $n.id & "' reads undeclared slot '" & $r & "'", n.id))
    for w in n.writes:
      if not ($w in slotIds):
        issues.add(makeIssue("V5", "errUndeclaredWriteSlot",
          "Node '" & $n.id & "' writes undeclared slot '" & $w & "'", n.id))

  # V4, V5, V7, SPEC 5.4 : validation des arêtes
  for e in g.edges:
    let fromOpt = g.findNode(e.fromNode)
    if fromOpt.isNone:
      issues.add(makeIssue("V4", "errDanglingEdgeFrom",
        "Edge '" & $e.id & "' references missing fromNode '" & $e.fromNode & "'",
        e.fromNode, e.id))
    let toOpt = g.findNode(e.toNode)
    if toOpt.isNone:
      issues.add(makeIssue("V4", "errDanglingEdgeTo",
        "Edge '" & $e.id & "' references missing toNode '" & $e.toNode & "'",
        e.toNode, e.id))
    let chOpt = g.findChannel(e.channelId)
    if chOpt.isNone:
      issues.add(makeIssue("V4", "errDanglingEdgeChannel",
        "Edge '" & $e.id & "' references missing channel '" & $e.channelId & "'",
        edgeId = e.id))
    else:
      let allowed = effectiveAllowedKinds(chOpt.get())
      if not (e.kind in allowed):
        issues.add(makeIssue("V4", "errEdgeKindNotAllowedByChannel",
          "Edge '" & $e.id & "' kind " & $e.kind & " is not allowed on channel '" & $e.channelId & "'",
          edgeId = e.id))
    if e.kind == mkInfo:
      issues.add(makeIssue("SPEC 5.4", "errInfoEdgeForbidden",
        "Edge '" & $e.id & "' cannot carry mkInfo (SPEC 5.4)", edgeId = e.id))
    if e.slotId.isSome and not ($e.slotId.get() in slotIds):
      issues.add(makeIssue("V5", "errUndeclaredEdgeSlot",
        "Edge '" & $e.id & "' references undeclared slot '" & $e.slotId.get() & "'",
        edgeId = e.id))
    if e.isErrorEdge and e.kind != mkError:
      issues.add(makeIssue("V7", "errInvalidErrorEdge",
        "Edge '" & $e.id & "' sets isErrorEdge=true but kind is " & $e.kind & " (expected mkError)",
        e.fromNode, e.id))
    if (e.kind == mkError or e.isErrorEdge) and toOpt.isSome and toOpt.get().category == ncStart:
      issues.add(makeIssue("V7", "errErrorEdgeTargetsStart",
        "Error edge '" & $e.id & "' cannot target a ncStart node", edgeId = e.id))
    if e.payloadContract.isSome:
      let pcIss = checkContractMeta(e.payloadContract.get(), edgeId = e.id)
      if pcIss.isSome:
        issues.add(pcIss.get())

  # V7 & V8 : contraintes structurelles par catégorie de nœud et factoryId
  for n in g.nodes:
    if g.schemaVersion == "1.0" and n.category == ncHuman:
      issues.add(makeIssue("I2/R9", "errHumanNodeInV10",
        "ncHuman node '" & $n.id & "' requires schemaVersion '1.1' (rejected on '1.0')", n.id))
    if n.payloadContract.isSome:
      let pcIss = checkContractMeta(n.payloadContract.get(), nodeId = n.id)
      if pcIss.isSome:
        issues.add(pcIss.get())
    if not (n.category in {ncStart, ncEnd, ncHuman}) and n.factoryId.len == 0:
      issues.add(makeIssue("V8", "errMissingFactoryId",
        "Executable node '" & $n.id & "' must declare a non-empty factoryId", n.id))
    let outs = g.outgoingEdges(n.id)
    if n.category == ncEnd:
      for oe in outs:
        if oe.kind in {mkControl, mkData}:
          issues.add(makeIssue("V7", "errEndNodeOutgoingEdge",
            "ncEnd node '" & $n.id & "' cannot have outgoing control/data edge '" & $oe.id & "'",
            n.id, oe.id))
    elif n.category == ncRouter:
      if outs.len == 0:
        issues.add(makeIssue("V7", "errRouterWithoutOutgoingEdge",
          "ncRouter node '" & $n.id & "' must have at least one outgoing edge", n.id))
    let requireErr = strictErrorPaths or
      (not n.meta.isNil and n.meta.kind == JObject and
       n.meta.hasKey("requireErrorEdge") and n.meta["requireErrorEdge"].kind == JBool and
       n.meta["requireErrorEdge"].getBool())
    if requireErr and not (n.category in {ncStart, ncEnd}):
      let errOuts = g.errorEdgesFrom(n.id)
      if errOuts.len == 0:
        issues.add(makeIssue("V7", "errMissingErrorEdge",
          "Node '" & $n.id & "' requires an outgoing mkError edge", n.id))

  # Détection de cycles par DFS déterministe (nœuds et arêtes triés)
  if nodeIds.len > 0:
    var adj = initTable[string, seq[string]]()
    var sortedNodeIds = nodeIds
    sort(sortedNodeIds)
    for nid in sortedNodeIds:
      adj[nid] = @[]
    var sortedEdges = g.edges
    sort(sortedEdges, proc(a, b: EdgeDef): int = cmp(a.id, b.id))
    for e in sortedEdges:
      if adj.hasKey($e.fromNode) and ($e.toNode in nodeIds):
        adj[$e.fromNode].add($e.toNode)

    var color = initTable[string, int]() # 0=non visité, 1=en cours, 2=terminé
    for nid in sortedNodeIds:
      color[nid] = 0

    proc dfs(u: string, adj: Table[string, seq[string]],
             color: var Table[string, int], foundCycle: var bool) =
      color[u] = 1
      for v in adj[u]:
        if color[v] == 1:
          foundCycle = true
        elif color[v] == 0:
          dfs(v, adj, color, foundCycle)
      color[u] = 2

    for nid in sortedNodeIds:
      if color[nid] == 0:
        dfs(nid, adj, color, hasCycles)

  for iss in validateConditionsAndHumans(g):
    issues.add(iss)
  for iss in validateJoinPolicies(g):
    issues.add(iss)
  for iss in validateSubgraphs(g, strictErrorPaths, activeSubIds, validateGraphImpl):
    issues.add(iss)

  result = ValidationResult(
    ok: issues.len == 0,
    issues: issues,
    hasCycles: hasCycles
  )

proc validateGraph*(g: GraphDef, strictErrorPaths: bool = false): ValidationResult =
  ## Valide statiquement un GraphDef selon V1-V8, C7 et C8 (SPEC 5.4).
  result = validateGraphImpl(g, strictErrorPaths, @[])
