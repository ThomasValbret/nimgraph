# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Moteur d'exécution par barrière de super-étape et rejeu déterministe (D1, D2, D6, I7, R2, R28, R29, R35, SPEC 5.4).
import std/[json, options, algorithm, locks, strutils]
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

  PendingDelivery = object
    nodeId: NodeId
    env: Envelope

  DirectRouterState = ref object
    graph: GraphDef
    pending: seq[PendingDelivery]

  SharedRuntimeGuards = ref object
    lock: Lock
    rng: Rng
    clock: Clock
    sink: EventSink
    nextSeq: int64
    nextStreamSeq: int64
    currentStep: int
    liveInfo: seq[InfoEvent]

proc defaultRng*(): Rng =
  ## Retourne un Rng déterministe par défaut sans dépendance OS (I7).
  var seed = 0x12345678'u64
  result = Rng(
    nextInt: proc(bound: int): int {.gcsafe.} =
      if bound <= 0:
        result = 0
      else:
        seed = seed * 6364136223846793005'u64 + 1442695040888963407'u64
        result = int((seed shr 16) mod uint64(bound)),
    nextFloat: proc(): float {.gcsafe.} =
      seed = seed * 6364136223846793005'u64 + 1442695040888963407'u64
      result = float((seed shr 11) and 0x1FFFFF'u64) / float(0x200000'u64)
  )

proc defaultClock*(): Clock =
  ## Retourne une horloge monotone déterministe sans appel OS (I7).
  var tick = 0'i64
  result = Clock(
    nowMs: proc(): int64 {.gcsafe.} =
      tick = tick + 1
      result = tick
  )

proc noopEventSink*(): EventSink =
  ## Retourne un EventSink silencieux par défaut.
  result = EventSink(
    emit: proc(ev: InfoEvent) {.gcsafe.} =
      discard ev
  )

proc sequentialExecutor*(): Executor =
  ## Exécute un lot de nœuds séquentiellement en capturant toute exception (R29).
  result = Executor(
    runBatch: proc(tasks: seq[proc(): NodeOutcome {.gcsafe.}]): seq[NodeOutcome] {.gcsafe.} =
      var outs: seq[NodeOutcome] = @[]
      for t in tasks:
        try:
          outs.add(t())
        except CatchableError as e:
          outs.add(NodeOutcome(
            err: some(makeError(ekNode, "errUnhandledNodeException", e.msg))
          ))
      result = outs
  )

when compileOption("threads"):
  type
    WorkerSlot = object
      task: proc(): NodeOutcome {.gcsafe.}
      outcome: NodeOutcome

  proc runWorkerSlot(slot: ptr WorkerSlot) {.thread.} =
    try:
      slot[].outcome = slot[].task()
    except CatchableError as e:
      slot[].outcome = NodeOutcome(
        err: some(makeError(ekNode, "errUnhandledWorkerException", e.msg))
      )

proc concurrentExecutor*(maxWorkers: int = 4): Executor =
  ## Exécute un lot de nœuds concurremment via Thread[T] sans std/threadpool (R29, R35).
  let capWorkers = if maxWorkers <= 0: 4 else: maxWorkers
  result = Executor(
    runBatch: proc(tasks: seq[proc(): NodeOutcome {.gcsafe.}]): seq[NodeOutcome] {.gcsafe.} =
      if tasks.len == 0:
        result = @[]
        return
      if tasks.len == 1:
        let seqExec = sequentialExecutor()
        result = seqExec.runBatch(tasks)
        return
      when compileOption("threads"):
        var outs = newSeq[NodeOutcome](tasks.len)
        var offset = 0
        while offset < tasks.len:
          let chunkLen = min(capWorkers, tasks.len - offset)
          var slots = newSeq[WorkerSlot](chunkLen)
          var threads = newSeq[Thread[ptr WorkerSlot]](chunkLen)
          for i in 0 ..< chunkLen:
            slots[i] = WorkerSlot(task: tasks[offset + i], outcome: NodeOutcome())
          for i in 0 ..< chunkLen:
            createThread(threads[i], runWorkerSlot, addr slots[i])
          for i in 0 ..< chunkLen:
            joinThread(threads[i])
          for i in 0 ..< chunkLen:
            outs[offset + i] = slots[i].outcome
          offset = offset + chunkLen
        result = outs
      else:
        discard capWorkers
        let seqExec = sequentialExecutor()
        result = seqExec.runBatch(tasks)
  )

proc cloneNodeDef(n: NodeDef): NodeDef =
  result = NodeDef(
    id: n.id,
    category: n.category,
    factoryId: n.factoryId,
    roleId: n.roleId,
    toolName: n.toolName,
    interlocutorId: n.interlocutorId,
    reads: n.reads,
    writes: n.writes,
    config: cloneJson(n.config),
    payloadContract: n.payloadContract,
    meta: cloneJson(n.meta)
  )

proc cloneEnvelope(e: Envelope): Envelope =
  result = Envelope(
    schemaVersion: e.schemaVersion,
    id: e.id,
    kind: e.kind,
    channelId: e.channelId,
    fromNode: e.fromNode,
    toNode: e.toNode,
    step: e.step,
    payload: cloneJson(e.payload),
    interlocutorId: e.interlocutorId,
    meta: cloneJson(e.meta)
  )

proc directControlRouter*(): ChannelRouter =
  ## Routeur autonome minimal (csDirect et csBroadcast) pour le noyau sans src/channels/ (I3).
  var st = DirectRouterState(pending: @[])
  result = ChannelRouter(
    init: proc(g: GraphDef): Option[RuntimeError] {.gcsafe.} =
      for c in g.channels:
        if not (c.semantics in {csDirect, csBroadcast}):
          result = some(makeError(ekChannel, "errUnsupportedChannelSemanticsInStandaloneCore",
            "Standalone core router supports csDirect/csBroadcast only; inject src/channels for " & $c.semantics))
          return
      st.graph = g
      st.pending = @[]
      result = none(RuntimeError),
    admit: proc(env: Envelope): ChannelAdmitResult {.gcsafe.} =
      if env.id.len == 0 or env.fromNode.isEmpty():
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errInvalidEnvelopeIdentity", "Envelope requires non-empty id and fromNode", env.fromNode, env.step)))
        return
      if env.kind == mkInfo:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekContract,
          "errInfoEnvelopeForbidden", "mkInfo cannot be admitted on a channel (SPEC 5.4)", env.fromNode, env.step)))
        return
      if env.schemaVersion.len > 0 and not isSupportedSchemaVersion(env.schemaVersion):
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekVersion,
          "errUnsupportedSchemaVersion", "Envelope schemaVersion must be '1.0' or '1.1'", env.fromNode, env.step)))
        return
      if env.payload.isNil:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekContract,
          "errNilEnvelopePayload", "Envelope payload cannot be nil", env.fromNode, env.step)))
        return
      if env.payload.kind == JObject and env.payload.hasKey("schemaVersion"):
        if env.payload["schemaVersion"].kind != JString or
           not isSupportedSchemaVersion(env.payload["schemaVersion"].getStr()):
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekVersion,
            "errInvalidPayloadSchemaVersion", "Envelope payload schemaVersion must be '1.0' or '1.1'", env.fromNode, env.step)))
          return
      let chOpt = st.graph.findChannel(env.channelId)
      if chOpt.isNone:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errUnknownChannel", "Channel '" & $env.channelId & "' does not exist", env.fromNode, env.step)))
        return
      let ch = chOpt.get()
      if not (env.kind in effectiveAllowedKinds(ch)):
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errDisallowedMessageKind", "MessageKind not allowed on channel '" & $env.channelId & "'", env.fromNode, env.step)))
        return
      var matchingEdges: seq[EdgeDef] = @[]
      for e in st.graph.outgoingEdges(env.fromNode):
        if e.channelId == env.channelId and e.kind == env.kind:
          if env.toNode.isNone or e.toNode == env.toNode.get():
            matchingEdges.add(e)
      if matchingEdges.len == 0:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errUndeclaredRoute", "No matching declared edge for envelope", env.fromNode, env.step)))
        return
      let contractErr = validateEdgesPayload(matchingEdges, env)
      if contractErr.isSome:
        result = ChannelAdmitResult(ok: false, error: contractErr)
        return
      if ch.semantics == csDirect:
        if matchingEdges.len > 1:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
            "errAmbiguousDirectTarget", "csDirect requires unambiguous target", env.fromNode, env.step)))
          return
        if ch.capacity > 0:
          var countCh = 0
          for p in st.pending:
            if p.env.channelId == env.channelId:
              countCh = countCh + 1
          if countCh >= ch.capacity:
            result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
              "errChannelFull", "Channel capacity exceeded", env.fromNode, env.step)))
            return
        var cloned = cloneEnvelope(env)
        cloned.toNode = some(matchingEdges[0].toNode)
        st.pending.add(PendingDelivery(nodeId: matchingEdges[0].toNode, env: cloned))
      else:
        if ch.capacity > 0:
          for edge in matchingEdges:
            var countForSub = 0
            for p in st.pending:
              if p.env.channelId == env.channelId and p.nodeId == edge.toNode:
                countForSub = countForSub + 1
            var addForSub = 0
            for e2 in matchingEdges:
              if e2.toNode == edge.toNode:
                addForSub = addForSub + 1
            if countForSub + addForSub > ch.capacity:
              result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
                "errChannelFull", "csBroadcast subscriber '" & $edge.toNode &
                "' capacity (" & $ch.capacity & ") exceeded on channel '" & $ch.id & "'",
                env.fromNode, env.step)))
              return
        for edge in matchingEdges:
          var cloned = cloneEnvelope(env)
          cloned.toNode = some(edge.toNode)
          st.pending.add(PendingDelivery(nodeId: edge.toNode, env: cloned))
      result = ChannelAdmitResult(ok: true, error: none(RuntimeError)),
    deliver: proc(step: int): ChannelDeliverResult {.gcsafe.} =
      discard step
      var byNode: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
      var nodeOrder: seq[NodeId] = @[]
      for p in st.pending:
        if not (p.nodeId in nodeOrder):
          nodeOrder.add(p.nodeId)
      sort(nodeOrder)
      for nid in nodeOrder:
        var envs: seq[Envelope] = @[]
        for p in st.pending:
          if p.nodeId == nid:
            envs.add(p.env)
        byNode.add((nodeId: nid, envelopes: envs))
      st.pending = @[]
      result = ChannelDeliverResult(deliveries: byNode, error: none(RuntimeError)),
    hasPending: proc(): bool {.gcsafe.} =
      result = st.pending.len > 0,
    snapshot: proc(): JsonNode {.gcsafe.} =
      var arr = newJArray()
      for p in st.pending:
        var item = newJObject()
        item["envelope"] = envelopeToJson(p.env)
        item["nodeId"] = p.nodeId.toJson()
        arr.add(canonicalJson(item))
      var obj = newJObject()
      obj["pending"] = arr
      obj["schemaVersion"] = %CurrentSchemaVersion
      result = canonicalJson(obj),
    restore: proc(snap: JsonNode): Option[RuntimeError] {.gcsafe.} =
      let verIssue = checkSchemaVersion(snap)
      if verIssue.isSome:
        let iss = verIssue.get()
        result = some(makeError(ekVersion, iss.code, iss.message))
        return
      if not snap.hasKey("pending") or snap["pending"].kind != JArray:
        result = some(makeError(ekValidation, "errMalformedRouterSnapshot", "Direct router snapshot missing pending"))
        return
      var restored: seq[PendingDelivery] = @[]
      for item in snap["pending"].items:
        if item.kind != JObject or not item.hasKey("nodeId") or item["nodeId"].kind != JString or
           not item.hasKey("envelope"):
          result = some(makeError(ekValidation, "errMalformedRouterSnapshot", "Invalid pending entry"))
          return
        let envRes = envelopeFromJson(item["envelope"])
        if envRes.issue.isSome:
          let iss = envRes.issue.get()
          result = some(makeError(ekVersion, iss.code, iss.message))
          return
        restored.add(PendingDelivery(nodeId: NodeId(item["nodeId"].getStr()), env: envRes.env))
      st.pending = restored
      result = none(RuntimeError)
  )

