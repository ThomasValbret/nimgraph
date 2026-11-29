# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Contrats de types, énumérations fermées et sérialisation canonique du noyau (D7, I1, I2, I6, R9, R12, R33).
import std/[json, options, algorithm]
import ./[ids, payload_schema, condition]

export payload_schema, condition

const
  CurrentSchemaVersion* = "1.1"
  SupportedSchemaVersions* = ["1.0", "1.1"]

proc isSupportedSchemaVersion*(v: string): bool =
  ## Indique si une version de schéma est supportée en lecture (I2, C-VER-1).
  result = v in SupportedSchemaVersions

type
  # I6, R33 : énumérations fermées en version 1.x
  NodeCategory* = enum
    ncStart = "start"
    ncEnd = "end"
    ncLlm = "llm"
    ncTool = "tool"
    ncRouter = "router"
    ncMerge = "merge"
    ncSubgraph = "subgraph"
    ncHuman = "human"

  MessageKind* = enum
    mkControl = "control"
    mkData = "data"
    mkInfo = "info"
    mkError = "error"

  ChannelSemantics* = enum
    csDirect = "direct"
    csBroadcast = "broadcast"
    csQueue = "queue"
    csLatest = "latest"
    csBarrier = "barrier"

  ErrorKind* = enum
    ekValidation = "validation"
    ekVersion = "version"
    ekContract = "contract"
    ekChannel = "channel"
    ekNode = "node"
    ekBudget = "budget"
    ekTimeout = "timeout"
    ekUnknown = "unknown"
    ekStale = "stale"

  SlotType* = enum
    stAny = "any"
    stString = "string"
    stInt = "int"
    stFloat = "float"
    stBool = "bool"
    stJsonObject = "object"
    stJsonArray = "array"

  DeltaOp* = enum
    doSet = "set"
    doDelete = "delete"
    doMergeObject = "merge_object"
    doAppend = "append"

  ConflictPolicy* = enum
    cpFailClosed = "fail_closed"
    cpNodeIdOrder = "node_id_order"

  JoinPolicy* = enum
    jpAllRequired = "all_required"
    jpQuorum = "quorum"
    jpFirstSuccess = "first_success"

  RunStatus* = enum
    rsPending = "pending"
    rsRunning = "running"
    rsCompleted = "completed"
    rsFailed = "failed"
    rsWaiting = "waiting"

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

  StreamEventKind* = enum
    sekRunStart = "run_start"
    sekRunEnd = "run_end"
    sekStepStart = "step_start"
    sekStepEnd = "step_end"
    sekActivationStart = "activation_start"
    sekActivationEnd = "activation_end"
    sekDeltaApplied = "delta_applied"
    sekConflictResolved = "conflict_resolved"
    sekEnvelopeSent = "envelope_sent"
    sekEnvelopeDelivered = "envelope_delivered"
    sekBarrierDecision = "barrier_decision"
    sekLlmCall = "llm_call"
    sekToolCall = "tool_call"
    sekAccountingReserve = "accounting_reserve"
    sekAccountingSettle = "accounting_settle"
    sekAccountingUnknown = "accounting_unknown"
    sekAccountingReleaseBeforeSend = "accounting_release_before_send"
    sekCheckpoint = "checkpoint"
    sekInfo = "info"
    sekError = "error"

  StreamEvent* = object
    schemaVersion*: string
    seq*: int64
    timestampMs*: int64
    runId*: RunId
    step*: int
    kind*: StreamEventKind
    nodeId*: NodeId
    status*: string
    payload*: JsonNode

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

  # I1, I7 : interfaces par enregistrements de closures
  Rng* = object
    nextInt*: proc(bound: int): int {.gcsafe.}
    nextFloat*: proc(): float {.gcsafe.}

  Clock* = object
    nowMs*: proc(): int64 {.gcsafe.}

  EventSink* = object
    emit*: proc(ev: InfoEvent) {.gcsafe.}
    emitStream*: proc(ev: StreamEvent): Option[RuntimeError] {.gcsafe.}

  ChannelAdmitResult* = object
    ok*: bool
    error*: Option[RuntimeError]

  ChannelDeliverResult* = object
    deliveries*: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]]
    error*: Option[RuntimeError]

  ChannelRouter* = object
    init*: proc(g: GraphDef): Option[RuntimeError] {.gcsafe.}
    admit*: proc(env: Envelope): ChannelAdmitResult {.gcsafe.}
    deliver*: proc(step: int): ChannelDeliverResult {.gcsafe.}
    hasPending*: proc(): bool {.gcsafe.}
    snapshot*: proc(): JsonNode {.gcsafe.}
    restore*: proc(snap: JsonNode): Option[RuntimeError] {.gcsafe.}
    setClock*: proc(c: Clock) {.gcsafe.}

  ActivationId* = object
    runId*: RunId
    nodeId*: NodeId
    branch*: string
    attempt*: Natural

  Lease* = object
    activationId*: ActivationId
    epoch*: int64
    acquiredAtMs*: int64
    expiresAtMs*: int64
    released*: bool

  LeaseAcquireStatus* = enum
    lasAcquired = "acquired"
    lasBusy = "busy"
    lasError = "error"

  LeaseAcquireResult* = object
    status*: LeaseAcquireStatus
    lease*: Lease
    error*: Option[RuntimeError]

  LeaseReadResult* = object
    found*: bool
    lease*: Lease
    error*: Option[RuntimeError]

  LeaseOpResult* = object
    ok*: bool
    error*: Option[RuntimeError]

  LeaseStore* = object
    acquire*: proc(id: ActivationId, nowMs, ttlMs: int64): LeaseAcquireResult {.gcsafe.}
    release*: proc(id: ActivationId, expectedEpoch, nowMs: int64): LeaseOpResult {.gcsafe.}
    read*: proc(id: ActivationId): LeaseReadResult {.gcsafe.}

  HumanInputResult* = object
    found*: bool
    payload*: JsonNode
    error*: Option[RuntimeError]

  HumanConfirmResult* = object
    approved*: bool
    reason*: string

  # C9.4 : le noyau ne sait pas ce qu'est un humain, il attend seulement une entrée validée
  HumanInputPort* = object
    poll*: proc(runId: RunId, nodeId: NodeId): HumanInputResult {.gcsafe.}
    confirm*: proc(runId: RunId, nodeId: NodeId, payload: JsonNode): HumanConfirmResult {.gcsafe.}

  AttemptId* = ActivationId

  AccountingScope* = object
    runId*: RunId
    subgraphId*: Option[string]

  AccountingSnapshot* = object
    capMicroUsd*: Option[int64]
    spentMicroUsd*: int64
    reservedMicroUsd*: int64
    unknownHeldMicroUsd*: int64
    settledCount*: int
    unknownCount*: int
    releasedCount*: int

  AccountingSink* = object
    reserve*: proc(id: AttemptId, scope: AccountingScope, estimateMicroUsd: int64): Option[RuntimeError] {.gcsafe.}
    settle*: proc(id: AttemptId, scope: AccountingScope, actualMicroUsd: int64, usage: JsonNode): Option[RuntimeError] {.gcsafe.}
    markUnknown*: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.}
    releaseBeforeSend*: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.}
    snapshot*: proc(): AccountingSnapshot {.gcsafe.}

  ExternalEffectStatus* = enum
    eesUnknown = "unknown"
    eesCompleted = "completed"
    eesFailed = "failed"

  ExternalEffectOutcome* = object
    activationId*: ActivationId
    epoch*: int64
    effectKind*: string
    status*: ExternalEffectStatus
    reason*: string

