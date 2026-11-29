## Contrats de valeurs cœur du noyau : erreurs, validation, état, enveloppes, graphe et rôles (D7, I1, SI-21).
import std/[json, options]
import ./[ids, payload_schema, condition, types_enums]

type
  RuntimeError* = object
    kind*: ErrorKind
    code*: string
    message*: string
    nodeId*: NodeId
    step*: int
    recoverable*: bool
    meta*: JsonNode

  ValidationIssue* = object
    clause*: string
    code*: string
    message*: string
    nodeId*: NodeId
    edgeId*: EdgeId

  ValidationError* = ValidationIssue

  ValidationResult* = object
    ok*: bool
    issues*: seq[ValidationIssue]
    hasCycles*: bool

  SlotDecl* = object
    id*: SlotId
    slotType*: SlotType
    required*: bool
    defaultValue*: JsonNode
    conflictPolicy*: Option[ConflictPolicy]

  Delta* = object
    sourceNode*: NodeId
    seqInNode*: int
    slotId*: SlotId
    op*: DeltaOp
    value*: JsonNode
    step*: int
    reason*: string
    meta*: JsonNode

  DeltaApplyResult* = object
    ok*: bool
    appliedCount*: int
    error*: Option[RuntimeError]

  InfoEvent* = object
    seq*: int64
    timestampMs*: int64
    nodeId*: NodeId
    interlocutorId*: InterlocutorId
    kind*: string
    text*: string
    meta*: JsonNode

  Envelope* = object
    schemaVersion*: string
    id*: string
    kind*: MessageKind
    channelId*: ChannelId
    fromNode*: NodeId
    toNode*: Option[NodeId]
    step*: int
    payload*: JsonNode
    interlocutorId*: InterlocutorId
    meta*: JsonNode

  ChannelDef* = object
    id*: ChannelId
    semantics*: ChannelSemantics
    capacity*: int
    queueWaitMs*: int
    allowedKinds*: seq[MessageKind]
    meta*: JsonNode

  NodeDef* = object
    id*: NodeId
    category*: NodeCategory
    factoryId*: string
    roleId*: string
    toolName*: string
    interlocutorId*: InterlocutorId
    reads*: seq[SlotId]
    writes*: seq[SlotId]
    config*: JsonNode
    payloadContract*: Option[PayloadContract]
    meta*: JsonNode

  EdgeDef* = object
    id*: EdgeId
    fromNode*: NodeId
    toNode*: NodeId
    kind*: MessageKind
    channelId*: ChannelId
    condition*: Option[EdgeCondition]
    slotId*: Option[SlotId]
    isErrorEdge*: bool
    payloadContract*: Option[PayloadContract]
    meta*: JsonNode

  GraphDef* = object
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

  RoleSpec* = object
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
    outputContract*: Option[PayloadContract]
    meta*: JsonNode