proc lookupRunner(registry: NodeRegistry, factoryId: string): Option[NodeRunner] =
  for entry in registry:
    if entry.factoryId == factoryId:
      result = some(entry.runner)
      return
  result = none(NodeRunner)

proc makeDefaultStartRunner(g: GraphDef): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      var outEnvs: seq[Envelope] = @[]
      var idx = 0
      for edge in g.outgoingEdges(ctx.node.id):
        if edge.kind != mkError and not edge.isErrorEdge:
          outEnvs.add(Envelope(
            schemaVersion: CurrentSchemaVersion,
            id: "start-" & $ctx.step & "-" & $edge.id & "-" & $idx,
            kind: edge.kind,
            channelId: edge.channelId,
            fromNode: ctx.node.id,
            toNode: some(edge.toNode),
            step: ctx.step,
            payload: newJObject(),
            interlocutorId: ctx.node.interlocutorId,
            meta: newJNull()
          ))
          idx = idx + 1
      result = NodeOutcome(outbound: outEnvs)
  )

proc makeDefaultEndRunner(): NodeRunner =
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      discard ctx
      result = NodeOutcome()
  )

proc findInboxFor(inboxList: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]],
                  nid: NodeId): seq[Envelope] =
  for item in inboxList:
    if item.nodeId == nid:
      var cloned: seq[Envelope] = @[]
      for e in item.envelopes:
        cloned.add(cloneEnvelope(e))
      result = cloned
      return
  result = @[]

proc makeStagedOutcomeTask(staged: StagedNodeOutcome): proc(): NodeOutcome {.gcsafe.} =
  result = proc(): NodeOutcome {.gcsafe.} =
    result = NodeOutcome(
      deltas: staged.deltas,
      outbound: staged.outbound,
      info: staged.info,
      err: none(RuntimeError)
    )

proc findResumedStagedOutcome(cpOpt: Option[Checkpoint], nid: NodeId,
                              aid: ActivationId): Option[StagedNodeOutcome] =
  if cpOpt.isNone:
    result = none(StagedNodeOutcome)
    return
  let cp = cpOpt.get()
  let exact = findCompletedActivation(cp, aid)
  if exact.isSome and exact.get().stagedOutcome.isSome:
    result = exact.get().stagedOutcome
    return
  for ac in cp.activations:
    if ac.activationId.nodeId == nid and ac.activationId.branch == aid.branch and
       ac.activationId.attempt == aid.attempt and ac.state == askCompleted and
       ac.stagedOutcome.isSome:
      result = ac.stagedOutcome
      return
  result = none(StagedNodeOutcome)

proc barrierCountsFromSnapshot(g: GraphDef, snap: JsonNode): seq[tuple[channelId: ChannelId, targetNode: NodeId, received: int, expected: int]] =
  var res: seq[tuple[channelId: ChannelId, targetNode: NodeId, received: int, expected: int]] = @[]
  if snap.isNil or snap.kind != JObject or not snap.hasKey("buckets") or snap["buckets"].kind != JArray:
    result = res
    return
  for ch in g.channels:
    if ch.semantics != csBarrier: continue
    var expCount = 0
    var tgt = NodeId("")
    for e in g.edges:
      if e.channelId == ch.id and e.kind != mkError and not e.isErrorEdge:
        expCount = expCount + 1
        if tgt.isEmpty(): tgt = e.toNode
    var recCount = 0
    for b in snap["buckets"].items:
      if b.kind == JObject and b.hasKey("channelId") and b["channelId"].kind == JString and
         b["channelId"].getStr() == $ch.id and b.hasKey("barrierReceived") and
         b["barrierReceived"].kind == JArray:
        recCount = b["barrierReceived"].len
        break
    res.add((channelId: ch.id, targetNode: tgt, received: recCount, expected: expCount))
  result = res

proc mixSeed64(x: uint64): uint64 =
  var z = x + 0x9e3779b97f4a7c15'u64
  z = (z xor (z shr 30)) * 0xbf58476d1ce4e5b9'u64
  z = (z xor (z shr 27)) * 0x94d049bb133111eb'u64
  result = z xor (z shr 31)

proc makeDeterministicNodeRng(seed: uint64): Rng =
  var s = if seed == 0'u64: 0x9e3779b97f4a7c15'u64 else: seed
  result = Rng(
    nextInt: proc(bound: int): int {.gcsafe.} =
      if bound <= 0:
        result = 0
      else:
        s = s + 0x9e3779b97f4a7c15'u64
        let z = mixSeed64(s)
        result = int(z mod uint64(bound)),
    nextFloat: proc(): float {.gcsafe.} =
      s = s + 0x9e3779b97f4a7c15'u64
      let z = mixSeed64(s)
      result = float((z shr 11) and 0x1FFFFFFFFFFFFF'u64) / float(0x20000000000000'u64)
  )

