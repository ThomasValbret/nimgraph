## État partagé d'une exécution (RunLoop) et initialisation du moteur (D1, D6, R35, C2, C4, C9).
import std/[json, options, algorithm, locks]
import ./[ids, types, delta, state, validate, trace, checkpoint, lease, resume, events, joins]
import ./[runtime_types, runtime_exec, direct_router, runtime_support]

type
  StageCtl* = enum
    scNext, scBreak, scContinue

  RunLoop* = ref object
    g*: GraphDef
    cfg*: RunConfig
    router*: ChannelRouter
    currentState*: State
    readyNodes*: seq[NodeId]
    completedNodes*: seq[NodeId]
    completedAttempts*: seq[ActivationId]
    unknownEffects*: seq[ExternalEffectOutcome]
    pendingInbox*: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]]
    joinCoord*: JoinCoordinator
    activeSubgraphCheckpoints*: JsonNode
    startStep*: int
    runId*: RunId
    exec*: Executor
    effLeaseStore*: LeaseStore
    effLeaseTtlMs*: int64
    guards*: SharedRuntimeGuards
    lockedClock*: Clock
    lockedEmitStream*: proc(ev: StreamEvent): Option[RuntimeError] {.gcsafe.}
    lockedEmitInfo*: proc(ev: InfoEvent) {.gcsafe.}
    hasAccounting*: bool
    effScope*: AccountingScope
    effAccounting*: AccountingSink
    effInterruptAt*: string
    effStaleEpoch*: int64
    traceRecords*: seq[TraceRecord]
    allInfo*: seq[InfoEvent]
    initialStateJson*: JsonNode
    step*: int
    lastCp*: Option[Checkpoint]
    runErr*: Option[RuntimeError]
    finalStatus*: RunStatus
    streamFailed*: bool
    interruptedOnce*: bool
    j03Aborted*: bool
    resolvedRunners*: seq[tuple[nodeId: NodeId, runner: NodeRunner]]
    humanWaitStarted*: JsonNode
    humanResolved*: JsonNode

  StepCtx* = ref object
    stepNodes*: seq[NodeId]
    stepInbox*: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]]
    humanOutcomes*: seq[tuple[nodeId: NodeId, outcome: NodeOutcome]]
    canInterrupt*: bool
    tasks*: seq[proc(): NodeOutcome {.gcsafe.}]
    acquiredLeases*: seq[Option[Lease]]
    stepAids*: seq[ActivationId]
    skippedReused*: seq[bool]
    stepFailed*: bool
    outcomes*: seq[NodeOutcome]
    stepDeltas*: seq[Delta]
    stepOutbound*: seq[Envelope]
    stepActivations*: seq[ActivationCheckpoint]
    stepCompletedAttempts*: seq[ActivationId]
    anySubgraphInterrupted*: bool

proc lockedNextSeq*(gRef: SharedRuntimeGuards): int64 =
  ## Alloue le prochain numéro de séquence de trace sous verrou (R35).
  acquire(gRef.lock)
  try:
    result = gRef.nextSeq
    gRef.nextSeq = gRef.nextSeq + 1
  finally:
    release(gRef.lock)

proc lockedNextStreamSeq*(gRef: SharedRuntimeGuards): int64 =
  ## Alloue le prochain numéro de séquence de flux sous verrou (C6).
  acquire(gRef.lock)
  try:
    result = gRef.nextStreamSeq
    gRef.nextStreamSeq = gRef.nextStreamSeq + 1
  finally:
    release(gRef.lock)

proc lockedSetStep*(gRef: SharedRuntimeGuards, s: int) =
  ## Fixe le step courant sous verrou (C6).
  acquire(gRef.lock)
  try:
    gRef.currentStep = s
  finally:
    release(gRef.lock)

proc lockedGetStep*(gRef: SharedRuntimeGuards): int =
  ## Lit le step courant sous verrou (C6).
  acquire(gRef.lock)
  try:
    result = gRef.currentStep
  finally:
    release(gRef.lock)

proc lockedNowMs*(gRef: SharedRuntimeGuards): int64 =
  ## Lit l'horloge injectée sous verrou (I7).
  acquire(gRef.lock)
  try:
    result = gRef.clock.nowMs()
  finally:
    release(gRef.lock)