proc cloneJson*(n: JsonNode): JsonNode =
  ## Clone récursivement un JsonNode pour isoler les références sous ORC.
  if n.isNil:
    result = newJNull()
  else:
    case n.kind
    of JNull:
      result = newJNull()
    of JBool:
      result = newJBool(n.getBool())
    of JInt:
      result = newJInt(n.getBiggestInt())
    of JFloat:
      result = newJFloat(n.getFloat())
    of JString:
      result = newJString(n.getStr())
    of JArray:
      var arr = newJArray()
      for item in n.items:
        arr.add(cloneJson(item))
      result = arr
    of JObject:
      var obj = newJObject()
      for k, v in n.pairs:
        obj[k] = cloneJson(v)
      result = obj

proc canonicalJson*(n: JsonNode): JsonNode =
  ## Retourne une copie JSON dont toutes les clés d'objet sont triées (R12).
  if n.isNil:
    result = newJNull()
  else:
    case n.kind
    of JNull:
      result = newJNull()
    of JBool:
      result = newJBool(n.getBool())
    of JInt:
      result = newJInt(n.getBiggestInt())
    of JFloat:
      result = newJFloat(n.getFloat())
    of JString:
      result = newJString(n.getStr())
    of JArray:
      var arr = newJArray()
      for item in n.items:
        arr.add(canonicalJson(item))
      result = arr
    of JObject:
      var keys: seq[string] = @[]
      for k in n.keys:
        keys.add(k)
      sort(keys)
      var obj = newJObject()
      for k in keys:
        obj[k] = canonicalJson(n[k])
      result = obj