proc deriveNodeRng(baseRng: Rng, step: int, nid: NodeId): Rng =
  let hi = uint64(baseRng.nextInt(0x3FFFFFFF))
  let lo = uint64(baseRng.nextInt(0x3FFFFFFF))
  var nidHash = 14695981039346656037'u64
  for ch in $nid:
    nidHash = (nidHash xor uint64(ord(ch))) * 1099511628211'u64
  let nodeSeed = mixSeed64((hi shl 30) xor lo xor (uint64(step) * 0x9e3779b97f4a7c15'u64) xor nidHash)
  result = makeDeterministicNodeRng(nodeSeed)

proc makeNodeTask(runner: NodeRunner, ctx: NodeContext): proc(): NodeOutcome {.gcsafe.} =
  result = proc(): NodeOutcome {.gcsafe.} =
    try:
      result = runner.run(ctx)
    except CatchableError as e:
      result = NodeOutcome(
        err: some(makeError(ekNode, "errUnhandledNodeException", e.msg, ctx.node.id, ctx.step))
      )

proc makePrebuiltTask(outcome: NodeOutcome): proc(): NodeOutcome {.gcsafe.} =
  result = proc(): NodeOutcome {.gcsafe.} =
    result = outcome

proc makeLeaseDeniedTask(err: RuntimeError): proc(): NodeOutcome {.gcsafe.} =
  result = proc(): NodeOutcome {.gcsafe.} =
    result = NodeOutcome(err: some(err))

proc fixJoinJsonArrays(j: JsonNode): JsonNode =
  result = canonicalJson(j)
  if result.kind == JObject:
    if result.hasKey("cancelledNodes") and result["cancelledNodes"].kind == JNull:
      result["cancelledNodes"] = newJArray()
    if result.hasKey("trackers") and result["trackers"].kind == JArray:
      for i in 0 ..< result["trackers"].len:
        let tr = result["trackers"][i]
        if tr.kind == JObject:
          if tr.hasKey("cancelledNodes") and tr["cancelledNodes"].kind == JNull:
            tr["cancelledNodes"] = newJArray()
          if tr.hasKey("winnerBranches") and tr["winnerBranches"].kind == JNull:
            tr["winnerBranches"] = newJArray()

proc buildCheckpointMeta(coord: JoinCoordinator, subCps: JsonNode): JsonNode =
  var obj = newJObject()
  if coord.trackers.len > 0:
    obj["joinState"] = fixJoinJsonArrays(joinCoordinatorToJson(coord))
  if not subCps.isNil and subCps.kind == JObject and subCps.len > 0:
    obj["subgraphCheckpoints"] = canonicalJson(subCps)
  result = if obj.len > 0: canonicalJson(obj) else: newJNull()

proc hasAnyWaitQueue(snap: JsonNode): bool =
  if snap.isNil or snap.kind != JObject or not snap.hasKey("buckets") or snap["buckets"].kind != JArray:
    result = false
    return
  for b in snap["buckets"].items:
    if b.kind == JObject and b.hasKey("waitQueue") and b["waitQueue"].kind == JArray and b["waitQueue"].len > 0:
      result = true
      return
  result = false

proc hasCompletedEndNode(g: GraphDef, completedNodes: seq[NodeId]): bool =
  for nid in completedNodes:
    let nOpt = g.findNode(nid)
    if nOpt.isSome and nOpt.get().category == ncEnd:
      result = true
      return
  result = false

proc parseStalePublishEpoch(cfg: RunConfig): int64 =
  if cfg.injectedStaleEpoch > 0'i64:
    result = cfg.injectedStaleEpoch
    return
  const prefix = "stale_publish:epoch="
  if cfg.injectFault.startsWith(prefix):
    let tail = cfg.injectFault[prefix.len .. ^1].strip()
    if tail.len > 0:
      try:
        let v = parseBiggestInt(tail)
        if v > 0'i64:
          result = v
          return
      except ValueError:
        discard
  result = 0'i64

proc runGraph*(g: GraphDef, registry: NodeRegistry,
               cfg: RunConfig = RunConfig()): RunResult =
  ## Exécute un GraphDef par super-étapes déterministes avec barrière de commit (D1, D2, D6, R29, R35).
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
    result = RunResult(
      status: rsFailed,
      finalState: emptyState,
      trace: emptyTrace,
      lastCheckpoint: none(Checkpoint),
      error: some(err)
    )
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
      result = RunResult(
        status: rsFailed,
        finalState: emptyState,
        trace: emptyTrace,
        lastCheckpoint: none(Checkpoint),
        error: some(err)
      )
      return

  # 3. Initialisation du State et du ChannelRouter
  var router = if cfg.channelRouter.isSome: cfg.channelRouter.get() else: directControlRouter()
  let routerInitErr = router.init(g)
  if routerInitErr.isSome:
    emptyTrace.error = routerInitErr
    result = RunResult(
      status: rsFailed,
      finalState: emptyState,
      trace: emptyTrace,
      lastCheckpoint: none(Checkpoint),
      error: routerInitErr
    )
    return

  var currentState: State
  var readyNodes: seq[NodeId] = @[]
  var completedNodes: seq[NodeId] = @[]
  var completedAttempts: seq[ActivationId] = @[]
  var unknownEffects: seq[ExternalEffectOutcome] = @[]
  var pendingInbox: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
  var joinCoord: JoinCoordinator
  var activeSubgraphCheckpoints = newJObject()
  var startStep = 0
  var initialSeq = 1'i64

  if cfg.resumeFrom.isSome:
    let cp = cfg.resumeFrom.get()
    let valErr = validateResumeCheckpoint(g, cp)
    if valErr.isSome:
      emptyTrace.error = valErr
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: valErr)
      return
    let restoreStateRes = stateFromJson(cp.state, g.slots)
    if restoreStateRes.err.isSome:
      emptyTrace.error = restoreStateRes.err
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: restoreStateRes.err)
      return
    currentState = restoreStateRes.state
    if cp.channelStates.kind == JObject and cp.channelStates.hasKey("router"):
      let rErr = router.restore(cp.channelStates["router"])
      if rErr.isSome:
        emptyTrace.error = rErr
        result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: rErr)
        return
    if cp.channelStates.hasKey("pendingInbox"):
      let strictVer = if cp.schemaVersion == "1.0": "1.0" else: ""
      let inRes = decodePendingInbox(cp.channelStates["pendingInbox"], strictVer)
      if inRes.err.isSome:
        emptyTrace.error = inRes.err
        result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: inRes.err)
        return
      pendingInbox = inRes.inbox
    if not cp.meta.isNil and cp.meta.kind == JObject and cp.meta.hasKey("joinState") and cp.meta["joinState"].kind != JNull:
      let jRes = joinCoordinatorFromJson(g, cp.meta["joinState"])
      if jRes.err.isSome:
        emptyTrace.error = jRes.err
        result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: jRes.err)
        return
      joinCoord = jRes.coord
    else:
      joinCoord = initJoinCoordinator(g)
    if not cp.meta.isNil and cp.meta.kind == JObject and cp.meta.hasKey("subgraphCheckpoints") and
       cp.meta["subgraphCheckpoints"].kind == JObject:
      for k, v in cp.meta["subgraphCheckpoints"].pairs:
        activeSubgraphCheckpoints[k] = cloneJson(v)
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
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: stRes.err)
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
  defer: deinitLock(guards.lock)

  proc lockedNextSeq(gRef: SharedRuntimeGuards): int64 =
    acquire(gRef.lock)
    try:
      result = gRef.nextSeq
      gRef.nextSeq = gRef.nextSeq + 1
    finally:
      release(gRef.lock)

  proc lockedNextStreamSeq(gRef: SharedRuntimeGuards): int64 =
    acquire(gRef.lock)
    try:
      result = gRef.nextStreamSeq
      gRef.nextStreamSeq = gRef.nextStreamSeq + 1
    finally:
      release(gRef.lock)

  proc lockedSetStep(gRef: SharedRuntimeGuards, s: int) =
    acquire(gRef.lock)
    try:
      gRef.currentStep = s
    finally:
      release(gRef.lock)

  proc lockedGetStep(gRef: SharedRuntimeGuards): int =
    acquire(gRef.lock)
    try:
      result = gRef.currentStep
    finally:
      release(gRef.lock)

  proc lockedNowMs(gRef: SharedRuntimeGuards): int64 =
    acquire(gRef.lock)
    try:
      result = gRef.clock.nowMs()
    finally:
      release(gRef.lock)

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

  proc emitStreamKind(stepVal: int, kind: StreamEventKind, nid: NodeId,
                      status: string = "", payload: JsonNode = nil): bool =
    if guards.sink.emitStream.isNil:
      result = true
      return
    var sErr: Option[RuntimeError]
    acquire(guards.lock)
    try:
      let s = guards.nextStreamSeq
      guards.nextStreamSeq = guards.nextStreamSeq + 1
      let ts = guards.clock.nowMs()
      sErr = guards.sink.emitStream(makeStreamEvent(kind, runId, s, ts, stepVal, nid, status, payload))
    finally:
      release(guards.lock)
    if sErr.isSome:
      runErr = sErr
      finalStatus = rsFailed
      streamFailed = true
      result = false
    else:
      result = true

  proc mapTraceToStreamKind(k: TraceEventKind): tuple[sk: StreamEventKind, status: string] =
    case k
    of teRunStart: result = (sekRunStart, "running")
    of teStepStart: result = (sekStepStart, "running")
    of teNodeStart: result = (sekActivationStart, "started")
    of teNodeFinish: result = (sekActivationEnd, "ok")
    of teDeltaApplied: result = (sekDeltaApplied, "applied")
    of teEnvelopeSent: result = (sekEnvelopeSent, "sent")
    of teEnvelopeDelivered: result = (sekEnvelopeDelivered, "delivered")
    of teInfo: result = (sekInfo, "info")
    of teError: result = (sekError, "error")
    of teCheckpoint: result = (sekCheckpoint, "saved")
    of teRunEnd: result = (sekRunEnd, $finalStatus)

  proc addTrace(stepVal: int, kind: TraceEventKind, nid: NodeId,
                details: JsonNode = newJNull(),
                streamPayload: JsonNode = nil,
                streamStatus: string = ""): bool =
    let mapped = mapTraceToStreamKind(kind)
    let stStr = if streamStatus.len > 0: streamStatus else: mapped.status
    let sPayload = if not streamPayload.isNil: streamPayload else: details
    if not emitStreamKind(stepVal, mapped.sk, nid, stStr, sPayload):
      result = false
      return
    let s = lockedNextSeq(guards)
    let ts = lockedNowMs(guards)
    traceRecords.add(TraceRecord(
      seq: s,
      step: stepVal,
      timestampMs: ts,
      kind: kind,
      nodeId: nid,
      details: canonicalJson(details)
    ))
    result = true

  proc emitAndRecordInfo(stepVal: int, ev: InfoEvent): bool =
    var enriched = ev
    if enriched.seq <= 0:
      enriched.seq = lockedNextSeq(guards)
    if enriched.timestampMs <= 0:
      enriched.timestampMs = lockedNowMs(guards)
    enriched.meta = cloneJson(enriched.meta)
    if enriched.kind == "usage":
      if not emitStreamKind(stepVal, sekLlmCall, enriched.nodeId, "ok", enriched.meta):
        result = false
        return
    elif enriched.kind == "tool":
      let verdict = if not enriched.meta.isNil and enriched.meta.kind == JObject and
                       enriched.meta.hasKey("verdict") and enriched.meta["verdict"].kind == JString:
                      enriched.meta["verdict"].getStr()
                    else: "ok"
      if not emitStreamKind(stepVal, sekToolCall, enriched.nodeId, verdict, enriched.meta):
        result = false
        return
    if not emitStreamKind(stepVal, sekInfo, enriched.nodeId, enriched.kind, infoEventToJson(enriched)):
      result = false
      return
    if guards.sink.emitStream.isNil and not guards.sink.emit.isNil:
      acquire(guards.lock)
      try:
        guards.sink.emit(enriched)
      finally:
        release(guards.lock)
    allInfo.add(enriched)
    let s = enriched.seq
    let ts = enriched.timestampMs
    traceRecords.add(TraceRecord(
      seq: s,
      step: stepVal,
      timestampMs: ts,
      kind: teInfo,
      nodeId: enriched.nodeId,
      details: infoEventToJson(enriched)
    ))
    result = true

  proc emitBarrierUpdates(stepVal: int, beforeSnap, afterSnap: JsonNode): bool =
    if guards.sink.emitStream.isNil:
      result = true
      return
    let bCounts = barrierCountsFromSnapshot(g, beforeSnap)
    let aCounts = barrierCountsFromSnapshot(g, afterSnap)
    for idx in 0 ..< bCounts.len:
      let bc = bCounts[idx]
      let ac = if idx < aCounts.len: aCounts[idx] else: bc
      var decision = ""
      if bc.received > 0 and ac.received == 0:
        decision = "released"
      elif ac.received > 0:
        decision = "waiting"
      if decision.len > 0:
        let bPayload = canonicalJson(%*{
          "channelId": $bc.channelId,
          "decision": decision,
          "expectedCount": bc.expected,
          "receivedCount": (if decision == "released": bc.received else: ac.received)
        })
        if not emitStreamKind(stepVal, sekBarrierDecision, bc.targetNode, decision, bPayload):
          result = false
          return
    result = true

  proc emitJoinResolution(stepVal: int, res: JoinResolutionResult,
                          failOnFailedMerge: bool = true): bool =
    for cr in res.cancelReceipts:
      let cPayload = canonicalJson(%*{
        "branchNode": $cr.branchNode,
        "channelId": $cr.channelId,
        "decision": "cancelled",
        "reason": cr.reason
      })
      if not emitStreamKind(stepVal, sekBarrierDecision, cr.mergeNode, "cancelled", cPayload):
        result = false
        return
    for lr in res.lateRejections:
      let lrErr = lr.error
      if not addTrace(stepVal, teError, lr.fromNode, runtimeErrorToJson(lrErr),
                      runtimeErrorToJson(lrErr), "rejected"):
        result = false
        return
      if not emitAndRecordInfo(stepVal, InfoEvent(
        nodeId: lr.fromNode,
        kind: "error",
        text: lrErr.message,
        meta: runtimeErrorToJson(lrErr)
      )):
        result = false
        return
    if failOnFailedMerge and res.failedMerges.len > 0:
      for fm in res.failedMerges:
        discard addTrace(stepVal, teError, fm.nodeId, runtimeErrorToJson(fm.error))
        discard emitAndRecordInfo(stepVal, InfoEvent(
          nodeId: fm.nodeId,
          kind: "error",
          text: fm.error.message,
          meta: runtimeErrorToJson(fm.error)
        ))
      result = false
      return
    result = true

  proc deliverAndAdvance(stepVal: int): bool =
    let beforeSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    let deliv = router.deliver(stepVal)
    if deliv.error.isSome:
      let dErr = deliv.error.get()
      let errEdges = if not dErr.nodeId.isEmpty(): g.errorEdgesFrom(dErr.nodeId) else: @[]
      if errEdges.len == 0:
        discard addTrace(stepVal, teError, dErr.nodeId, runtimeErrorToJson(dErr))
        discard emitAndRecordInfo(stepVal, InfoEvent(
          nodeId: dErr.nodeId,
          kind: "error",
          text: dErr.message,
          meta: runtimeErrorToJson(dErr)
        ))
        runErr = some(dErr)
        finalStatus = rsFailed
        result = false
        return
      if not addTrace(stepVal, teError, dErr.nodeId, runtimeErrorToJson(dErr)):
        result = false
        return
      var errIdx = 0
      for ee in errEdges:
        let errEnv = Envelope(
          schemaVersion: CurrentSchemaVersion,
          id: "deliv-err-" & $stepVal & "-" & $dErr.nodeId & "-" & $ee.id & "-" & $errIdx,
          kind: mkError,
          channelId: ee.channelId,
          fromNode: dErr.nodeId,
          toNode: some(ee.toNode),
          step: stepVal,
          payload: runtimeErrorToJson(dErr),
          meta: newJNull()
        )
        let adm = router.admit(errEnv)
        if not adm.ok:
          runErr = adm.error
          finalStatus = rsFailed
          result = false
          return
        if not addTrace(stepVal, teEnvelopeSent, dErr.nodeId, envelopeToJson(errEnv)):
          result = false
          return
        errIdx = errIdx + 1
      pendingInbox = @[]
      readyNodes = @[]
      step = step + 1
      result = true
      return
    let afterSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    if not emitBarrierUpdates(stepVal, beforeSnap, afterSnap):
      result = false
      return
    let joinStep = joinCoord.onDeliveries(deliv.deliveries, stepVal)
    let afterRes = joinCoord.resolveAfterStep(stepVal)
    if not emitJoinResolution(stepVal, joinStep.resolution, failOnFailedMerge = true):
      if not streamFailed and joinStep.resolution.failedMerges.len > 0:
        runErr = some(joinStep.resolution.failedMerges[0].error)
        finalStatus = rsFailed
      result = false
      return
    if not emitJoinResolution(stepVal, afterRes, failOnFailedMerge = true):
      if not streamFailed and afterRes.failedMerges.len > 0:
        runErr = some(afterRes.failedMerges[0].error)
        finalStatus = rsFailed
      result = false
      return
    var deliveriesToDispatch = joinStep.filteredDeliveries
    for rm in afterRes.readyMerges:
      var found = false
      for item in deliveriesToDispatch:
        if item.nodeId == rm.nodeId:
          found = true
          break
      if not found:
        deliveriesToDispatch.add((nodeId: rm.nodeId, envelopes: rm.envelopes))
    var nextReady: seq[NodeId] = @[]
    for item in deliveriesToDispatch:
      if item.envelopes.len > 0:
        if g.findNode(item.nodeId).isNone:
          let dErr = makeError(ekChannel, "errUnknownDeliveryNode",
            "Channel router delivered to unknown node '" & $item.nodeId & "'", item.nodeId, stepVal)
          discard addTrace(stepVal, teError, item.nodeId, runtimeErrorToJson(dErr))
          runErr = some(dErr)
          finalStatus = rsFailed
          result = false
          return
        if not (item.nodeId in nextReady):
          nextReady.add(item.nodeId)
        for e in item.envelopes:
          if not addTrace(stepVal, teEnvelopeDelivered, item.nodeId, envelopeToJson(e)):
            result = false
            return
    sort(nextReady)
    pendingInbox = deliveriesToDispatch
    readyNodes = nextReady
    step = step + 1
    result = true

  if addTrace(startStep, teRunStart, NodeId(""), %*{"runId": $runId, "graphId": g.id}):
    if cfg.resumeFrom.isSome:
      let cp = cfg.resumeFrom.get()
      let hasRouterPending = not router.hasPending.isNil and router.hasPending()
      if isTerminalCheckpoint(cp) and not hasRouterPending:
        lastCp = some(cp)
        if cp.status == rsFailed:
          let tErr = makeError(ekContract, "errResumeTerminalFailedCheckpoint",
            "Cannot resume terminal failed checkpoint", step = cp.step)
          discard addTrace(startStep, teError, NodeId(""), runtimeErrorToJson(tErr))
          runErr = some(tErr)
          finalStatus = rsFailed
        else:
          finalStatus = rsCompleted
        j03Aborted = true
      else:
        let unkList = findUnknownEffects(cp)
        if unkList.len > 0:
          var routedAnyErr = false
          for eff in unkList:
            let uErr = makeUnknownEffectError(eff, startStep)
            if not addTrace(startStep, teError, eff.activationId.nodeId, runtimeErrorToJson(uErr)):
              j03Aborted = true
              break
            if not emitAndRecordInfo(startStep, InfoEvent(
              nodeId: eff.activationId.nodeId,
              kind: "error",
              text: uErr.message,
              meta: runtimeErrorToJson(uErr)
            )):
              j03Aborted = true
              break
            let errEdges = g.errorEdgesFrom(eff.activationId.nodeId)
            if errEdges.len == 0:
              runErr = some(uErr)
              finalStatus = rsFailed
              j03Aborted = true
              break
            var errIdx = 0
            for ee in errEdges:
              let errEnv = Envelope(
                schemaVersion: CurrentSchemaVersion,
                id: "j03-err-" & $startStep & "-" & $eff.activationId.nodeId & "-" & $ee.id & "-" & $errIdx,
                kind: mkError,
                channelId: ee.channelId,
                fromNode: eff.activationId.nodeId,
                toNode: some(ee.toNode),
                step: startStep,
                payload: runtimeErrorToJson(uErr),
                meta: newJNull()
              )
              let adm = router.admit(errEnv)
              if not adm.ok:
                runErr = adm.error
                finalStatus = rsFailed
                j03Aborted = true
                break
              if not addTrace(startStep, teEnvelopeSent, eff.activationId.nodeId, envelopeToJson(errEnv)):
                j03Aborted = true
                break
              errIdx = errIdx + 1
            if j03Aborted:
              break
            var filteredReady: seq[NodeId] = @[]
            for rn in readyNodes:
              if rn != eff.activationId.nodeId:
                filteredReady.add(rn)
            readyNodes = filteredReady
            routedAnyErr = true
          if not j03Aborted and not streamFailed and routedAnyErr and readyNodes.len == 0 and
             not router.hasPending.isNil and router.hasPending():
            if not deliverAndAdvance(startStep):
              j03Aborted = true
        if not j03Aborted and not streamFailed and readyNodes.len == 0 and
           not router.hasPending.isNil and router.hasPending():
          if not deliverAndAdvance(step):
            j03Aborted = true

  proc hasPendingWork(): bool =
    result = (not router.hasPending.isNil and router.hasPending()) or joinCoord.hasUnresolvedJoin()

  while not streamFailed and not j03Aborted and (readyNodes.len > 0 or hasPendingWork()) and step < g.maxSteps:
    var activeReady: seq[NodeId] = @[]
    for nid in readyNodes:
      if not joinCoord.isNodeCancelled(nid):
        activeReady.add(nid)
    readyNodes = activeReady
    sort(readyNodes)
    lockedSetStep(guards, step)
    if readyNodes.len == 0:
      if not hasPendingWork():
        break
      if not addTrace(step, teStepStart, NodeId(""), %*{"readyCount": 0}):
        break
      let beforeSnap = if not router.snapshot.isNil: toCanonicalJsonString(router.snapshot()) else: ""
      let beforeJoin = toCanonicalJsonString(joinCoordinatorToJson(joinCoord))
      let curStepForEvent = step
      if not deliverAndAdvance(step):
        break
      let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
      let afterSnap = toCanonicalJsonString(rSnap)
      let afterJoin = toCanonicalJsonString(joinCoordinatorToJson(joinCoord))
      if readyNodes.len == 0 and hasPendingWork() and (not hasAnyWaitQueue(rSnap)) and
         beforeSnap == afterSnap and beforeJoin == afterJoin:
        if hasCompletedEndNode(g, completedNodes):
          let cpDone = buildStepCheckpoint(
            g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
            currentState, readyNodes, completedNodes, pendingInbox, rSnap,
            @[], completedAttempts, unknownEffects, rsCompleted,
            meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
          )
          lastCp = some(cpDone)
          if not emitStreamKind(curStepForEvent, sekStepEnd, NodeId(""), "completed", %*{"step": curStepForEvent}):
            break
          break
        let dErr = makeError(ekChannel, "errDeadlockUnresolvedJoin",
          "Execution stalled with unresolved join or pending barrier", step = curStepForEvent)
        discard addTrace(curStepForEvent, teError, NodeId(""), runtimeErrorToJson(dErr))
        discard emitAndRecordInfo(curStepForEvent, InfoEvent(
          kind: "error",
          text: dErr.message,
          meta: runtimeErrorToJson(dErr)
        ))
        runErr = some(dErr)
        finalStatus = rsFailed
        break
      let cpStatus = if readyNodes.len > 0 or hasPendingWork(): rsRunning else: rsCompleted
      let cp = buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, readyNodes, completedNodes, pendingInbox, rSnap,
        @[], completedAttempts, unknownEffects, cpStatus,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
      )
      lastCp = some(cp)
      if cfg.checkpointInterval > 0 and (step mod cfg.checkpointInterval == 0):
        if not addTrace(step, teCheckpoint, NodeId(""), %*{"step": step}):
          break
      if not emitStreamKind(curStepForEvent, sekStepEnd, NodeId(""), "completed", %*{"step": curStepForEvent}):
        break
      continue

    if not addTrace(step, teStepStart, NodeId(""), %*{"readyCount": readyNodes.len}):
      break
    let stepNodes = readyNodes
    let stepInbox = pendingInbox

    # C9 : pré-passe des portes humaines, attente persistée avant toute exécution du step
    var humanOutcomes: seq[tuple[nodeId: NodeId, outcome: NodeOutcome]] = @[]
    var humanHalt = false
    for hnid in readyNodes:
      let hOpt = g.findNode(hnid)
      if hOpt.isNone or hOpt.get().category != ncHuman:
        continue
      let dec = evaluateHumanGate(g, hOpt.get(), runId, step, cfg.humanPort)
      if dec.state == hgsReady:
        if dec.confirmed:
          if not emitAndRecordInfo(step, InfoEvent(
            nodeId: hnid, interlocutorId: hOpt.get().interlocutorId, kind: "human_confirm",
            text: "human confirmation approved for node '" & $hnid & "'",
            meta: canonicalJson(%*{"approved": true}))):
            humanHalt = true
            break
        humanOutcomes.add((nodeId: hnid, outcome: buildHumanOutcome(g, hOpt.get(), step, dec.payload)))
        continue
      if dec.error.isSome:
        discard addTrace(step, teError, hnid, runtimeErrorToJson(dec.error.get()))
        discard emitAndRecordInfo(step, InfoEvent(
          nodeId: hnid, kind: "error", text: dec.error.get().message,
          meta: runtimeErrorToJson(dec.error.get())))
        runErr = dec.error
      else:
        discard emitAndRecordInfo(step, InfoEvent(
          nodeId: hnid, interlocutorId: hOpt.get().interlocutorId, kind: "human_waiting",
          text: "waiting for external input on human node '" & $hnid & "'",
          meta: canonicalJson(%*{"runId": $runId, "nodeId": $hnid})))
      if dec.state == hgsDenied:
        finalStatus = rsFailed
      else:
        finalStatus = rsWaiting
        let hSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
        lastCp = some(buildStepCheckpoint(
          g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
          currentState, readyNodes, completedNodes, pendingInbox, hSnap,
          @[], completedAttempts, unknownEffects, rsWaiting,
          meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)))
        discard addTrace(step, teCheckpoint, NodeId(""), %*{"step": step, "point": "human_waiting"})
      humanHalt = true
      break
    if humanHalt:
      break

    var hasNonStartWork = step > 0
    if not hasNonStartWork:
      for nid in readyNodes:
        let nOpt = g.findNode(nid)
        if nOpt.isSome and nOpt.get().category != ncStart:
          hasNonStartWork = true
          break
    let canInterrupt = (not interruptedOnce) and hasNonStartWork

    var tasks: seq[proc(): NodeOutcome {.gcsafe.}] = @[]
    var acquiredLeases: seq[Option[Lease]] = @[]
    var stepAids: seq[ActivationId] = @[]
    var skippedReused: seq[bool] = @[]
    var stepFailed = false

    for nid in readyNodes:
      let nOpt = g.findNode(nid)
      if nOpt.isNone:
        let nErr = makeError(ekValidation, "errUnknownNode",
          "Ready node '" & $nid & "' does not exist in graph", nid, step)
        discard addTrace(step, teError, nid, runtimeErrorToJson(nErr))
        runErr = some(nErr)
        finalStatus = rsFailed
        stepFailed = true
        break
      let nodeDef = cloneNodeDef(nOpt.get())
      var runner: NodeRunner
      for entry in resolvedRunners:
        if entry.nodeId == nid:
          runner = entry.runner
          break
      let aid = ActivationId(
        runId: runId,
        nodeId: nid,
        branch: "step-" & $step,
        attempt: cfg.activationAttempt
      )
      stepAids.add(aid)

      let stagedOpt = findResumedStagedOutcome(cfg.resumeFrom, nid, aid)
      if stagedOpt.isSome:
        let aidJson = canonicalJson(%*{
          "activationId": activationIdToJson(aid),
          "attempt": int64(aid.attempt),
          "branch": aid.branch,
          "epoch": 0'i64,
          "reused": true
        })
        if not addTrace(step, teNodeStart, nid, newJNull(), aidJson, "started"):
          stepFailed = true
          break
        acquiredLeases.add(none(Lease))
        skippedReused.add(true)
        tasks.add(makeStagedOutcomeTask(stagedOpt.get()))
        continue

      if nodeDef.category == ncHuman:
        # C9 : issue préparée par la pré-passe, sans bail ni comptabilité (aucun effet externe)
        if not addTrace(step, teNodeStart, nid, newJNull(), canonicalJson(%*{
          "activationId": activationIdToJson(aid),
          "attempt": int64(aid.attempt),
          "branch": aid.branch,
          "epoch": 0'i64
        }), "started"):
          stepFailed = true
          break
        skippedReused.add(false)
        acquiredLeases.add(none(Lease))
        var humanOut = NodeOutcome()
        for ho in humanOutcomes:
          if ho.nodeId == nid:
            humanOut = ho.outcome
            break
        tasks.add(makePrebuiltTask(humanOut))
        continue

      skippedReused.add(false)
      let nodeSnap = snapshotState(currentState)
      let nodeInbox = findInboxFor(pendingInbox, nid)
      let nodeRng = deriveNodeRng(guards.rng, step, nid)
      let subCkptOpt =
        if not activeSubgraphCheckpoints.isNil and activeSubgraphCheckpoints.kind == JObject and
           activeSubgraphCheckpoints.hasKey($nid):
          some(cloneJson(activeSubgraphCheckpoints[$nid]))
        else:
          none(JsonNode)
      var ctx = NodeContext(
        runId: runId,
        step: step,
        node: nodeDef,
        stateSnapshot: nodeSnap,
        inbox: nodeInbox,
        rng: nodeRng,
        clock: lockedClock,
        emitInfo: lockedEmitInfo,
        activationId: aid,
        accountingScope: effScope,
        accounting: effAccounting,
        preReservedMicroUsd: 0'i64,
        emitStream: lockedEmitStream,
        resumeSubgraphCheckpoint: subCkptOpt,
        interruptAt: cfg.interruptAt,
        injectFault: cfg.injectFault
      )

      var reservedAttempt0 = false
      if hasAccounting and nodeDef.category == ncLlm:
        let estMicro = if not cfg.estimateMicroUsd.isNil: cfg.estimateMicroUsd(ctx) else: 1000'i64
        let resErr = effAccounting.reserve(aid, effScope, estMicro)
        if resErr.isSome:
          let bErr = resErr.get()
          if bErr.kind == ekChannel:
            runErr = some(bErr)
            finalStatus = rsFailed
            streamFailed = true
            stepFailed = true
            break
          if not addTrace(step, teNodeStart, nid, newJNull(), canonicalJson(%*{
            "activationId": activationIdToJson(aid),
            "attempt": int64(aid.attempt),
            "branch": aid.branch
          }), "started"):
            stepFailed = true
            break
          acquiredLeases.add(none(Lease))
          tasks.add(makeLeaseDeniedTask(bErr))
          continue
        reservedAttempt0 = true
        ctx.preReservedMicroUsd = estMicro

      if nodeDef.category in {ncStart, ncEnd}:
        if not addTrace(step, teNodeStart, nid, newJNull(), canonicalJson(%*{
          "activationId": activationIdToJson(aid),
          "attempt": int64(aid.attempt),
          "branch": aid.branch,
          "epoch": 0'i64
        }), "started"):
          if reservedAttempt0:
            discard effAccounting.releaseBeforeSend(aid, effScope)
          stepFailed = true
          break
        acquiredLeases.add(none(Lease))
        tasks.add(makeNodeTask(runner, ctx))
        continue

      let leaseRes = if cfg.injectFault == "lease_refused" and nodeDef.category == ncLlm:
                       (ok: false, lease: Lease(),
                        err: some(makeError(ekContract, "errLeaseRefused", "Simulated lease refusal", nid, step)))
                     else:
                       acquireActivationLease(effLeaseStore, aid, lockedNowMs(guards), effLeaseTtlMs)
      let leaseEpoch = if leaseRes.ok: leaseRes.lease.epoch else: 0'i64
      if not addTrace(step, teNodeStart, nid, newJNull(), canonicalJson(%*{
        "activationId": activationIdToJson(aid),
        "attempt": int64(aid.attempt),
        "branch": aid.branch,
        "epoch": leaseEpoch
      }), "started"):
        if leaseRes.ok:
          discard verifyAndReleaseLease(effLeaseStore, leaseRes.lease, lockedNowMs(guards))
        if reservedAttempt0:
          discard effAccounting.releaseBeforeSend(aid, effScope)
        stepFailed = true
        break

      if not leaseRes.ok:
        if reservedAttempt0:
          let relErr = effAccounting.releaseBeforeSend(aid, effScope)
          if relErr.isSome and relErr.get().kind == ekChannel:
            runErr = relErr
            finalStatus = rsFailed
            streamFailed = true
            stepFailed = true
            break
        let lErr = if leaseRes.err.isSome: leaseRes.err.get()
                   else: makeError(ekContract, "errLeaseRefused", "Activation lease refused", nid, step)
        acquiredLeases.add(none(Lease))
        tasks.add(makeLeaseDeniedTask(lErr))
      else:
        acquiredLeases.add(some(leaseRes.lease))
        tasks.add(makeNodeTask(runner, ctx))

    if stepFailed:
      for j in 0 ..< acquiredLeases.len:
        if acquiredLeases[j].isSome:
          discard verifyAndReleaseLease(effLeaseStore, acquiredLeases[j].get(), lockedNowMs(guards))
          acquiredLeases[j] = none(Lease)
      break

    # Remet à zéro la boîte de réception consommée pour ce step
    pendingInbox = @[]
    let liveStartIdx = guards.liveInfo.len
    let outcomes = exec.runBatch(tasks)

    # Flush des événements live capturés durant le lot
    var liveBatch: seq[InfoEvent] = @[]
    acquire(guards.lock)
    try:
      if guards.liveInfo.len > liveStartIdx:
        for i in liveStartIdx ..< guards.liveInfo.len:
          liveBatch.add(guards.liveInfo[i])
    finally:
      release(guards.lock)
    for lev in liveBatch:
      if not emitStreamKind(step, sekInfo, lev.nodeId, lev.kind, infoEventToJson(lev)):
        stepFailed = true
        break
      allInfo.add(lev)
      traceRecords.add(TraceRecord(
        seq: lev.seq,
        step: step,
        timestampMs: lev.timestampMs,
        kind: teInfo,
        nodeId: lev.nodeId,
        details: infoEventToJson(lev)
      ))
    if stepFailed:
      for j in 0 ..< acquiredLeases.len:
        if acquiredLeases[j].isSome:
          discard verifyAndReleaseLease(effLeaseStore, acquiredLeases[j].get(), lockedNowMs(guards))
          acquiredLeases[j] = none(Lease)
      break

    # Traitement déterministe par ordre croissant de NodeId (R12, R35)
    var stepDeltas: seq[Delta] = @[]
    var stepOutbound: seq[Envelope] = @[]
    var stepActivations: seq[ActivationCheckpoint] = @[]
    var stepCompletedAttempts: seq[ActivationId] = @[]
    var anySubgraphInterrupted = false

    for i in 0 ..< readyNodes.len:
      let nid = readyNodes[i]
      let nOpt = g.findNode(nid)
      if nOpt.isNone:
        let nErr = makeError(ekValidation, "errUnknownNode",
          "Ready node '" & $nid & "' does not exist in graph", nid, step)
        discard addTrace(step, teError, nid, runtimeErrorToJson(nErr))
        runErr = some(nErr)
        finalStatus = rsFailed
        stepFailed = true
        break
      let nodeDef = nOpt.get()
      let aid = stepAids[i]
      var outcome = outcomes[i]
      var leaseEpoch = 0'i64

      if i < acquiredLeases.len and acquiredLeases[i].isSome:
        leaseEpoch = acquiredLeases[i].get().epoch
        var releaseLease = acquiredLeases[i].get()
        if effStaleEpoch > 0'i64:
          releaseLease.epoch = effStaleEpoch
        let leaseRelErr = verifyAndReleaseLease(effLeaseStore, releaseLease, lockedNowMs(guards))
        acquiredLeases[i] = none(Lease)
        if leaseRelErr.isSome:
          # C2.3, C2.4, C2.5 : rejeter le résultat périmé sans muter l'état ni publier d'enveloppe
          outcome = NodeOutcome(err: leaseRelErr)

      let latePubErr = joinCoord.checkLatePublication(nid, step)
      if latePubErr.isSome:
        let lpErr = latePubErr.get()
        if not addTrace(step, teNodeFinish, nid, newJNull(), canonicalJson(%*{
          "activationId": activationIdToJson(aid),
          "attempt": int64(aid.attempt),
          "branch": aid.branch,
          "epoch": leaseEpoch,
          "verdict": "rejected"
        }), "rejected"):
          stepFailed = true
          break
        if not addTrace(step, teError, nid, runtimeErrorToJson(lpErr),
                        runtimeErrorToJson(lpErr), "rejected"):
          stepFailed = true
          break
        if not emitAndRecordInfo(step, InfoEvent(
          nodeId: nid,
          interlocutorId: nodeDef.interlocutorId,
          kind: "error",
          text: lpErr.message,
          meta: runtimeErrorToJson(lpErr)
        )):
          stepFailed = true
          break
        continue

      if outcome.subgraphCheckpoint.isSome:
        activeSubgraphCheckpoints[$nid] = cloneJson(outcome.subgraphCheckpoint.get())
      elif outcome.err.isNone and not outcome.subgraphInterrupted:
        if not activeSubgraphCheckpoints.isNil and activeSubgraphCheckpoints.hasKey($nid):
          activeSubgraphCheckpoints.delete($nid)

      let verdictStr = if outcome.subgraphInterrupted: "interrupted"
                       elif outcome.unknownEffects.len > 0: "unknown"
                       elif outcome.err.isSome: "failed"
                       else: "ok"
      if not addTrace(step, teNodeFinish, nid, newJNull(), canonicalJson(%*{
        "activationId": activationIdToJson(aid),
        "attempt": int64(aid.attempt),
        "branch": aid.branch,
        "epoch": leaseEpoch,
        "verdict": verdictStr
      }), verdictStr):
        stepFailed = true
        break

      for ev in outcome.info:
        var fixedEv = ev
        if fixedEv.nodeId.isEmpty():
          fixedEv.nodeId = nid
        if fixedEv.interlocutorId.isEmpty():
          fixedEv.interlocutorId = nodeDef.interlocutorId
        if not emitAndRecordInfo(step, fixedEv):
          stepFailed = true
          break
      if stepFailed:
        break

      if outcome.subgraphInterrupted:
        anySubgraphInterrupted = true
        continue

      if outcome.unknownEffects.len > 0:
        for eff in outcome.unknownEffects:
          var fixedEff = eff
          if fixedEff.activationId.nodeId.isEmpty():
            fixedEff.activationId = aid
          if fixedEff.epoch <= 0'i64:
            fixedEff.epoch = leaseEpoch
          unknownEffects.add(fixedEff)
        stepActivations.add(ActivationCheckpoint(
          activationId: aid,
          epoch: leaseEpoch,
          state: askUnknown,
          lease: none(Lease),
          stagedOutcome: none(StagedNodeOutcome)
        ))
        if outcome.err.isNone:
          outcome.err = some(makeUnknownEffectError(unknownEffects[^1], step))

      if outcome.err.isSome:
        var nErr = outcome.err.get()
        if nErr.nodeId.isEmpty():
          nErr.nodeId = nid
        nErr.step = step
        if nErr.kind == ekChannel and nErr.code != "errUndeclaredRouteTarget":
          runErr = some(nErr)
          finalStatus = rsFailed
          streamFailed = true
          stepFailed = true
          break
        if nodeDef.category == ncLlm:
          if not emitStreamKind(step, sekLlmCall, nid, verdictStr, canonicalJson(%*{
            "attemptId": activationIdToJson(aid),
            "roleId": nodeDef.roleId,
            "status": verdictStr
          })):
            stepFailed = true
            break
        if not addTrace(step, teError, nid, runtimeErrorToJson(nErr)):
          stepFailed = true
          break
        if not emitAndRecordInfo(step, InfoEvent(
          nodeId: nid,
          interlocutorId: nodeDef.interlocutorId,
          kind: "error",
          text: nErr.message,
          meta: runtimeErrorToJson(nErr)
        )):
          stepFailed = true
          break
        let errEdges = g.errorEdgesFrom(nid)
        if errEdges.len == 0:
          let bfRes = joinCoord.onBranchNodeFailure(nid, step, nErr)
          if not emitJoinResolution(step, bfRes.resolution, failOnFailedMerge = false):
            stepFailed = true
            break
          if bfRes.handled and bfRes.resolution.failedMerges.len == 0:
            continue
          for fm in bfRes.resolution.failedMerges:
            discard addTrace(step, teError, fm.nodeId, runtimeErrorToJson(fm.error))
            discard emitAndRecordInfo(step, InfoEvent(
              nodeId: fm.nodeId,
              kind: "error",
              text: fm.error.message,
              meta: runtimeErrorToJson(fm.error)
            ))
          runErr = some(nErr)
          finalStatus = rsFailed
          stepFailed = true
          break
        var errIdx = 0
        for ee in errEdges:
          stepOutbound.add(Envelope(
            schemaVersion: CurrentSchemaVersion,
            id: "err-" & $step & "-" & $nid & "-" & $ee.id & "-" & $errIdx,
            kind: mkError,
            channelId: ee.channelId,
            fromNode: nid,
            toNode: some(ee.toNode),
            step: step,
            payload: runtimeErrorToJson(nErr),
            interlocutorId: nodeDef.interlocutorId,
            meta: newJNull()
          ))
          errIdx = errIdx + 1
      else:
        var nodeOutbound: seq[Envelope] = @[]
        var nodeContractFailed = false
        for env in outcome.outbound:
          if env.kind == mkInfo:
            let pErr = makeError(ekContract, "errInfoEnvelopeForbidden",
              "Node '" & $nid & "' emitted mkInfo on outbound channel (SPEC 5.4)", nid, step)
            discard addTrace(step, teError, nid, runtimeErrorToJson(pErr))
            runErr = some(pErr)
            finalStatus = rsFailed
            stepFailed = true
            break
          var taggedEnv = env
          taggedEnv.fromNode = nid
          taggedEnv.step = step
          if taggedEnv.interlocutorId.isEmpty():
            taggedEnv.interlocutorId = nodeDef.interlocutorId
          if taggedEnv.kind != mkError:
            var contractErr = none(RuntimeError)
            if nodeDef.payloadContract.isSome:
              contractErr = validatePayloadWithContext(
                nodeDef.payloadContract.get(), taggedEnv.payload, nid, step, EdgeId(""), some(taggedEnv)
              )
            if contractErr.isNone:
              var matching: seq[EdgeDef] = @[]
              for e in g.outgoingEdges(nid):
                if e.channelId == taggedEnv.channelId and e.kind == taggedEnv.kind:
                  if taggedEnv.toNode.isNone or e.toNode == taggedEnv.toNode.get():
                    matching.add(e)
              if matching.len > 0:
                sort(matching, proc(a, b: EdgeDef): int =
                  result = cmp(a.toNode, b.toNode)
                  if result == 0:
                    result = cmp(a.id, b.id)
                )
                contractErr = validateEdgesPayload(matching, taggedEnv)
            if contractErr.isSome:
              let pErr = contractErr.get()
              if not addTrace(step, teError, nid, runtimeErrorToJson(pErr)):
                stepFailed = true
                break
              if not emitAndRecordInfo(step, InfoEvent(
                nodeId: nid,
                interlocutorId: nodeDef.interlocutorId,
                kind: "error",
                text: pErr.message,
                meta: runtimeErrorToJson(pErr)
              )):
                stepFailed = true
                break
              let errEdges = g.errorEdgesFrom(nid)
              if errEdges.len == 0:
                let bfRes = joinCoord.onBranchNodeFailure(nid, step, pErr)
                if not emitJoinResolution(step, bfRes.resolution, failOnFailedMerge = false):
                  stepFailed = true
                  break
                if bfRes.handled and bfRes.resolution.failedMerges.len == 0:
                  nodeContractFailed = true
                  break
                for fm in bfRes.resolution.failedMerges:
                  discard addTrace(step, teError, fm.nodeId, runtimeErrorToJson(fm.error))
                runErr = some(pErr)
                finalStatus = rsFailed
                stepFailed = true
                break
              var errIdx = 0
              for ee in errEdges:
                stepOutbound.add(Envelope(
                  schemaVersion: CurrentSchemaVersion,
                  id: "err-" & $step & "-" & $nid & "-" & $ee.id & "-" & $errIdx,
                  kind: mkError,
                  channelId: ee.channelId,
                  fromNode: nid,
                  toNode: some(ee.toNode),
                  step: step,
                  payload: runtimeErrorToJson(pErr),
                  interlocutorId: nodeDef.interlocutorId,
                  meta: newJNull()
                ))
                errIdx = errIdx + 1
              nodeContractFailed = true
              break
          nodeOutbound.add(taggedEnv)
        if stepFailed:
          break
        if not nodeContractFailed:
          var nodeDeltas: seq[Delta] = @[]
          for dIdx, d in outcome.deltas:
            var tagged = d
            tagged.sourceNode = nid
            tagged.seqInNode = dIdx
            tagged.step = step
            nodeDeltas.add(tagged)
            stepDeltas.add(tagged)
          for te in nodeOutbound:
            stepOutbound.add(te)
          stepCompletedAttempts.add(aid)
          stepActivations.add(ActivationCheckpoint(
            activationId: aid,
            epoch: leaseEpoch,
            state: askCompleted,
            lease: none(Lease),
            stagedOutcome: some(StagedNodeOutcome(
              deltas: nodeDeltas,
              outbound: nodeOutbound,
              info: @[]
            ))
          ))

    if stepFailed:
      for j in 0 ..< acquiredLeases.len:
        if acquiredLeases[j].isSome:
          discard verifyAndReleaseLease(effLeaseStore, acquiredLeases[j].get(), lockedNowMs(guards))
          acquiredLeases[j] = none(Lease)
      pendingInbox = stepInbox
      break

    if anySubgraphInterrupted:
      let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
      lastCp = some(buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, readyNodes, completedNodes, stepInbox, rSnap,
        stepActivations, mergeCompletedAttempts(completedAttempts, stepCompletedAttempts),
        unknownEffects, rsRunning, stagedOutbound = stepOutbound,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
      ))
      if not addTrace(step, teCheckpoint, NodeId(""), %*{"step": step, "point": "subgraph_interrupted"}):
        break
      interruptedOnce = true
      break

    if shouldInterruptAt(effInterruptAt, "pre_barrier", step, canInterrupt, scopedNodes = stepNodes):
      let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
      lastCp = some(buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, readyNodes, completedNodes, pendingInbox, rSnap,
        stepActivations, mergeCompletedAttempts(completedAttempts, stepCompletedAttempts),
        unknownEffects, rsRunning, stagedOutbound = stepOutbound,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
      ))
      if not addTrace(step, teCheckpoint, NodeId(""), %*{"step": step, "point": "pre_barrier"}):
        break
      interruptedOnce = true
      break

    # Barrière de commit atomique des Deltas dans core/delta.nim (D2, R35)
    if stepDeltas.len > 0:
      let deltaRes = applyDeltas(currentState, stepDeltas, g.conflictPolicy)
      if not deltaRes.ok:
        let dErr = deltaRes.error.get()
        discard addTrace(step, teError, dErr.nodeId, runtimeErrorToJson(dErr))
        discard emitAndRecordInfo(step, InfoEvent(
          nodeId: dErr.nodeId,
          kind: "error",
          text: dErr.message,
          meta: runtimeErrorToJson(dErr)
        ))
        runErr = some(dErr)
        finalStatus = rsFailed
        break
      for c in detectResolvedConflicts(stepDeltas, currentState.declaredSlots(), g.conflictPolicy):
        var ovrArr = newJArray()
        for ov in c.overridden:
          ovrArr.add(ov.toJson())
        if not emitStreamKind(step, sekConflictResolved, c.winner, "resolved", canonicalJson(%*{
          "overridden": ovrArr,
          "slotId": $c.slotId,
          "winner": $c.winner
        })):
          stepFailed = true
          break
      if stepFailed:
        break
      var sortedApplied = stepDeltas
      sort(sortedApplied, proc(a, b: Delta): int =
        result = cmp(a.sourceNode, b.sourceNode)
        if result == 0:
          result = cmp(a.seqInNode, b.seqInNode)
      )
      for d in sortedApplied:
        if not addTrace(step, teDeltaApplied, d.sourceNode, deltaToJson(d)):
          stepFailed = true
          break
      if stepFailed:
        break

    completedNodes = mergeCompletedNodes(completedNodes, readyNodes)
    completedAttempts = mergeCompletedAttempts(completedAttempts, stepCompletedAttempts)
    for idx in 0 ..< stepActivations.len:
      if stepActivations[idx].stagedOutcome.isSome:
        var stOut = stepActivations[idx].stagedOutcome.get()
        stOut.deltas = @[]
        stepActivations[idx].stagedOutcome = some(stOut)

    if shouldInterruptAt(effInterruptAt, "pre_publish", step, canInterrupt, scopedNodes = stepNodes):
      let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
      lastCp = some(buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, readyNodes, completedNodes, @[], rSnap,
        stepActivations, completedAttempts, unknownEffects, rsRunning,
        stagedOutbound = stepOutbound,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
      ))
      if not addTrace(step, teCheckpoint, NodeId(""), %*{"step": step, "point": "pre_publish"}):
        break
      interruptedOnce = true
      break

    # Admission des enveloppes sur les canaux (R7-R10)
    for env in stepOutbound:
      let adm = router.admit(env)
      if not adm.ok:
        let aErr = adm.error.get()
        if not addTrace(step, teError, env.fromNode, runtimeErrorToJson(aErr)):
          stepFailed = true
          break
        let errEdges = if env.kind != mkError: g.errorEdgesFrom(env.fromNode) else: @[]
        if errEdges.len == 0:
          runErr = some(aErr)
          finalStatus = rsFailed
          stepFailed = true
          break
        var errIdx = 0
        for ee in errEdges:
          let errEnv = Envelope(
            schemaVersion: CurrentSchemaVersion,
            id: "admit-err-" & $step & "-" & $env.fromNode & "-" & $ee.id & "-" & $errIdx,
            kind: mkError,
            channelId: ee.channelId,
            fromNode: env.fromNode,
            toNode: some(ee.toNode),
            step: step,
            payload: runtimeErrorToJson(aErr),
            interlocutorId: env.interlocutorId,
            meta: newJNull()
          )
          let errAdm = router.admit(errEnv)
          if not errAdm.ok:
            runErr = errAdm.error
            finalStatus = rsFailed
            stepFailed = true
            break
          if not addTrace(step, teEnvelopeSent, env.fromNode, envelopeToJson(errEnv)):
            stepFailed = true
            break
          errIdx = errIdx + 1
        if stepFailed:
          break
      else:
        if not addTrace(step, teEnvelopeSent, env.fromNode, envelopeToJson(env)):
          stepFailed = true
          break

    if stepFailed:
      break

    if shouldInterruptAt(effInterruptAt, "post_barrier", step, canInterrupt, scopedNodes = stepNodes):
      let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
      lastCp = some(buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, @[], completedNodes, @[], rSnap,
        @[], completedAttempts, unknownEffects, rsRunning,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
      ))
      if not addTrace(step, teCheckpoint, NodeId(""), %*{"step": step, "point": "post_barrier"}):
        break
      interruptedOnce = true
      break

    # Livraison pour la super-étape suivante
    let curStepForEvent = step
    if not deliverAndAdvance(step):
      break

    if shouldInterruptAt(effInterruptAt, "post_publish", step, canInterrupt, scopedNodes = stepNodes):
      let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
      lastCp = some(buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, readyNodes, completedNodes, pendingInbox, rSnap,
        @[], completedAttempts, unknownEffects, rsRunning,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
      ))
      if not addTrace(step, teCheckpoint, NodeId(""), %*{"step": step, "point": "post_publish"}):
        break
      interruptedOnce = true
      break

    if shouldInterruptAt(effInterruptAt, "pre_checkpoint", step, canInterrupt, scopedNodes = stepNodes):
      let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
      lastCp = some(buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, readyNodes, completedNodes, pendingInbox, rSnap,
        @[], completedAttempts, unknownEffects, rsRunning,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
      ))
      interruptedOnce = true
      break

    # Capture de Checkpoint en fin de step (C4.1)
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    let cpStatus = if readyNodes.len > 0 or hasPendingWork(): rsRunning else: rsCompleted
    let cp = buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, readyNodes, completedNodes, pendingInbox, rSnap,
      @[], completedAttempts, unknownEffects, cpStatus,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
    )
    lastCp = some(cp)
    var cpTraced = false
    if cfg.checkpointInterval > 0 and (step mod cfg.checkpointInterval == 0):
      if not addTrace(step, teCheckpoint, NodeId(""), %*{"step": step}):
        break
      cpTraced = true
    if not emitStreamKind(curStepForEvent, sekStepEnd, NodeId(""), "completed", %*{"step": curStepForEvent}):
      break
    if shouldInterruptAt(effInterruptAt, "post_checkpoint", step, canInterrupt, scopedNodes = stepNodes):
      if not cpTraced:
        if not addTrace(step, teCheckpoint, NodeId(""), %*{"step": step, "point": "post_checkpoint"}):
          break
      interruptedOnce = true
      break

  if interruptedOnce and not streamFailed:
    finalStatus = rsRunning
  elif not streamFailed and not j03Aborted and finalStatus == rsCompleted and
       (readyNodes.len > 0 or hasPendingWork()) and step >= g.maxSteps:
    let tErr = makeError(ekTimeout, "errMaxStepsExceeded",
      "Execution exceeded maxSteps=" & $g.maxSteps, step = step)
    if addTrace(step, teError, NodeId(""), runtimeErrorToJson(tErr)):
      runErr = some(tErr)
      finalStatus = rsFailed

  if not streamFailed and finalStatus == rsFailed and (lastCp.isNone or lastCp.get().status != rsFailed):
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    lastCp = some(buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, readyNodes, completedNodes, pendingInbox, rSnap,
      @[], completedAttempts, unknownEffects, rsFailed,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints)
    ))

  let finalStateJson = stateToJson(currentState)
  if not streamFailed:
    discard addTrace(step, teRunEnd, NodeId(""), %*{"status": $finalStatus},
      %*{"graphId": g.id, "status": $finalStatus}, $finalStatus)

  sort(traceRecords, proc(a, b: TraceRecord): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.seq, b.seq)
  )
  sort(allInfo, proc(a, b: InfoEvent): int = cmp(a.seq, b.seq))

  let traceFile = TraceFile(
    schemaVersion: CurrentSchemaVersion,
    runId: runId,
    graphId: g.id,
    graphHash: computeGraphHash(g),
    initialState: initialStateJson,
    finalState: finalStateJson,
    records: traceRecords,
    infoEvents: allInfo,
    status: finalStatus,
    error: runErr,
    meta: newJNull()
  )

  result = RunResult(
    status: finalStatus,
    finalState: currentState,
    trace: traceFile,
    lastCheckpoint: lastCp,
    error: runErr
  )