template g*(): untyped {.dirty.} = rl.g
template cfg*(): untyped {.dirty.} = rl.cfg
template router*(): untyped {.dirty.} = rl.router
template currentState*(): untyped {.dirty.} = rl.currentState
template readyNodes*(): untyped {.dirty.} = rl.readyNodes
template completedNodes*(): untyped {.dirty.} = rl.completedNodes
template completedAttempts*(): untyped {.dirty.} = rl.completedAttempts
template unknownEffects*(): untyped {.dirty.} = rl.unknownEffects
template pendingInbox*(): untyped {.dirty.} = rl.pendingInbox
template joinCoord*(): untyped {.dirty.} = rl.joinCoord
template activeSubgraphCheckpoints*(): untyped {.dirty.} = rl.activeSubgraphCheckpoints
template startStep*(): untyped {.dirty.} = rl.startStep
template runId*(): untyped {.dirty.} = rl.runId
template exec*(): untyped {.dirty.} = rl.exec
template effLeaseStore*(): untyped {.dirty.} = rl.effLeaseStore
template effLeaseTtlMs*(): untyped {.dirty.} = rl.effLeaseTtlMs
template guards*(): untyped {.dirty.} = rl.guards
template lockedClock*(): untyped {.dirty.} = rl.lockedClock
template lockedEmitStream*(): untyped {.dirty.} = rl.lockedEmitStream
template lockedEmitInfo*(): untyped {.dirty.} = rl.lockedEmitInfo
template hasAccounting*(): untyped {.dirty.} = rl.hasAccounting
template effScope*(): untyped {.dirty.} = rl.effScope
template effAccounting*(): untyped {.dirty.} = rl.effAccounting
template effInterruptAt*(): untyped {.dirty.} = rl.effInterruptAt
template effStaleEpoch*(): untyped {.dirty.} = rl.effStaleEpoch
template traceRecords*(): untyped {.dirty.} = rl.traceRecords
template allInfo*(): untyped {.dirty.} = rl.allInfo
template initialStateJson*(): untyped {.dirty.} = rl.initialStateJson
template step*(): untyped {.dirty.} = rl.step
template lastCp*(): untyped {.dirty.} = rl.lastCp
template runErr*(): untyped {.dirty.} = rl.runErr
template finalStatus*(): untyped {.dirty.} = rl.finalStatus
template streamFailed*(): untyped {.dirty.} = rl.streamFailed
template interruptedOnce*(): untyped {.dirty.} = rl.interruptedOnce
template j03Aborted*(): untyped {.dirty.} = rl.j03Aborted
template resolvedRunners*(): untyped {.dirty.} = rl.resolvedRunners
template humanWaitStarted*(): untyped {.dirty.} = rl.humanWaitStarted
template humanResolved*(): untyped {.dirty.} = rl.humanResolved
template stepNodes*(): untyped {.dirty.} = sc.stepNodes
template stepInbox*(): untyped {.dirty.} = sc.stepInbox
template humanOutcomes*(): untyped {.dirty.} = sc.humanOutcomes
template canInterrupt*(): untyped {.dirty.} = sc.canInterrupt
template tasks*(): untyped {.dirty.} = sc.tasks
template acquiredLeases*(): untyped {.dirty.} = sc.acquiredLeases
template stepAids*(): untyped {.dirty.} = sc.stepAids
template skippedReused*(): untyped {.dirty.} = sc.skippedReused
template stepFailed*(): untyped {.dirty.} = sc.stepFailed
template outcomes*(): untyped {.dirty.} = sc.outcomes
template stepDeltas*(): untyped {.dirty.} = sc.stepDeltas
template stepOutbound*(): untyped {.dirty.} = sc.stepOutbound
template stepActivations*(): untyped {.dirty.} = sc.stepActivations
template stepCompletedAttempts*(): untyped {.dirty.} = sc.stepCompletedAttempts
template anySubgraphInterrupted*(): untyped {.dirty.} = sc.anySubgraphInterrupted

