## API programmatique de construction, validation et sérialisation canonique de GraphDef (SPEC2 C8.1-C8.2, AC8.1).
import std/[json, options, algorithm, strutils]
import ./[ids, types, payload, graph, validate]

type
  GraphBuilder* = object
    schemaVersion*: string
    id*: string
    name*: string
    entryNode*: NodeId
    maxSteps*: int
    conflictPolicy*: ConflictPolicy
    slots*: seq[SlotDecl]
    channels*: seq[ChannelDef]
    nodes*: seq[NodeDef]
    edges*: seq[EdgeDef]
    meta*: JsonNode

proc normalizeJsonObj(n: JsonNode): JsonNode =
  if n.isNil or n.kind == JNull:
    result = newJObject()
  else:
    result = canonicalJson(n)

proc normalizeJsonDefault(n: JsonNode): JsonNode =
  if n.isNil:
    result = newJNull()
  else:
    result = canonicalJson(n)

proc normalizeSlot(s: SlotDecl): SlotDecl =
  var res = s
  res.defaultValue = normalizeJsonDefault(s.defaultValue)
  result = res

proc normalizeChannel(c: ChannelDef): ChannelDef =
  var res = c
  res.meta = normalizeJsonObj(c.meta)
  result = res

proc normalizeNode(n: NodeDef): NodeDef =
  var res = n
  sort(res.reads)
  sort(res.writes)
  res.config = normalizeJsonObj(n.config)
  res.meta = normalizeJsonObj(n.meta)
  result = res

proc normalizeEdge(e: EdgeDef): EdgeDef =
  var res = e
  res.meta = normalizeJsonObj(e.meta)
  result = res

proc newGraphBuilder*(id, name: string; schemaVersion: string = CurrentSchemaVersion;
                      maxSteps: int = 1000; conflictPolicy: ConflictPolicy = cpFailClosed;
                      meta: JsonNode = newJObject()): GraphBuilder =
  ## Initialise un GraphBuilder canonique pour construire un GraphDef en code (C8.1).
  let effVer = if schemaVersion.strip().len > 0: schemaVersion else: CurrentSchemaVersion
  result = GraphBuilder(
    schemaVersion: effVer,
    id: id,
    name: name,
    entryNode: NodeId(""),
    maxSteps: maxSteps,
    conflictPolicy: conflictPolicy,
    slots: @[],
    channels: @[],
    nodes: @[],
    edges: @[],
    meta: normalizeJsonObj(meta)
  )

proc initGraphBuilder*(id, name: string; schemaVersion: string = CurrentSchemaVersion;
                       maxSteps: int = 1000; conflictPolicy: ConflictPolicy = cpFailClosed;
                       meta: JsonNode = newJObject()): GraphBuilder =
  ## Alias d'initialisation d'un GraphBuilder canonique (C8.1).
  result = newGraphBuilder(id, name, schemaVersion, maxSteps, conflictPolicy, meta)

proc addSlot*(b: var GraphBuilder; slot: SlotDecl) =
  ## Ajoute une déclaration de slot normalisée au constructeur (C8.1).
  b.slots.add(normalizeSlot(slot))

proc addSlot*(b: var GraphBuilder; id: string; slotType: SlotType = stAny;
              required: bool = false; defaultValue: JsonNode = newJNull();
              conflictPolicy: Option[ConflictPolicy] = none(ConflictPolicy)) =
  ## Ajoute un slot par paramètres typés au constructeur (C8.1).
  b.addSlot(SlotDecl(
    id: SlotId(id),
    slotType: slotType,
    required: required,
    defaultValue: defaultValue,
    conflictPolicy: conflictPolicy
  ))

proc addChannel*(b: var GraphBuilder; ch: ChannelDef) =
  ## Ajoute un canal normalisé au constructeur (C8.1).
  b.channels.add(normalizeChannel(ch))

proc addChannel*(b: var GraphBuilder; id: string; semantics: ChannelSemantics;
                 capacity: int = 0;
                 allowedKinds: seq[MessageKind] = @[mkControl, mkData, mkError];
                 meta: JsonNode = newJObject()) =
  ## Ajoute un canal par paramètres typés au constructeur (C8.1).
  b.addChannel(ChannelDef(
    id: ChannelId(id),
    semantics: semantics,
    capacity: capacity,
    allowedKinds: allowedKinds,
    meta: meta
  ))

proc addNode*(b: var GraphBuilder; node: NodeDef) =
  ## Ajoute un nœud normalisé au constructeur (C8.1).
  b.nodes.add(normalizeNode(node))

proc addEdge*(b: var GraphBuilder; edge: EdgeDef) =
  ## Ajoute une arête normalisée au constructeur (C8.1).
  b.edges.add(normalizeEdge(edge))

proc addEdge*(b: var GraphBuilder; id, fromNode, toNode: string; kind: MessageKind;
              channelId: string; condition: Option[EdgeCondition] = none(EdgeCondition);
              slotId: Option[SlotId] = none(SlotId); isErrorEdge: bool = false;
              payloadContract: Option[PayloadContract] = none(PayloadContract);
              meta: JsonNode = newJObject()) =
  ## Ajoute une arête par paramètres typés au constructeur (C8.1).
  b.addEdge(EdgeDef(
    id: EdgeId(id),
    fromNode: NodeId(fromNode),
    toNode: NodeId(toNode),
    kind: kind,
    channelId: ChannelId(channelId),
    condition: condition,
    slotId: slotId,
    isErrorEdge: isErrorEdge,
    payloadContract: payloadContract,
    meta: meta
  ))

