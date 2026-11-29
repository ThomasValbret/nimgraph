## Types de configuration et de résultat du moteur d'exécution (D1, R35, C2, C5, C6, C9).
import std/[json, options, locks]
import ./[ids, types, delta, state, graph, validate, trace, checkpoint, payload, lease, resume, accounting, events, joins, human]

export types, delta, state, graph, validate, trace, checkpoint, payload, lease, resume, accounting, events, joins, human

type
  NodeRegistryEntry* = tuple[factoryId: string, runner: NodeRunner]
  NodeRegistry* = seq[NodeRegistryEntry]

  RunConfig* = object
    runId*: RunId
    rng*: Rng
    clock*: Clock
    eventSink*: EventSink
    executor*: Executor
    channelRouter*: Option[ChannelRouter]
    initialValues*: seq[tuple[slotId: SlotId, value: JsonNode]]
    resumeFrom*: Option[Checkpoint]
    checkpointInterval*: int
    strictErrorPaths*: bool
    leaseStore*: Option[LeaseStore]
    leaseTtlMs*: int64
    activationAttempt*: Natural
    accountingSink*: Option[AccountingSink]
    accountingScope*: Option[AccountingScope]
    humanPort*: Option[HumanInputPort]
    skipAccountingWrap*: bool
    estimateMicroUsd*: proc(ctx: NodeContext): int64 {.gcsafe.}
    interruptAt*: string
    injectFault*: string
    injectedStaleEpoch*: int64

  RunResult* = object
    status*: RunStatus
    finalState*: State
    trace*: TraceFile
    lastCheckpoint*: Option[Checkpoint]
    error*: Option[RuntimeError]

  ReplayResult* = object
    ok*: bool
    finalState*: State
    infoEvents*: seq[InfoEvent]
    error*: Option[RuntimeError]

type
  SharedRuntimeGuards* = ref object
    lock*: Lock
    rng*: Rng
    clock*: Clock
    sink*: EventSink
    nextSeq*: int64
    nextStreamSeq*: int64
    currentStep*: int
    liveInfo*: seq[InfoEvent]
