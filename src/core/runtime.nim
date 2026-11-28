## Moteur d'exécution par barrière de super-étape et rejeu déterministe (D1, D2, D6, I7, R2, R28, R29, R35, SPEC 5.4).
import std/[json, options, algorithm, locks]
import ./[ids, types, delta, state, graph, validate, trace, checkpoint]

export types, delta, state, graph, validate, trace, checkpoint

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
      if env.schemaVersion.len > 0 and env.schemaVersion != CurrentSchemaVersion:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekVersion,
          "errUnsupportedSchemaVersion", "Envelope schemaVersion must be " & CurrentSchemaVersion, env.fromNode, env.step)))
        return
      if env.payload.isNil:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekContract,
          "errNilEnvelopePayload", "Envelope payload cannot be nil", env.fromNode, env.step)))
        return
      if env.payload.kind == JObject and env.payload.hasKey("schemaVersion"):
        if env.payload["schemaVersion"].kind != JString or
           env.payload["schemaVersion"].getStr() != CurrentSchemaVersion:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekVersion,
            "errInvalidPayloadSchemaVersion", "Envelope payload schemaVersion must be " & CurrentSchemaVersion, env.fromNode, env.step)))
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

proc encodePendingInbox(inbox: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]]): JsonNode =
  var sortedNodes = inbox
  sort(sortedNodes, proc(a, b: tuple[nodeId: NodeId, envelopes: seq[Envelope]]): int =
    cmp(a.nodeId, b.nodeId)
  )
  var arr = newJArray()
  for item in sortedNodes:
    var envsArr = newJArray()
    for e in item.envelopes:
      envsArr.add(envelopeToJson(e))
    var obj = newJObject()
    obj["envelopes"] = envsArr
    obj["nodeId"] = item.nodeId.toJson()
    arr.add(canonicalJson(obj))
  result = arr

proc decodePendingInbox(node: JsonNode): tuple[inbox: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]], err: Option[RuntimeError]] =
  var outList: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
  if node.isNil or node.kind != JArray:
    result = (outList, some(makeError(ekValidation, "errMalformedCheckpointInbox", "pendingInbox must be array")))
    return
  for item in node.items:
    if item.kind != JObject or not item.hasKey("nodeId") or item["nodeId"].kind != JString or
       not item.hasKey("envelopes") or item["envelopes"].kind != JArray:
      result = (outList, some(makeError(ekValidation, "errMalformedCheckpointInbox", "Invalid pendingInbox item")))
      return
    var envs: seq[Envelope] = @[]
    for eNode in item["envelopes"].items:
      let eRes = envelopeFromJson(eNode)
      if eRes.issue.isSome:
        let iss = eRes.issue.get()
        result = (outList, some(makeError(ekVersion, iss.code, iss.message)))
        return
      envs.add(eRes.env)
    outList.add((nodeId: NodeId(item["nodeId"].getStr()), envelopes: envs))
  result = (outList, none(RuntimeError))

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