proc addSubgraphNode*(b: var GraphBuilder; id, name, subgraphId: string;
                      childGraph: GraphDef; reads: seq[SlotId] = @[];
                      writes: seq[SlotId] = @[];
                      allowBudgetOverrun: bool = false; maxBudgetEur: float = 0.0;
                      meta: JsonNode = newJObject()) =
  ## Ajoute un nœud ncSubgraph avec frontière déclarée et graphe enfant canonique (C8.3).
  var sortedReads = reads
  sort(sortedReads)
  var sortedWrites = writes
  sort(sortedWrites)
  var cfg = newJObject()
  cfg["allowBudgetOverrun"] = %allowBudgetOverrun
  cfg["graph"] = graphToJson(childGraph)
  if maxBudgetEur > 0.0:
    cfg["maxBudgetEur"] = %maxBudgetEur
  if name.strip().len > 0:
    cfg["name"] = %name
  var rArr = newJArray()
  for r in sortedReads:
    rArr.add(r.toJson())
  cfg["reads"] = rArr
  cfg["subgraphId"] = %subgraphId.strip()
  var wArr = newJArray()
  for w in sortedWrites:
    wArr.add(w.toJson())
  cfg["writes"] = wArr

  b.addNode(NodeDef(
    id: NodeId(id),
    category: ncSubgraph,
    factoryId: "subgraph",
    reads: sortedReads,
    writes: sortedWrites,
    config: canonicalJson(cfg),
    meta: normalizeJsonObj(meta)
  ))

proc setEntryNode*(b: var GraphBuilder; entryNode: NodeId) =
  ## Définit explicitement le nœud d'entrée ncStart du graphe (C8.1).
  b.entryNode = entryNode

proc setEntryNode*(b: var GraphBuilder; entryNode: string) =
  ## Définit explicitement le nœud d'entrée ncStart par chaîne (C8.1).
  b.entryNode = NodeId(entryNode)

proc setConflictPolicy*(b: var GraphBuilder; conflictPolicy: ConflictPolicy) =
  ## Définit la politique de résolution de conflits du graphe (C8.1).
  b.conflictPolicy = conflictPolicy

proc setMaxSteps*(b: var GraphBuilder; maxSteps: int) =
  ## Définit la borne maxSteps du graphe (C8.1).
  b.maxSteps = maxSteps

proc setMeta*(b: var GraphBuilder; meta: JsonNode) =
  ## Définit les métadonnées canoniques du graphe (C8.1).
  b.meta = normalizeJsonObj(meta)

proc build*(b: GraphBuilder): GraphDef =
  ## Construit un GraphDef trié et normalisé prêt pour validation et sérialisation canonique (C8.1, AC8.1, R12).
  var sortedSlots: seq[SlotDecl] = @[]
  for s in b.slots:
    sortedSlots.add(normalizeSlot(s))
  sort(sortedSlots, proc(a, c: SlotDecl): int = cmp(a.id, c.id))

  var sortedChannels: seq[ChannelDef] = @[]
  for ch in b.channels:
    sortedChannels.add(normalizeChannel(ch))
  sort(sortedChannels, proc(a, c: ChannelDef): int = cmp(a.id, c.id))

  var sortedNodes: seq[NodeDef] = @[]
  for n in b.nodes:
    sortedNodes.add(normalizeNode(n))
  sort(sortedNodes, proc(a, c: NodeDef): int = cmp(a.id, c.id))

  var sortedEdges: seq[EdgeDef] = @[]
  for e in b.edges:
    sortedEdges.add(normalizeEdge(e))
  sort(sortedEdges, proc(a, c: EdgeDef): int = cmp(a.id, c.id))

  var effEntry = b.entryNode
  if effEntry.isEmpty():
    for n in sortedNodes:
      if n.category == ncStart:
        effEntry = n.id
        break

  let effVer = if b.schemaVersion.strip().len > 0: b.schemaVersion else: CurrentSchemaVersion
  result = GraphDef(
    schemaVersion: effVer,
    id: b.id,
    name: b.name,
    entryNode: effEntry,
    maxSteps: b.maxSteps,
    conflictPolicy: b.conflictPolicy,
    slots: sortedSlots,
    channels: sortedChannels,
    nodes: sortedNodes,
    edges: sortedEdges,
    meta: normalizeJsonObj(b.meta)
  )

proc buildGraph*(b: GraphBuilder): GraphDef =
  ## Alias de build retournant le GraphDef normalisé (C8.1).
  result = b.build()

proc validate*(b: GraphBuilder; strictErrorPaths: bool = false): seq[ValidationIssue] =
  ## Valide le graphe construit selon V1-V8 et les contrats de charge utile C1.1 (C8.1).
  let g = b.build()
  var issues = validateGraph(g, strictErrorPaths).issues
  for n in g.nodes:
    if n.payloadContract.isSome:
      let pcIss = checkContractMeta(n.payloadContract.get(), nodeId = n.id)
      if pcIss.isSome and not (pcIss.get() in issues):
        issues.add(pcIss.get())
  result = issues

proc buildValidated*(b: GraphBuilder;
                     strictErrorPaths: bool = false): tuple[graph: GraphDef, issues: seq[ValidationIssue]] =
  ## Construit le GraphDef normalisé et retourne conjointement ses ValidationIssue (C8.1).
  let g = b.build()
  let issues = b.validate(strictErrorPaths)
  result = (graph: g, issues: issues)

proc toCanonicalJson*(b: GraphBuilder): JsonNode =
  ## Sérialise le graphe construit en JSON canonique trié (AC8.1, R12).
  result = graphToJson(b.build())

proc toCanonicalJsonString*(b: GraphBuilder; prettyMode: bool = true): string =
  ## Sérialise le graphe construit en chaîne JSON canonique déterministe (AC8.1, R12).
  result = types.toCanonicalJsonString(b.toCanonicalJson(), prettyMode)