proc toCanonicalJsonString*(n: JsonNode, prettyMode: bool = false): string =
  ## Sérialise un JsonNode sous forme canonique triée déterministe (R12).
  let canon = canonicalJson(n)
  if prettyMode:
    result = pretty(canon, 2)
  else:
    result = $canon

proc makeError*(kind: ErrorKind, code, message: string, nodeId = NodeId(""),
                step = 0, recoverable = false, meta: JsonNode = nil): RuntimeError =
  ## Construit un RuntimeError valeur sans héritage (D6, D7).
  result = RuntimeError(
    kind: kind,
    code: code,
    message: message,
    nodeId: nodeId,
    step: step,
    recoverable: recoverable,
    meta: if meta.isNil: newJNull() else: canonicalJson(meta)
  )

proc makeIssue*(clause, code, message: string, nodeId = NodeId(""),
                edgeId = EdgeId("")): ValidationIssue =
  ## Construit un ValidationIssue valeur sans héritage (D7).
  result = ValidationIssue(
    clause: clause,
    code: code,
    message: message,
    nodeId: nodeId,
    edgeId: edgeId
  )

proc checkSchemaVersion*(node: JsonNode): Option[ValidationIssue] =
  ## Vérifie la présence d'une schemaVersion supportée ("1.0" ou "1.1", I2, R9, C-VER-1).
  if node.isNil or node.kind != JObject:
    result = some(makeIssue("I2/R9", "errInvalidJsonObject",
      "Expected JSON object with schemaVersion"))
  elif not node.hasKey("schemaVersion"):
    result = some(makeIssue("I2/R9", "errMissingSchemaVersion",
      "Missing required field 'schemaVersion'"))
  elif node["schemaVersion"].kind != JString:
    result = some(makeIssue("I2/R9", "errInvalidSchemaVersionType",
      "Field 'schemaVersion' must be a string"))
  elif not isSupportedSchemaVersion(node["schemaVersion"].getStr()):
    result = some(makeIssue("I2/R9", "errUnsupportedSchemaVersion",
      "Unsupported schemaVersion '" & node["schemaVersion"].getStr() &
      "', expected '1.0' or '1.1'"))
  else:
    result = none(ValidationIssue)

proc checkStrictSchemaVersion*(node: JsonNode, expectedVersion: string): Option[ValidationIssue] =
  ## Vérifie l'égalité stricte avec expectedVersion (ex. consommateur 1.0 rejetant 1.1, C-VER-1.2).
  if node.isNil or node.kind != JObject:
    result = some(makeIssue("I2/R9", "errInvalidJsonObject",
      "Expected JSON object with schemaVersion"))
  elif not node.hasKey("schemaVersion"):
    result = some(makeIssue("I2/R9", "errMissingSchemaVersion",
      "Missing required field 'schemaVersion'"))
  elif node["schemaVersion"].kind != JString:
    result = some(makeIssue("I2/R9", "errInvalidSchemaVersionType",
      "Field 'schemaVersion' must be a string"))
  elif node["schemaVersion"].getStr() != expectedVersion:
    result = some(makeIssue("I2/R9", "errUnsupportedSchemaVersion",
      "Unsupported schemaVersion '" & node["schemaVersion"].getStr() &
      "', expected '" & expectedVersion & "'"))
  else:
    result = none(ValidationIssue)

proc parseNodeCategory*(s: string): Option[NodeCategory] =
  ## Parse strictement un NodeCategory fermé (I6, R33).
  case s
  of "start": result = some(ncStart)
  of "end": result = some(ncEnd)
  of "llm": result = some(ncLlm)
  of "tool": result = some(ncTool)
  of "router": result = some(ncRouter)
  of "merge": result = some(ncMerge)
  of "subgraph": result = some(ncSubgraph)
  of "human": result = some(ncHuman)
  else: result = none(NodeCategory)

proc parseMessageKind*(s: string): Option[MessageKind] =
  ## Parse strictement un MessageKind fermé (I6, R33).
  case s
  of "control": result = some(mkControl)
  of "data": result = some(mkData)
  of "info": result = some(mkInfo)
  of "error": result = some(mkError)
  else: result = none(MessageKind)

