## Sérialisation d'isolement inter-threads pour GraphDef, RoleSpec et arêtes sous ORC (C11.2, R11, R12).
import std/[json, options]
import ../core/[ids, types]
import ./contract_checks

type
  SerializedEdge* = object
    id*: EdgeId
    fromNode*: NodeId
    toNode*: NodeId
    kind*: MessageKind
    channelId*: ChannelId
    condition*: Option[EdgeCondition]
    slotId*: Option[SlotId]
    isErrorEdge*: bool
    payloadContractJson*: string
    metaJson*: string

  SerializedRole* = object
    schemaVersion*: string
    id*: string
    name*: string
    interlocutorId*: InterlocutorId
    color*: string
    systemPrompt*: string
    model*: string
    allowedTools*: seq[string]
    temperature*: float
    maxTokens*: int
    outputContractJson*: string
    metaJson*: string

  IsolatedSlotDecl* = object
    id*: SlotId
    slotType*: SlotType
    required*: bool
    defaultValueJson*: string
    conflictPolicy*: Option[ConflictPolicy]

  IsolatedChannelDef* = object
    id*: ChannelId
    semantics*: ChannelSemantics
    capacity*: int
    queueWaitMs*: int
    allowedKinds*: seq[MessageKind]
    metaJson*: string

  IsolatedNodeDef* = object
    id*: NodeId
    category*: NodeCategory
    factoryId*: string
    roleId*: string
    toolName*: string
    interlocutorId*: InterlocutorId
    reads*: seq[SlotId]
    writes*: seq[SlotId]
    configJson*: string
    payloadContractJson*: string
    metaJson*: string

  IsolatedGraph* = object
    schemaVersion*: string
    id*: string
    name*: string
    entryNode*: NodeId
    maxSteps*: int
    conflictPolicy*: ConflictPolicy
    slots*: seq[IsolatedSlotDecl]
    channels*: seq[IsolatedChannelDef]
    nodes*: seq[IsolatedNodeDef]
    edges*: seq[SerializedEdge]
    metaJson*: string

  SerializedSubgraph* = object
    id*: string
    graph*: IsolatedGraph

proc freezeJsonStr*(n: JsonNode): string =
  ## Sérialise un JsonNode en chaîne JSON canonique pour isolement inter-threads.
  if n.isNil:
    result = ""
  else:
    result = toCanonicalJsonString(n)

proc thawJsonStr*(s: string): JsonNode =
  ## Désérialise un JsonNode figé en chaîne JSON.
  if s.len == 0:
    result = nil
  else:
    try:
      result = parseJson(s)
    except CatchableError:
      result = newJNull()

proc freezeEdge*(e: EdgeDef): SerializedEdge =
  ## Fige une EdgeDef sous forme sans référence partagée.
  result = SerializedEdge(
    id: e.id,
    fromNode: e.fromNode,
    toNode: e.toNode,
    kind: e.kind,
    channelId: e.channelId,
    condition: e.condition,
    slotId: e.slotId,
    isErrorEdge: e.isErrorEdge,
    payloadContractJson: freezePayloadContract(e.payloadContract),
    metaJson: freezeJsonStr(e.meta)
  )

proc thawEdge*(se: SerializedEdge): EdgeDef =
  ## Reconstruit une EdgeDef isolée depuis sa représentation figée.
  result = EdgeDef(
    id: se.id,
    fromNode: se.fromNode,
    toNode: se.toNode,
    kind: se.kind,
    channelId: se.channelId,
    condition: se.condition,
    slotId: se.slotId,
    isErrorEdge: se.isErrorEdge,
    payloadContract: thawPayloadContract(se.payloadContractJson),
    meta: thawJsonStr(se.metaJson)
  )

proc freezeSlotDecl*(s: SlotDecl): IsolatedSlotDecl =
  ## Fige une SlotDecl pour isolement ORC inter-threads.
  result = IsolatedSlotDecl(
    id: s.id,
    slotType: s.slotType,
    required: s.required,
    defaultValueJson: freezeJsonStr(s.defaultValue),
    conflictPolicy: s.conflictPolicy
  )

proc thawSlotDecl*(s: IsolatedSlotDecl): SlotDecl =
  ## Reconstruit une SlotDecl isolée depuis sa forme figée.
  result = SlotDecl(
    id: s.id,
    slotType: s.slotType,
    required: s.required,
    defaultValue: thawJsonStr(s.defaultValueJson),
    conflictPolicy: s.conflictPolicy
  )

proc freezeChannelDef*(c: ChannelDef): IsolatedChannelDef =
  ## Fige une ChannelDef pour isolement ORC inter-threads.
  result = IsolatedChannelDef(
    id: c.id,
    semantics: c.semantics,
    capacity: c.capacity,
    queueWaitMs: c.queueWaitMs,
    allowedKinds: c.allowedKinds,
    metaJson: freezeJsonStr(c.meta)
  )

proc thawChannelDef*(c: IsolatedChannelDef): ChannelDef =
  ## Reconstruit une ChannelDef isolée depuis sa forme figée.
  result = ChannelDef(
    id: c.id,
    semantics: c.semantics,
    capacity: c.capacity,
    queueWaitMs: c.queueWaitMs,
    allowedKinds: c.allowedKinds,
    meta: thawJsonStr(c.metaJson)
  )

proc freezeNodeDef*(n: NodeDef): IsolatedNodeDef =
  ## Fige un NodeDef pour isolement ORC inter-threads.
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
    payloadContractJson: freezePayloadContract(n.payloadContract),
    metaJson: freezeJsonStr(n.meta)
  )

proc thawNodeDef*(n: IsolatedNodeDef): NodeDef =
  ## Reconstruit un NodeDef isolé depuis sa forme figée.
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
    payloadContract: thawPayloadContract(n.payloadContractJson),
    meta: thawJsonStr(n.metaJson)
  )

proc freezeGraph*(g: GraphDef): IsolatedGraph =
  ## Fige un GraphDef complet pour transfert sans partage mémoire.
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

proc thawGraph*(ig: IsolatedGraph): GraphDef =
  ## Reconstruit un GraphDef isolé depuis sa forme figée.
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

proc freezeRole*(r: RoleSpec): SerializedRole =
  ## Fige un RoleSpec pour stockage isolé dans RoleDepsBox.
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
    outputContractJson: freezePayloadContract(r.outputContract),
    metaJson: freezeJsonStr(r.meta)
  )

proc thawRoleForEstimate*(r: SerializedRole): RoleSpec =
  ## Reconstruit un RoleSpec léger pour l'estimation budgétaire des sous-graphes.
  result = RoleSpec(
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
    outputContract: none(PayloadContract),
    meta: newJNull()
  )