proc computeGraphHash(g: GraphDef): string =
  ## Calcule un digest déterministe FNV-1a 64 bits sur le JSON canonique du graphe (R12).
  let s = toCanonicalJsonString(graphToJson(g))
  var h = 14695981039346656037'u64
  for ch in s:
    h = h xor uint64(ord(ch))
    h = h * 1099511628211'u64
  var hex = ""
  const digits = "0123456789abcdef"
  for i in countdown(15, 0):
    hex.add(digits[int((h shr (i * 4)) and 0xF'u64)])
  result = hex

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
      if firstIssue.clause == "V1": ekVersion else: ekValidation,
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
  var pendingInbox: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
  var startStep = 0
  var initialSeq = 1'i64

  if cfg.resumeFrom.isSome:
    let cp = cfg.resumeFrom.get()
    if cp.schemaVersion != CurrentSchemaVersion:
      let err = makeError(ekVersion, "errUnsupportedSchemaVersion",
        "Checkpoint schemaVersion must be " & CurrentSchemaVersion)
      emptyTrace.error = some(err)
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: some(err))
      return
    if cp.graphId != g.id:
      let err = makeError(ekValidation, "errCheckpointGraphMismatch",
        "Checkpoint graphId '" & cp.graphId & "' does not match '" & g.id & "'")
      emptyTrace.error = some(err)
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: some(err))
      return
    if cp.step < 0:
      let err = makeError(ekValidation, "errInvalidCheckpointStep",
        "Checkpoint step must be >= 0")
      emptyTrace.error = some(err)
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: some(err))
      return
    if cp.nextSeq < 0:
      let err = makeError(ekValidation, "errInvalidCheckpointSeq",
        "Checkpoint nextSeq must be >= 0")
      emptyTrace.error = some(err)
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: some(err))
      return
    let restoreStateRes = stateFromJson(cp.state, g.slots)
    if restoreStateRes.err.isSome:
      emptyTrace.error = restoreStateRes.err
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: restoreStateRes.err)
      return
    currentState = restoreStateRes.state
    if cp.channelStates.isNil or cp.channelStates.kind != JObject or
       not cp.channelStates.hasKey("router"):
      let err = makeError(ekValidation, "errMalformedCheckpointChannels",
        "Checkpoint channelStates missing 'router'")
      emptyTrace.error = some(err)
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: some(err))
      return
    let rErr = router.restore(cp.channelStates["router"])
    if rErr.isSome:
      emptyTrace.error = rErr
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: rErr)
      return
    if cp.channelStates.hasKey("pendingInbox"):
      let inRes = decodePendingInbox(cp.channelStates["pendingInbox"])
      if inRes.err.isSome:
        emptyTrace.error = inRes.err
        result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: inRes.err)
        return
      for item in inRes.inbox:
        if g.findNode(item.nodeId).isNone:
          let err = makeError(ekValidation, "errUnknownCheckpointNode",
            "Checkpoint pendingInbox references unknown node '" & $item.nodeId & "'",
            item.nodeId, cp.step)
          emptyTrace.error = some(err)
          result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                             lastCheckpoint: none(Checkpoint), error: some(err))
          return
      pendingInbox = inRes.inbox
    var seenReady: seq[NodeId] = @[]
    for nid in cp.readyNodes:
      if g.findNode(nid).isNone:
        let err = makeError(ekValidation, "errUnknownCheckpointNode",
          "Checkpoint readyNodes references unknown node '" & $nid & "'", nid, cp.step)
        emptyTrace.error = some(err)
        result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: some(err))
        return
      if nid in seenReady:
        let err = makeError(ekValidation, "errDuplicateReadyNode",
          "Checkpoint readyNodes contains duplicate node '" & $nid & "'", nid, cp.step)
        emptyTrace.error = some(err)
        result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                           lastCheckpoint: none(Checkpoint), error: some(err))
        return
      seenReady.add(nid)
    readyNodes = cp.readyNodes
    sort(readyNodes)
    startStep = cp.step
    initialSeq = cp.nextSeq
  else:
    let stRes = initState(g.slots, cfg.initialValues)
    if stRes.err.isSome:
      emptyTrace.error = stRes.err
      result = RunResult(status: rsFailed, finalState: emptyState, trace: emptyTrace,
                         lastCheckpoint: none(Checkpoint), error: stRes.err)
      return
    currentState = stRes.state
    if not g.entryNode.isEmpty():
      readyNodes = @[g.entryNode]
    else:
      for n in g.nodes:
        if n.category == ncStart:
          readyNodes.add(n.id)
      sort(readyNodes)

  let runId = if cfg.runId.isEmpty(): RunId("run-1") else: cfg.runId
  let exec = if not cfg.executor.runBatch.isNil: cfg.executor else: sequentialExecutor()
  var guards = SharedRuntimeGuards(
    rng: if not cfg.rng.nextInt.isNil: cfg.rng else: defaultRng(),
    clock: if not cfg.clock.nowMs.isNil: cfg.clock else: defaultClock(),
    sink: if not cfg.eventSink.emit.isNil: cfg.eventSink else: noopEventSink(),
    nextSeq: initialSeq,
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
      guards.sink.emit(enriched)
    finally:
      release(guards.lock)

  var traceRecords: seq[TraceRecord] = @[]
  var allInfo: seq[InfoEvent] = @[]
  let initialStateJson = stateToJson(currentState)

  proc addTrace(stepVal: int, kind: TraceEventKind, nid: NodeId, details: JsonNode = newJNull()) =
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

  proc emitAndRecordInfo(stepVal: int, ev: InfoEvent) =
    var enriched = ev
    acquire(guards.lock)
    try:
      if enriched.seq <= 0:
        enriched.seq = guards.nextSeq
        guards.nextSeq = guards.nextSeq + 1
      if enriched.timestampMs <= 0:
        enriched.timestampMs = guards.clock.nowMs()
      enriched.meta = cloneJson(enriched.meta)
      guards.sink.emit(enriched)
    finally:
      release(guards.lock)
    allInfo.add(enriched)
    addTrace(stepVal, teInfo, enriched.nodeId, infoEventToJson(enriched))

  addTrace(startStep, teRunStart, NodeId(""), %*{"runId": $runId, "graphId": g.id})

  var step = startStep
  var lastCp = none(Checkpoint)
  var runErr = none(RuntimeError)
  var finalStatus = rsCompleted

  while readyNodes.len > 0 and step < g.maxSteps:
    sort(readyNodes)
    addTrace(step, teStepStart, NodeId(""), %*{"readyCount": readyNodes.len})

    var tasks: seq[proc(): NodeOutcome {.gcsafe.}] = @[]
    var stepFailed = false
    for nid in readyNodes:
      let nOpt = g.findNode(nid)
      if nOpt.isNone:
        let nErr = makeError(ekValidation, "errUnknownNode",
          "Ready node '" & $nid & "' does not exist in graph", nid, step)
        addTrace(step, teError, nid, runtimeErrorToJson(nErr))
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
      let nodeSnap = snapshotState(currentState)
      let nodeInbox = findInboxFor(pendingInbox, nid)
      let nodeRng = deriveNodeRng(guards.rng, step, nid)
      let ctx = NodeContext(
        runId: runId,
        step: step,
        node: nodeDef,
        stateSnapshot: nodeSnap,
        inbox: nodeInbox,
        rng: nodeRng,
        clock: lockedClock,
        emitInfo: lockedEmitInfo
      )
      addTrace(step, teNodeStart, nid)
      tasks.add(makeNodeTask(runner, ctx))

    if stepFailed:
      break

    # Remet à zéro la boîte de réception consommée pour ce step
    pendingInbox = @[]
    let liveStartIdx = guards.liveInfo.len
    let outcomes = exec.runBatch(tasks)

    # Flush des événements live capturés durant le lot
    acquire(guards.lock)
    try:
      if guards.liveInfo.len > liveStartIdx:
        for i in liveStartIdx ..< guards.liveInfo.len:
          let lev = guards.liveInfo[i]
          allInfo.add(lev)
          traceRecords.add(TraceRecord(
            seq: lev.seq,
            step: step,
            timestampMs: lev.timestampMs,
            kind: teInfo,
            nodeId: lev.nodeId,
            details: infoEventToJson(lev)
          ))
    finally:
      release(guards.lock)

    # Traitement déterministe par ordre croissant de NodeId (R12, R35)
    var stepDeltas: seq[Delta] = @[]
    var stepOutbound: seq[Envelope] = @[]

    for i in 0 ..< readyNodes.len:
      let nid = readyNodes[i]
      let nOpt = g.findNode(nid)
      if nOpt.isNone:
        let nErr = makeError(ekValidation, "errUnknownNode",
          "Ready node '" & $nid & "' does not exist in graph", nid, step)
        addTrace(step, teError, nid, runtimeErrorToJson(nErr))
        runErr = some(nErr)
        finalStatus = rsFailed
        stepFailed = true
        break
      let nodeDef = nOpt.get()
      let outcome = outcomes[i]
      addTrace(step, teNodeFinish, nid)

      for ev in outcome.info:
        var fixedEv = ev
        if fixedEv.nodeId.isEmpty():
          fixedEv.nodeId = nid
        if fixedEv.interlocutorId.isEmpty():
          fixedEv.interlocutorId = nodeDef.interlocutorId
        emitAndRecordInfo(step, fixedEv)

      if outcome.err.isSome:
        var nErr = outcome.err.get()
        if nErr.nodeId.isEmpty():
          nErr.nodeId = nid
        nErr.step = step
        addTrace(step, teError, nid, runtimeErrorToJson(nErr))
        emitAndRecordInfo(step, InfoEvent(
          nodeId: nid,
          interlocutorId: nodeDef.interlocutorId,
          kind: "error",
          text: nErr.message,
          meta: runtimeErrorToJson(nErr)
        ))
        let errEdges = g.errorEdgesFrom(nid)
        if errEdges.len == 0:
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
        for dIdx, d in outcome.deltas:
          var tagged = d
          tagged.sourceNode = nid
          tagged.seqInNode = dIdx
          tagged.step = step
          stepDeltas.add(tagged)
        for env in outcome.outbound:
          if env.kind == mkInfo:
            let pErr = makeError(ekContract, "errInfoEnvelopeForbidden",
              "Node '" & $nid & "' emitted mkInfo on outbound channel (SPEC 5.4)", nid, step)
            addTrace(step, teError, nid, runtimeErrorToJson(pErr))
            runErr = some(pErr)
            finalStatus = rsFailed
            stepFailed = true
            break
          var taggedEnv = env
          taggedEnv.fromNode = nid
          taggedEnv.step = step
          if taggedEnv.interlocutorId.isEmpty():
            taggedEnv.interlocutorId = nodeDef.interlocutorId
          stepOutbound.add(taggedEnv)
        if stepFailed:
          break

    if stepFailed:
      break

    # Barrière de commit atomique des Deltas dans core/delta.nim (D2, R35)
    if stepDeltas.len > 0:
      let deltaRes = applyDeltas(currentState, stepDeltas, g.conflictPolicy)
      if not deltaRes.ok:
        let dErr = deltaRes.error.get()
        addTrace(step, teError, dErr.nodeId, runtimeErrorToJson(dErr))
        emitAndRecordInfo(step, InfoEvent(
          nodeId: dErr.nodeId,
          kind: "error",
          text: dErr.message,
          meta: runtimeErrorToJson(dErr)
        ))
        runErr = some(dErr)
        finalStatus = rsFailed
        break
      var sortedApplied = stepDeltas
      sort(sortedApplied, proc(a, b: Delta): int =
        result = cmp(a.sourceNode, b.sourceNode)
        if result == 0:
          result = cmp(a.seqInNode, b.seqInNode)
      )
      for d in sortedApplied:
        addTrace(step, teDeltaApplied, d.sourceNode, deltaToJson(d))

    # Admission des enveloppes sur les canaux (R7-R10)
    for env in stepOutbound:
      let adm = router.admit(env)
      if not adm.ok:
        let aErr = adm.error.get()
        addTrace(step, teError, env.fromNode, runtimeErrorToJson(aErr))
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
          addTrace(step, teEnvelopeSent, env.fromNode, envelopeToJson(errEnv))
          errIdx = errIdx + 1
        if stepFailed:
          break
      else:
        addTrace(step, teEnvelopeSent, env.fromNode, envelopeToJson(env))

    if stepFailed:
      break

    # Livraison pour la super-étape suivante
    let deliv = router.deliver(step)
    if deliv.error.isSome:
      let dErr = deliv.error.get()
      addTrace(step, teError, dErr.nodeId, runtimeErrorToJson(dErr))
      runErr = some(dErr)
      finalStatus = rsFailed
      break

    var nextReady: seq[NodeId] = @[]
    for item in deliv.deliveries:
      if item.envelopes.len > 0:
        if g.findNode(item.nodeId).isNone:
          let dErr = makeError(ekChannel, "errUnknownDeliveryNode",
            "Channel router delivered to unknown node '" & $item.nodeId & "'", item.nodeId, step)
          addTrace(step, teError, item.nodeId, runtimeErrorToJson(dErr))
          runErr = some(dErr)
          finalStatus = rsFailed
          stepFailed = true
          break
        if not (item.nodeId in nextReady):
          nextReady.add(item.nodeId)
        for e in item.envelopes:
          addTrace(step, teEnvelopeDelivered, item.nodeId, envelopeToJson(e))
    if stepFailed:
      break
    sort(nextReady)
    pendingInbox = deliv.deliveries
    readyNodes = nextReady
    step = step + 1

    # Capture de Checkpoint si activé ou en fin de step
    var chWrap = newJObject()
    chWrap["pendingInbox"] = encodePendingInbox(pendingInbox)
    chWrap["router"] = router.snapshot()
    chWrap["schemaVersion"] = %CurrentSchemaVersion
    let cp = Checkpoint(
      schemaVersion: CurrentSchemaVersion,
      runId: runId,
      graphId: g.id,
      step: step,
      nextSeq: guards.nextSeq,
      state: stateToJson(currentState),
      readyNodes: readyNodes,
      channelStates: canonicalJson(chWrap),
      status: if readyNodes.len > 0: rsRunning else: rsCompleted,
      meta: newJNull()
    )
    lastCp = some(cp)
    if cfg.checkpointInterval > 0 and (step mod cfg.checkpointInterval == 0):
      addTrace(step, teCheckpoint, NodeId(""), %*{"step": step})

  if finalStatus == rsCompleted and readyNodes.len > 0 and step >= g.maxSteps:
    let tErr = makeError(ekTimeout, "errMaxStepsExceeded",
      "Execution exceeded maxSteps=" & $g.maxSteps, step = step)
    addTrace(step, teError, NodeId(""), runtimeErrorToJson(tErr))
    runErr = some(tErr)
    finalStatus = rsFailed

  let finalStateJson = stateToJson(currentState)
  addTrace(step, teRunEnd, NodeId(""), %*{"status": $finalStatus})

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
  ## Rejoue une trace hors-ligne via core/delta.nim et vérifie l'état final (R28, I2, D2).
  var zeroState: State
  if trace.schemaVersion != CurrentSchemaVersion:
    result = ReplayResult(
      ok: false,
      finalState: zeroState,
      infoEvents: @[],
      error: some(makeError(ekVersion, "errUnsupportedSchemaVersion",
        "Trace schemaVersion must be " & CurrentSchemaVersion))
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

  let computedJson = toCanonicalJsonString(stateToJson(st))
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