proc replayTrace*(trace: TraceFile, decls: seq[SlotDecl],
                  sink: EventSink = noopEventSink()): ReplayResult =
  ## Rejoue une trace hors-ligne via core/delta.nim et vérifie l'état final (R28, I2, D2, T2-P2-VER-02, T1-P2-C3-05).
  var zeroState: State
  if not isSupportedSchemaVersion(trace.schemaVersion):
    result = ReplayResult(
      ok: false,
      finalState: zeroState,
      infoEvents: @[],
      error: some(makeError(ekVersion, "errUnsupportedSchemaVersion",
        "Trace schemaVersion must be '1.0' or '1.1'"))
    )
    return

  if trace.schemaVersion == "1.0":
    if trace.status == rsWaiting:
      result = ReplayResult(
        ok: false,
        finalState: zeroState,
        infoEvents: @[],
        error: some(makeError(ekVersion, "errVersionFieldMismatch",
          "RunStatus 'waiting' requires schemaVersion '1.1' (rejected on '1.0')"))
      )
      return
    if trace.error.isSome and trace.error.get().kind == ekStale:
      result = ReplayResult(
        ok: false,
        finalState: zeroState,
        infoEvents: @[],
        error: some(makeError(ekVersion, "errVersionFieldMismatch",
          "ErrorKind 'stale' requires schemaVersion '1.1' (rejected on '1.0')"))
      )
      return
    for rec in trace.records:
      if rec.kind == teError and not rec.details.isNil and rec.details.kind == JObject and
         rec.details.hasKey("kind"):
        let dErrRes = runtimeErrorFromJson(rec.details, "1.0")
        if dErrRes.issue.isSome and dErrRes.issue.get().clause == "I2/R9":
          result = ReplayResult(
            ok: false,
            finalState: zeroState,
            infoEvents: @[],
            error: some(makeError(ekVersion, dErrRes.issue.get().code, dErrRes.issue.get().message))
          )
          return
    for stNode in [trace.initialState, trace.finalState]:
      if not stNode.isNil and stNode.kind == JObject and stNode.hasKey("schemaVersion"):
        let stIss = checkStrictSchemaVersion(stNode, "1.0")
        if stIss.isSome:
          result = ReplayResult(
            ok: false,
            finalState: zeroState,
            infoEvents: @[],
            error: some(makeError(ekVersion, stIss.get().code, stIss.get().message))
          )
          return

  let initRes = stateFromJson(trace.initialState, decls)
  if initRes.err.isSome:
    result = ReplayResult(ok: false, finalState: zeroState, infoEvents: @[], error: initRes.err)
    return

  var st = initRes.state
  var sortedRecs = trace.records
  sort(sortedRecs, proc(a, b: TraceRecord): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.seq, b.seq)
  )

  for rec in sortedRecs:
    if rec.kind == teDeltaApplied:
      let dRes = deltaFromJson(rec.details)
      if dRes.issue.isSome:
        let iss = dRes.issue.get()
        result = ReplayResult(ok: false, finalState: st, infoEvents: @[],
                              error: some(makeError(ekValidation, iss.code, iss.message)))
        return
      let applyRes = applyDelta(st, dRes.delta)
      if not applyRes.ok:
        result = ReplayResult(ok: false, finalState: st, infoEvents: @[], error: applyRes.error)
        return

  var sortedInfo = trace.infoEvents
  sort(sortedInfo, proc(a, b: InfoEvent): int = cmp(a.seq, b.seq))
  if not sink.emit.isNil:
    for ev in sortedInfo:
      sink.emit(ev)

  var computedStateNode = stateToJson(st)
  if trace.schemaVersion.len > 0:
    computedStateNode["schemaVersion"] = %trace.schemaVersion
  let computedJson = toCanonicalJsonString(computedStateNode)
  let expectedJson = toCanonicalJsonString(trace.finalState)
  if computedJson != expectedJson:
    result = ReplayResult(
      ok: false,
      finalState: st,
      infoEvents: sortedInfo,
      error: some(makeError(ekContract, "errReplayStateMismatch",
        "Replayed finalState does not match trace.finalState"))
    )
    return

  result = ReplayResult(
    ok: true,
    finalState: st,
    infoEvents: sortedInfo,
    error: none(RuntimeError)
  )
