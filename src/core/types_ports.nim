## Ports closure-record et contrats d'exécution Phase 2 du noyau (I1, I7, C2, C4, C5, C6, C9, SI-11, SI-14, SI-15, SI-21).
import std/[json, options]
import ./[ids, types_model]

type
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