proc parseChannelSemantics*(s: string): Option[ChannelSemantics] =
  ## Parse strictement un ChannelSemantics fermé (I6, R33).
  case s
  of "direct": result = some(csDirect)
  of "broadcast": result = some(csBroadcast)
  of "queue": result = some(csQueue)
  of "latest": result = some(csLatest)
  of "barrier": result = some(csBarrier)
  else: result = none(ChannelSemantics)

proc parseErrorKind*(s: string): Option[ErrorKind] =
  ## Parse strictement un ErrorKind.
  case s
  of "validation": result = some(ekValidation)
  of "version": result = some(ekVersion)
  of "contract": result = some(ekContract)
  of "channel": result = some(ekChannel)
  of "node": result = some(ekNode)
  of "budget": result = some(ekBudget)
  of "timeout": result = some(ekTimeout)
  of "unknown": result = some(ekUnknown)
  of "stale": result = some(ekStale)
  else: result = none(ErrorKind)

proc parseSlotType*(s: string): Option[SlotType] =
  ## Parse strictement un SlotType.
  case s
  of "any": result = some(stAny)
  of "string": result = some(stString)
  of "int": result = some(stInt)
  of "float": result = some(stFloat)
  of "bool": result = some(stBool)
  of "object": result = some(stJsonObject)
  of "array": result = some(stJsonArray)
  else: result = none(SlotType)

proc parseDeltaOp*(s: string): Option[DeltaOp] =
  ## Parse strictement un DeltaOp.
  case s
  of "set": result = some(doSet)
  of "delete": result = some(doDelete)
  of "merge_object": result = some(doMergeObject)
  of "append": result = some(doAppend)
  else: result = none(DeltaOp)

proc parseConflictPolicy*(s: string): Option[ConflictPolicy] =
  ## Parse strictement un ConflictPolicy.
  case s
  of "fail_closed": result = some(cpFailClosed)
  of "node_id_order": result = some(cpNodeIdOrder)
  else: result = none(ConflictPolicy)

proc parseRunStatus*(s: string): Option[RunStatus] =
  ## Parse strictement un RunStatus.
  case s
  of "pending": result = some(rsPending)
  of "running": result = some(rsRunning)
  of "completed": result = some(rsCompleted)
  of "failed": result = some(rsFailed)
  of "waiting": result = some(rsWaiting)
  else: result = none(RunStatus)

proc runtimeErrorToJson*(e: RuntimeError): JsonNode =
  ## Sérialise un RuntimeError en JSON canonique (R12).
  var obj = newJObject()
  obj["code"] = %e.code
  obj["kind"] = %($e.kind)
  obj["message"] = %e.message
  obj["meta"] = canonicalJson(e.meta)
  obj["nodeId"] = e.nodeId.toJson()
  obj["recoverable"] = %e.recoverable
  obj["step"] = %e.step
  result = canonicalJson(obj)

proc runtimeErrorFromJson*(node: JsonNode): tuple[err: RuntimeError, issue: Option[ValidationIssue]] =
  ## Décode un RuntimeError depuis JSON en mode fermé.
  var zeroErr = RuntimeError()
  if node.isNil or node.kind != JObject:
    result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError must be a JSON object")))
    return
  let kindOpt = if node.hasKey("kind") and node["kind"].kind == JString:
                  parseErrorKind(node["kind"].getStr())
                else: none(ErrorKind)
  if kindOpt.isNone:
    result = (zeroErr, some(makeIssue("D6", "errInvalidErrorKind", "Invalid or missing RuntimeError.kind")))
    return
  var code = ""
  if node.hasKey("code"):
    if node["code"].kind != JString:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.code must be a string")))
      return
    code = node["code"].getStr()
  var msg = ""
  if node.hasKey("message"):
    if node["message"].kind != JString:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.message must be a string")))
      return
    msg = node["message"].getStr()
  var nid = NodeId("")
  if node.hasKey("nodeId"):
    if node["nodeId"].kind != JString:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.nodeId must be a string")))
      return
    nid = NodeId(node["nodeId"].getStr())
  var stepVal = 0
  if node.hasKey("step"):
    if node["step"].kind != JInt:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.step must be an integer")))
      return
    stepVal = node["step"].getInt()
  var recVal = false
  if node.hasKey("recoverable"):
    if node["recoverable"].kind != JBool:
      result = (zeroErr, some(makeIssue("D6", "errInvalidRuntimeError", "RuntimeError.recoverable must be a boolean")))
      return
    recVal = node["recoverable"].getBool()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (RuntimeError(
    kind: kindOpt.get(),
    code: code,
    message: msg,
    nodeId: nid,
    step: stepVal,
    recoverable: recVal,
    meta: metaVal
  ), none(ValidationIssue))