proc newRunLoop*(g: GraphDef, registry: NodeRegistry, cfg: RunConfig,
                 failed: var Option[RunResult]): RunLoop =
  ## Valide le graphe, résout les fabriques et restaure ou initialise l'état d'une exécution (V1-V8, I4, C4, C9).
  var emptyState: State
  var emptyTrace = TraceFile(
    schemaVersion: CurrentSchemaVersion,
    runId: cfg.runId,
    graphId: g.id,
    graphHash: computeGraphHash(g),
    initialState: newJNull(),
    finalState: newJNull(),
    records: @[],
    infoEvents: @[],
    status: rsFailed,
    error: none(RuntimeError),
    meta: newJNull()
  )

  # 1. Validation statique V1-V8
  let valRes = validateGraph(g, cfg.strictErrorPaths)
  if not valRes.ok:
    let firstIssue = valRes.issues[0]
    let err = makeError(
      if firstIssue.clause in ["V1", "I2/R9"]: ekVersion else: ekValidation,
      firstIssue.code,
      firstIssue.message,
      firstIssue.nodeId
    )
    emptyTrace.error = some(err)
    failed = some(RunResult(
      status: rsFailed,
      finalState: emptyState,
      trace: emptyTrace,
      lastCheckpoint: none(Checkpoint),
      error: some(err)
    ))
    result = nil
    return

  # 2. Résolution des fabriques (I4)
  var resolvedRunners: seq[tuple[nodeId: NodeId, runner: NodeRunner]] = @[]
  for n in g.nodes:
    let rOpt = lookupRunner(registry, n.factoryId)
    if rOpt.isSome:
      resolvedRunners.add((nodeId: n.id, runner: rOpt.get()))
    elif n.category == ncStart:
      resolvedRunners.add((nodeId: n.id, runner: makeDefaultStartRunner(g)))
    elif n.category == ncEnd:
      resolvedRunners.add((nodeId: n.id, runner: makeDefaultEndRunner()))
    elif n.category == ncHuman:
      resolvedRunners.add((nodeId: n.id, runner: makeDefaultEndRunner()))
    else:
      let err = makeError(ekValidation, "errMissingFactory",
        "No registered NodeRunner for factoryId '" & n.factoryId & "' on node '" & $n.id & "'", n.id)
      emptyTrace.error = some(err)
      failed = some(RunResult(
        status: rsFailed,
        finalState: emptyState,
        trace: emptyTrace,
        lastCheckpoint: none(Checkpoint),
        error: some(err)
      ))
      result = nil
      return

  # 3. Initialisation du State et du ChannelRouter
  var router = if cfg.channelRouter.isSome: cfg.channelRouter.get() else: directControlRouter()
  let routerInitErr = router.init(g)
  if routerInitErr.isSome:
    emptyTrace.error = routerInitErr
    failed = some(RunResult(
      status: rsFailed,
      finalState: emptyState,
      trace: emptyTrace,
      lastCheckpoint: none(Checkpoint),
      error: routerInitErr
    ))
    result = nil
    return

  var currentState: State
  var readyNodes: seq[NodeId] = @[]
  var completedNodes: seq[NodeId] = @[]
  var completedAttempts: seq[ActivationId] = @[]
  var unknownEffects: seq[ExternalEffectOutcome] = @[]
  var pendingInbox: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
  var joinCoord: JoinCoordinator
  var activeSubgraphCheckpoints = newJObject()
  var humanWaitStarted = newJObject()
  var humanResolved = newJObject()
  var startStep = 0
  var initialSeq = 1'i64

  if cfg.resumeFrom.isSome:
    let cp = cfg.resumeFrom.get()
    let valErr = validateResumeCheckpoint(g, cp)
    if valErr.isSome:
      emptyTrace.error = valErr
      failed = some(RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: valErr))
      result = nil
      return
    let restoreStateRes = stateFromJson(cp.state, g.slots)
    if restoreStateRes.err.isSome:
      emptyTrace.error = restoreStateRes.err
      failed = some(RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: restoreStateRes.err))
      result = nil
      return
    currentState = restoreStateRes.state
    if cp.channelStates.kind == JObject and cp.channelStates.hasKey("router"):
      let rErr = router.restore(cp.channelStates["router"])
      if rErr.isSome:
        emptyTrace.error = rErr
        failed = some(RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: rErr))
        result = nil
        return
    if cp.channelStates.hasKey("pendingInbox"):
      let strictVer = if cp.schemaVersion == "1.0": "1.0" else: ""
      let inRes = decodePendingInbox(cp.channelStates["pendingInbox"], strictVer)
      if inRes.err.isSome:
        emptyTrace.error = inRes.err
        failed = some(RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: inRes.err))
        result = nil
        return
      pendingInbox = inRes.inbox
    if not cp.meta.isNil and cp.meta.kind == JObject and cp.meta.hasKey("joinState") and cp.meta["joinState"].kind != JNull:
      let jRes = joinCoordinatorFromJson(g, cp.meta["joinState"])
      if jRes.err.isSome:
        emptyTrace.error = jRes.err
        failed = some(RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: jRes.err))
        result = nil
        return
      joinCoord = jRes.coord
    else:
      joinCoord = initJoinCoordinator(g)
    if not cp.meta.isNil and cp.meta.kind == JObject and cp.meta.hasKey("subgraphCheckpoints") and
       cp.meta["subgraphCheckpoints"].kind == JObject:
      for k, v in cp.meta["subgraphCheckpoints"].pairs:
        activeSubgraphCheckpoints[k] = cloneJson(v)
    if not cp.meta.isNil and cp.meta.kind == JObject:
      if cp.meta.hasKey("humanWaitStarted") and cp.meta["humanWaitStarted"].kind == JObject:
        for k, v in cp.meta["humanWaitStarted"].pairs:
          humanWaitStarted[k] = cloneJson(v)
      if cp.meta.hasKey("humanResolved") and cp.meta["humanResolved"].kind == JObject:
        for k, v in cp.meta["humanResolved"].pairs:
          humanResolved[k] = cloneJson(v)
    readyNodes = cp.readyNodes
    sort(readyNodes)
    completedNodes = cp.completedNodes
    completedAttempts = cp.completedAttempts
    unknownEffects = cp.unknownEffects
    startStep = cp.step
    initialSeq = if cp.nextSeq > 0: cp.nextSeq else: 1'i64
  else:
    let stRes = initState(g.slots, cfg.initialValues)
    if stRes.err.isSome:
      emptyTrace.error = stRes.err
      failed = some(RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: stRes.err))
      result = nil
      return
    currentState = stRes.state
    joinCoord = initJoinCoordinator(g)
    if not g.entryNode.isEmpty():
      readyNodes = @[g.entryNode]
    else:
      for n in g.nodes:
        if n.category == ncStart:
          readyNodes.add(n.id)
      sort(readyNodes)

  let runId = if not cfg.runId.isEmpty(): cfg.runId
              elif cfg.resumeFrom.isSome and not cfg.resumeFrom.get().runId.isEmpty(): cfg.resumeFrom.get().runId
              else: RunId("run-1")
  let exec = if not cfg.executor.runBatch.isNil: cfg.executor else: sequentialExecutor()
  let effLeaseStore = if cfg.leaseStore.isSome: cfg.leaseStore.get() else: newMemoryLeaseStore()
  let effLeaseTtlMs = if cfg.leaseTtlMs > 0: cfg.leaseTtlMs else: DefaultLeaseTtlMs
  let hasSink = (not cfg.eventSink.emit.isNil) or (not cfg.eventSink.emitStream.isNil)
  var guards = SharedRuntimeGuards(
    rng: if not cfg.rng.nextInt.isNil: cfg.rng else: defaultRng(),
    clock: if not cfg.clock.nowMs.isNil: cfg.clock else: defaultClock(),
    sink: if hasSink: cfg.eventSink else: noopEventSink(),
    nextSeq: initialSeq,
    nextStreamSeq: initialSeq,
    currentStep: startStep,
    liveInfo: @[]
  )
  initLock(guards.lock)


  let lockedClock = Clock(
    nowMs: proc(): int64 {.gcsafe.} =
      result = lockedNowMs(guards)
  )
  if not router.setClock.isNil:
    router.setClock(lockedClock)
  let lockedEmitStream = proc(ev: StreamEvent): Option[RuntimeError] {.gcsafe.} =
    if guards.sink.emitStream.isNil:
      result = none(RuntimeError)
      return
    acquire(guards.lock)
    try:
      var fixed = ev
      if fixed.seq <= 0:
        fixed.seq = guards.nextStreamSeq
        guards.nextStreamSeq = guards.nextStreamSeq + 1
      if fixed.timestampMs <= 0:
        fixed.timestampMs = guards.clock.nowMs()
      if fixed.runId.isEmpty():
        fixed.runId = runId
      result = guards.sink.emitStream(fixed)
    finally:
      release(guards.lock)

  let lockedEmitInfo = proc(ev: InfoEvent) {.gcsafe.} =
    acquire(guards.lock)
    try:
      var enriched = ev
      if enriched.seq <= 0:
        enriched.seq = guards.nextSeq
        guards.nextSeq = guards.nextSeq + 1
      if enriched.timestampMs <= 0:
        enriched.timestampMs = guards.clock.nowMs()
      enriched.meta = cloneJson(enriched.meta)
      guards.liveInfo.add(InfoEvent(
        seq: enriched.seq,
        timestampMs: enriched.timestampMs,
        nodeId: enriched.nodeId,
        interlocutorId: enriched.interlocutorId,
        kind: enriched.kind,
        text: enriched.text,
        meta: cloneJson(enriched.meta)
      ))
      if guards.sink.emitStream.isNil and not guards.sink.emit.isNil:
        guards.sink.emit(enriched)
    finally:
      release(guards.lock)

  let rawAccounting = if cfg.accountingSink.isSome: cfg.accountingSink.get() else: AccountingSink()
  let hasAccounting = cfg.accountingSink.isSome
  let effScope = if cfg.accountingScope.isSome: cfg.accountingScope.get()
                 else: AccountingScope(runId: runId, subgraphId: none(string))
  let effAccounting =
    if hasAccounting and (not cfg.skipAccountingWrap) and not guards.sink.emitStream.isNil:
      wrapAccountingWithEventSink(
        rawAccounting,
        lockedEmitStream,
        lockedClock,
        proc(): int64 {.gcsafe.} = result = lockedNextStreamSeq(guards),
        proc(): int {.gcsafe.} = result = lockedGetStep(guards),
        runId
      )
    else:
      rawAccounting
  let effInterruptAt = if cfg.interruptAt.len > 0: cfg.interruptAt else: cfg.injectFault
  let effStaleEpoch = parseStalePublishEpoch(cfg)

  var traceRecords: seq[TraceRecord] = @[]
  var allInfo: seq[InfoEvent] = @[]
  let initialStateJson = stateToJson(currentState)
  var step = startStep
  var lastCp = none(Checkpoint)
  var runErr = none(RuntimeError)
  var finalStatus = rsCompleted
  var streamFailed = false
  var interruptedOnce = false
  var j03Aborted = false
  result = RunLoop(
    g: g,
    cfg: cfg,
    router: router,
    currentState: currentState,
    readyNodes: readyNodes,
    completedNodes: completedNodes,
    completedAttempts: completedAttempts,
    unknownEffects: unknownEffects,
    pendingInbox: pendingInbox,
    joinCoord: joinCoord,
    activeSubgraphCheckpoints: activeSubgraphCheckpoints,
    startStep: startStep,
    runId: runId,
    exec: exec,
    effLeaseStore: effLeaseStore,
    effLeaseTtlMs: effLeaseTtlMs,
    guards: guards,
    lockedClock: lockedClock,
    lockedEmitStream: lockedEmitStream,
    lockedEmitInfo: lockedEmitInfo,
    hasAccounting: hasAccounting,
    effScope: effScope,
    effAccounting: effAccounting,
    effInterruptAt: effInterruptAt,
    effStaleEpoch: effStaleEpoch,
    traceRecords: traceRecords,
    allInfo: allInfo,
    initialStateJson: initialStateJson,
    step: step,
    lastCp: lastCp,
    runErr: runErr,
    finalStatus: finalStatus,
    streamFailed: streamFailed,
    interruptedOnce: interruptedOnce,
    humanWaitStarted: humanWaitStarted,
    humanResolved: humanResolved,
    j03Aborted: j03Aborted,
    resolvedRunners: resolvedRunners
  )