proc infoEventToJson*(ev: InfoEvent): JsonNode =
  ## Sérialise un InfoEvent en JSON canonique (R12).
  var obj = newJObject()
  obj["interlocutorId"] = ev.interlocutorId.toJson()
  obj["kind"] = %ev.kind
  obj["meta"] = canonicalJson(ev.meta)
  obj["nodeId"] = ev.nodeId.toJson()
  obj["seq"] = %ev.seq
  obj["text"] = %ev.text
  obj["timestampMs"] = %ev.timestampMs
  result = canonicalJson(obj)

proc infoEventFromJson*(node: JsonNode): tuple[ev: InfoEvent, issue: Option[ValidationIssue]] =
  ## Décode un InfoEvent depuis JSON en mode fermé.
  var zeroEv = InfoEvent()
  if node.isNil or node.kind != JObject:
    result = (zeroEv, some(makeIssue("D6", "errInvalidInfoEvent", "InfoEvent must be a JSON object")))
    return
  if not node.hasKey("seq") or node["seq"].kind != JInt or
     not node.hasKey("timestampMs") or node["timestampMs"].kind != JInt or
     not node.hasKey("kind") or node["kind"].kind != JString or
     not node.hasKey("text") or node["text"].kind != JString:
    result = (zeroEv, some(makeIssue("D6", "errMalformedInfoEvent", "Missing required fields in InfoEvent")))
    return
  var nid = NodeId("")
  if node.hasKey("nodeId"):
    if node["nodeId"].kind != JString:
      result = (zeroEv, some(makeIssue("D6", "errMalformedInfoEvent", "InfoEvent.nodeId must be a string")))
      return
    nid = NodeId(node["nodeId"].getStr())
  var iid = InterlocutorId("")
  if node.hasKey("interlocutorId"):
    if node["interlocutorId"].kind != JString:
      result = (zeroEv, some(makeIssue("D6", "errMalformedInfoEvent", "InfoEvent.interlocutorId must be a string")))
      return
    iid = InterlocutorId(node["interlocutorId"].getStr())
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (InfoEvent(
    seq: node["seq"].getBiggestInt(),
    timestampMs: node["timestampMs"].getBiggestInt(),
    nodeId: nid,
    interlocutorId: iid,
    kind: node["kind"].getStr(),
    text: node["text"].getStr(),
    meta: metaVal
  ), none(ValidationIssue))

proc deltaToJson*(d: Delta): JsonNode =
  ## Sérialise un Delta en JSON canonique (R12).
  var obj = newJObject()
  obj["meta"] = canonicalJson(d.meta)
  obj["op"] = %($d.op)
  obj["reason"] = %d.reason
  obj["seqInNode"] = %d.seqInNode
  obj["slotId"] = d.slotId.toJson()
  obj["sourceNode"] = d.sourceNode.toJson()
  obj["step"] = %d.step
  obj["value"] = canonicalJson(d.value)
  result = canonicalJson(obj)

proc deltaFromJson*(node: JsonNode): tuple[delta: Delta, issue: Option[ValidationIssue]] =
  ## Décode un Delta depuis JSON en mode fermé.
  var zeroDelta = Delta()
  if node.isNil or node.kind != JObject:
    result = (zeroDelta, some(makeIssue("D2", "errInvalidDelta", "Delta must be a JSON object")))
    return
  if not node.hasKey("slotId") or node["slotId"].kind != JString or
     not node.hasKey("op") or node["op"].kind != JString or
     not node.hasKey("sourceNode") or node["sourceNode"].kind != JString:
    result = (zeroDelta, some(makeIssue("D2", "errMalformedDelta", "Delta missing slotId, op, or sourceNode")))
    return
  let opOpt = parseDeltaOp(node["op"].getStr())
  if opOpt.isNone:
    result = (zeroDelta, some(makeIssue("D2", "errInvalidDeltaOp", "Unknown Delta.op")))
    return
  var seqVal = 0
  if node.hasKey("seqInNode"):
    if node["seqInNode"].kind != JInt:
      result = (zeroDelta, some(makeIssue("D2", "errInvalidDelta", "Delta.seqInNode must be an integer")))
      return
    seqVal = node["seqInNode"].getInt()
  var stepVal = 0
  if node.hasKey("step"):
    if node["step"].kind != JInt:
      result = (zeroDelta, some(makeIssue("D2", "errInvalidDelta", "Delta.step must be an integer")))
      return
    stepVal = node["step"].getInt()
  var reasonVal = ""
  if node.hasKey("reason"):
    if node["reason"].kind != JString:
      result = (zeroDelta, some(makeIssue("D2", "errInvalidDelta", "Delta.reason must be a string")))
      return
    reasonVal = node["reason"].getStr()
  let valNode = if node.hasKey("value"): canonicalJson(node["value"]) else: newJNull()
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (Delta(
    sourceNode: NodeId(node["sourceNode"].getStr()),
    seqInNode: seqVal,
    slotId: SlotId(node["slotId"].getStr()),
    op: opOpt.get(),
    value: valNode,
    step: stepVal,
    reason: reasonVal,
    meta: metaVal
  ), none(ValidationIssue))

proc envelopeToJson*(env: Envelope): JsonNode =
  ## Sérialise une Envelope en JSON canonique versionné (I2, R12).
  var obj = newJObject()
  obj["channelId"] = env.channelId.toJson()
  obj["fromNode"] = env.fromNode.toJson()
  obj["id"] = %env.id
  obj["interlocutorId"] = env.interlocutorId.toJson()
  obj["kind"] = %($env.kind)
  obj["meta"] = canonicalJson(env.meta)
  obj["payload"] = canonicalJson(env.payload)
  obj["schemaVersion"] = if env.schemaVersion.len > 0: %env.schemaVersion else: %CurrentSchemaVersion
  obj["step"] = %env.step
  if env.toNode.isSome:
    obj["toNode"] = env.toNode.get().toJson()
  else:
    obj["toNode"] = newJNull()
  result = canonicalJson(obj)

proc envelopeFromJson*(node: JsonNode): tuple[env: Envelope, issue: Option[ValidationIssue]] =
  ## Décode une Envelope depuis JSON en vérifiant schemaVersion == "1.0" (I2, R9).
  var zeroEnv = Envelope()
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome:
    result = (zeroEnv, verIssue)
    return
  if not node.hasKey("id") or node["id"].kind != JString or
     not node.hasKey("kind") or node["kind"].kind != JString or
     not node.hasKey("channelId") or node["channelId"].kind != JString or
     not node.hasKey("fromNode") or node["fromNode"].kind != JString:
    result = (zeroEnv, some(makeIssue("R7", "errMalformedEnvelope", "Envelope missing required fields")))
    return
  let kindOpt = parseMessageKind(node["kind"].getStr())
  if kindOpt.isNone:
    result = (zeroEnv, some(makeIssue("R8", "errInvalidMessageKind", "Invalid Envelope.kind")))
    return
  var toN = none(NodeId)
  if node.hasKey("toNode"):
    if node["toNode"].kind == JString:
      if node["toNode"].getStr().len > 0:
        toN = some(NodeId(node["toNode"].getStr()))
    elif node["toNode"].kind != JNull:
      result = (zeroEnv, some(makeIssue("R7", "errMalformedEnvelope", "Envelope.toNode must be a string or null")))
      return
  var stepVal = 0
  if node.hasKey("step"):
    if node["step"].kind != JInt:
      result = (zeroEnv, some(makeIssue("R7", "errMalformedEnvelope", "Envelope.step must be an integer")))
      return
    stepVal = node["step"].getInt()
  let payloadVal = if node.hasKey("payload"): canonicalJson(node["payload"]) else: newJNull()
  var iid = InterlocutorId("")
  if node.hasKey("interlocutorId"):
    if node["interlocutorId"].kind != JString:
      result = (zeroEnv, some(makeIssue("R7", "errMalformedEnvelope", "Envelope.interlocutorId must be a string")))
      return
    iid = InterlocutorId(node["interlocutorId"].getStr())
  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (Envelope(
    schemaVersion: node["schemaVersion"].getStr(),
    id: node["id"].getStr(),
    kind: kindOpt.get(),
    channelId: ChannelId(node["channelId"].getStr()),
    fromNode: NodeId(node["fromNode"].getStr()),
    toNode: toN,
    step: stepVal,
    payload: payloadVal,
    interlocutorId: iid,
    meta: metaVal
  ), none(ValidationIssue))
