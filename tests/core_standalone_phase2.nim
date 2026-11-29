## Tests RNG, routeur direct, contrats C1, baux C2 et jointures/sous-graphes C7-C8 (T8 partie 2).
import std/[unittest, json, options]
import ids, types, state, validate, runtime, payload_schema, payload, lease, builder

proc testCoreT8Part2*(midGraph: GraphDef, midReg: NodeRegistry) =
  ## Exécute les vérifications T8 RNG, routeur direct, C1, C2, C7 et C8 en noyau autonome.
  # Regression: deterministic per-(step, nodeId) Rng across sequential vs concurrent executors
  let rngGraph = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "rng_det",
    entryNode: NodeId("start"),
    maxSteps: 6,
    slots: @[
      SlotDecl(id: SlotId("a"), slotType: stInt),
      SlotDecl(id: SlotId("b"), slotType: stInt),
      SlotDecl(id: SlotId("af"), slotType: stFloat),
      SlotDecl(id: SlotId("bf"), slotType: stFloat)
    ],
    channels: @[
      ChannelDef(id: ChannelId("bcast"), semantics: csBroadcast, capacity: 1),
      ChannelDef(id: ChannelId("ctrl"), semantics: csDirect)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(id: NodeId("wA"), category: ncLlm, factoryId: "rngWorker"),
      NodeDef(id: NodeId("wB"), category: ncLlm, factoryId: "rngWorker"),
      NodeDef(id: NodeId("finish"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("wA"), kind: mkControl, channelId: ChannelId("bcast")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("wB"), kind: mkControl, channelId: ChannelId("bcast")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("wA"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ctrl")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("wB"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ctrl"))
    ]
  )
  let rngReg: NodeRegistry = @[
    ("rngWorker", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      # Asymmetric spin so wB finishes before wA under concurrentExecutor
      if $ctx.node.id == "wA":
        var acc = 0
        for k in 0 ..< 50000:
          acc = acc + (k and 1)
        discard acc
      let ri = ctx.rng.nextInt(1_000_000)
      let rf = ctx.rng.nextFloat()
      let intSlot = if $ctx.node.id == "wA": SlotId("a") else: SlotId("b")
      let fltSlot = if $ctx.node.id == "wA": SlotId("af") else: SlotId("bf")
      result = NodeOutcome(
        deltas: @[
          Delta(slotId: intSlot, op: doSet, value: %ri),
          Delta(slotId: fltSlot, op: doSet, value: %rf)
        ],
        outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "fin-" & $ctx.node.id,
          kind: mkControl, channelId: ChannelId("ctrl"), fromNode: ctx.node.id,
          toNode: some(NodeId("finish")), payload: newJObject())]
      )
    ))
  ]
  let rngSeq = runGraph(rngGraph, rngReg, RunConfig(runId: RunId("rng"), executor: sequentialExecutor()))
  let rngConc = runGraph(rngGraph, rngReg, RunConfig(runId: RunId("rng"), executor: concurrentExecutor(2)))
  check(rngSeq.status == rsCompleted and rngConc.status == rsCompleted)
  check(toCanonicalJsonString(stateToJson(rngSeq.finalState)) ==
        toCanonicalJsonString(stateToJson(rngConc.finalState)))
  check(toCanonicalJsonString(traceToJson(rngSeq.trace)) ==
        toCanonicalJsonString(traceToJson(rngConc.trace)))

  # Regression: directControlRouter csBroadcast per-subscriber capacity enforcement
  var dRouter = directControlRouter()
  check(dRouter.init(rngGraph).isNone)
  check(dRouter.admit(Envelope(schemaVersion: CurrentSchemaVersion, id: "bc1", kind: mkControl,
    channelId: ChannelId("bcast"), fromNode: NodeId("start"), payload: newJObject())).ok)
  let bcFull = dRouter.admit(Envelope(schemaVersion: CurrentSchemaVersion, id: "bc2", kind: mkControl,
    channelId: ChannelId("bcast"), fromNode: NodeId("start"), payload: newJObject()))
  check(not bcFull.ok)
  check(bcFull.error.get().code == "errChannelFull")

  # C1 standalone: validatePayload & directControlRouter contract rejection preserving envelope
  let pc = makeContract(pNode(pvtObject,
    required = [("score", pNode(pvtInt, minVal = some(1.0), maxVal = some(10.0)))],
    optional = [("tag", pNode(pvtString, enumVals = ["alpha", "beta"]))]
  ))
  check(validatePayload(pc, %*{"score": 5, "tag": "alpha"}).isNone)
  let badP = validatePayload(pc, %*{"score": 99})
  check(badP.isSome and badP.get().kind == ekContract and badP.get().code == "errPayloadContract")
  var cGraph = rngGraph
  cGraph.edges[2].payloadContract = some(pc)
  check(dRouter.init(cGraph).isNone)
  let rej = dRouter.admit(Envelope(schemaVersion: CurrentSchemaVersion, id: "c-rej", kind: mkControl,
    channelId: ChannelId("ctrl"), fromNode: NodeId("wA"), toNode: some(NodeId("finish")),
    payload: %*{"score": 99}))
  check(not rej.ok)
  check(rej.error.get().code == "errPayloadContract")
  check(rej.error.get().meta["envelope"]["id"].getStr() == "c-rej")

  # C-VER-1 & C2 standalone: ekStale, strict 1.0 rejecting 1.1, lease acquire/expiry with Clock
  check(parseErrorKind("stale") == some(ekStale))
  check(checkSchemaVersion(%*{"schemaVersion": "1.0"}).isNone)
  check(checkSchemaVersion(%*{"schemaVersion": "1.1"}).isNone)
  let strict10 = checkStrictSchemaVersion(%*{"schemaVersion": "1.1"}, "1.0")
  check(strict10.isSome and strict10.get().code == "errUnsupportedSchemaVersion")

  var simNow = 1000'i64
  let memLs = newMemoryLeaseStore()
  let aid = ActivationId(runId: RunId("r-core"), nodeId: NodeId("n1"), branch: "step-0", attempt: 0)
  let acq1 = acquireActivationLease(memLs, aid, simNow, 500'i64)
  check(acq1.ok and acq1.lease.epoch == 1'i64)
  let acqBusy = acquireActivationLease(memLs, aid, simNow + 100'i64, 500'i64)
  check(not acqBusy.ok and acqBusy.err.get().code == "errLeaseRefused")
  simNow = simNow + 600'i64
  let acq2 = acquireActivationLease(memLs, aid, simNow, 500'i64)
  check(acq2.ok and acq2.lease.epoch == 2'i64)
  let relStale = verifyAndReleaseLease(memLs, acq1.lease, simNow)
  check(relStale.isSome and relStale.get().kind == ekStale and relStale.get().code == "errStaleEpoch")
  let relOk = verifyAndReleaseLease(memLs, acq2.lease, simNow + 50'i64)
  check(relOk.isNone)

  # C7 + C8 standalone: validateGraph with joins + subgraphs, runtime JoinCoordinator, skipAccountingWrap, and point:nodeId interrupt
  var negWaitG = rngGraph
  negWaitG.channels[0].queueWaitMs = -5
  let nwVal = validateGraph(negWaitG)
  check(not nwVal.ok and nwVal.issues[0].code == "errInvalidQueueWaitMs")

  var badJoinB = newGraphBuilder("bad_join", "Bad Join", maxSteps = 8)
  badJoinB.addChannel("ch", csDirect)
  badJoinB.addNode(NodeDef(id: NodeId("s"), category: ncStart))
  badJoinB.addNode(NodeDef(id: NodeId("a"), category: ncLlm, factoryId: "f"))
  badJoinB.addNode(NodeDef(id: NodeId("m"), category: ncMerge, factoryId: "m",
    config: %*{"joinPolicy": "quorum", "quorum": 3}))
  badJoinB.addNode(NodeDef(id: NodeId("e"), category: ncEnd))
  badJoinB.addEdge("e1", "s", "a", mkControl, "ch")
  badJoinB.addEdge("e2", "a", "m", mkData, "ch")
  badJoinB.addEdge("e3", "m", "e", mkControl, "ch")
  let bjVal = badJoinB.buildValidated()
  check(bjVal.issues.len > 0)

  var subChildB = newGraphBuilder("sub_c", "Child", maxSteps = 8)
  subChildB.addSlot("p_out", stString)
  subChildB.addChannel("ch", csDirect)
  subChildB.addNode(NodeDef(id: NodeId("cs"), category: ncStart))
  subChildB.addNode(NodeDef(id: NodeId("cw"), category: ncLlm, factoryId: "f", writes: @[SlotId("p_out")]))
  subChildB.addNode(NodeDef(id: NodeId("ce"), category: ncEnd))
  subChildB.addEdge("ce1", "cs", "cw", mkControl, "ch")
  subChildB.addEdge("ce2", "cw", "ce", mkData, "ch")
  var subParentB = newGraphBuilder("sub_p", "Parent", maxSteps = 12)
  subParentB.addSlot("p_out", stString)
  subParentB.addChannel("ch", csDirect)
  subParentB.addNode(NodeDef(id: NodeId("ps"), category: ncStart))
  subParentB.addSubgraphNode("sub_n", "Sub", "s1", subChildB.build(),
    writes = @[SlotId("p_out")])
  subParentB.addNode(NodeDef(id: NodeId("pe"), category: ncEnd))
  subParentB.addEdge("pe1", "ps", "sub_n", mkControl, "ch")
  subParentB.addEdge("pe2", "sub_n", "pe", mkData, "ch")
  check(subParentB.buildValidated().issues.len == 0)

  var fsB = newGraphBuilder("fs_rt", "First Success Runtime", maxSteps = 12)
  fsB.addSlot("winner", stString)
  fsB.addChannel("bc", csBroadcast)
  fsB.addChannel("dir", csDirect)
  fsB.addNode(NodeDef(id: NodeId("start"), category: ncStart))
  fsB.addNode(NodeDef(id: NodeId("fast"), category: ncLlm, factoryId: "fast"))
  fsB.addNode(NodeDef(id: NodeId("slow_a"), category: ncTool, factoryId: "slowA"))
  fsB.addNode(NodeDef(id: NodeId("slow_b"), category: ncLlm, factoryId: "slowB"))
  fsB.addNode(NodeDef(id: NodeId("m"), category: ncMerge, factoryId: "m",
    writes: @[SlotId("winner")], config: %*{"joinPolicy": "first_success"}))
  fsB.addNode(NodeDef(id: NodeId("finish"), category: ncEnd))
  fsB.addEdge("e1", "start", "fast", mkControl, "bc")
  fsB.addEdge("e2", "start", "slow_a", mkControl, "bc")
  fsB.addEdge("e3", "slow_a", "slow_b", mkControl, "dir")
  fsB.addEdge("e4", "fast", "m", mkData, "dir")
  fsB.addEdge("e5", "slow_b", "m", mkData, "dir")
  fsB.addEdge("e6", "m", "finish", mkControl, "dir")
  let fsG = fsB.build()
  let fsReg: NodeRegistry = @[
    ("fast", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      result = NodeOutcome(outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "fast-m",
        kind: mkData, channelId: ChannelId("dir"), fromNode: ctx.node.id, toNode: some(NodeId("m")),
        payload: %*{"val": "fast"})])
    )),
    ("slowA", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      result = NodeOutcome(outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "sa-sb",
        kind: mkControl, channelId: ChannelId("dir"), fromNode: ctx.node.id, toNode: some(NodeId("slow_b")),
        payload: newJObject())])
    )),
    ("slowB", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      discard ctx
      doAssert false, "cancelled slow_b must never execute"
      result = NodeOutcome()
    )),
    ("m", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let w = ctx.inbox[0].payload["val"].getStr()
      result = NodeOutcome(
        deltas: @[Delta(slotId: SlotId("winner"), op: doSet, value: %w)],
        outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "m-end",
          kind: mkControl, channelId: ChannelId("dir"), fromNode: ctx.node.id, toNode: some(NodeId("finish")),
          payload: newJObject())]
      )
    ))
  ]
  let fsEvs = new(seq[StreamEvent])
  let fsRes = runGraph(fsG, fsReg, RunConfig(runId: RunId("fs-core"), eventSink: newMemoryEventSink(fsEvs)))
  check(fsRes.status == rsCompleted)
  check(fsRes.finalState.getSlot(SlotId("winner")).get().getStr() == "fast")
  var cancelCnt = 0
  var lateErrCnt = 0
  for ev in fsEvs[]:
    if ev.kind == sekBarrierDecision and ev.status == "cancelled": inc cancelCnt
    if ev.kind == sekError and ev.status == "rejected": inc lateErrCnt
  check(cancelCnt >= 1 and lateErrCnt >= 1)

  # T3-14 standalone: onBranchNodeFailure on direct branch absorbed under jpFirstSuccess
  var t314B = newGraphBuilder("t314_rt", "T3-14 Runtime", maxSteps = 12)
  t314B.addSlot("winner", stString)
  t314B.addChannel("bc", csBroadcast)
  t314B.addChannel("dir", csDirect)
  t314B.addNode(NodeDef(id: NodeId("start"), category: ncStart))
  t314B.addNode(NodeDef(id: NodeId("b_fail"), category: ncSubgraph, factoryId: "failBranch"))
  t314B.addNode(NodeDef(id: NodeId("b_ok"), category: ncLlm, factoryId: "okBranch"))
  t314B.addNode(NodeDef(id: NodeId("m"), category: ncMerge, factoryId: "m",
    writes: @[SlotId("winner")], config: %*{"joinPolicy": "first_success"}))
  t314B.addNode(NodeDef(id: NodeId("finish"), category: ncEnd))
  t314B.addEdge("e1", "start", "b_fail", mkControl, "bc")
  t314B.addEdge("e2", "start", "b_ok", mkControl, "bc")
  t314B.addEdge("e3", "b_fail", "m", mkData, "dir")
  t314B.addEdge("e4", "b_ok", "m", mkData, "dir")
  t314B.addEdge("e5", "m", "finish", mkControl, "dir")
  let t314Reg: NodeRegistry = @[
    ("failBranch", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      discard ctx
      result = NodeOutcome(err: some(makeError(ekNode, "errBranchBoom", "branch failed")))
    )),
    ("okBranch", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      result = NodeOutcome(outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "ok-m",
        kind: mkData, channelId: ChannelId("dir"), fromNode: ctx.node.id, toNode: some(NodeId("m")),
        payload: %*{"val": "fast"})])
    )),
    ("m", fsReg[3].runner)
  ]
  let absorbRes = runGraph(t314B.build(), t314Reg, RunConfig(runId: RunId("fs-absorb")))
  check(absorbRes.status == rsCompleted)
  check(absorbRes.finalState.getSlot(SlotId("winner")).get().getStr() == "fast")

  # skipAccountingWrap & shouldInterruptAt point:nodeId
  let accEvs = new(seq[StreamEvent])
  let ledger = newMemoryAccountingLedger(some(100_000'i64))
  let wrapEvs = newMemoryEventSink(accEvs)
  let accRes = runGraph(midGraph, midReg, RunConfig(
    runId: RunId("acc-skip"),
    accountingSink: some(ledger.asSink()),
    skipAccountingWrap: true,
    eventSink: wrapEvs,
    interruptAt: "post_barrier:step1"
  ))
  check(accRes.status == rsRunning)
  check(accRes.lastCheckpoint.isSome and accRes.lastCheckpoint.get().completedNodes == @[NodeId("start"), NodeId("step1")])
  var acctEventCount = 0
  for ev in accEvs[]:
    if ev.kind in {sekAccountingReserve, sekAccountingSettle, sekAccountingUnknown, sekAccountingReleaseBeforeSend}:
      inc acctEventCount
  check(acctEventCount == 0)

  # subgraphInterrupted & resumeSubgraphCheckpoint persistence in Checkpoint.meta
  let subHostG = subParentB.build()
  let subHostReg: NodeRegistry = @[
    ("subgraph", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      if ctx.resumeSubgraphCheckpoint.isNone:
        result = NodeOutcome(
          subgraphCheckpoint: some(%*{"subgraphId": "s1", "marker": "mid"}),
          subgraphInterrupted: true
        )
      else:
        check(ctx.resumeSubgraphCheckpoint.get()["marker"].getStr() == "mid")
        result = NodeOutcome(
          deltas: @[Delta(slotId: SlotId("p_out"), op: doSet, value: %"sub-resumed")],
          outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "sub-done",
            kind: mkData, channelId: ChannelId("ch"), fromNode: ctx.node.id,
            toNode: some(NodeId("pe")), payload: %*{"ok": true})]
        )
    ))
  ]
  let subPaused = runGraph(subHostG, subHostReg, RunConfig(runId: RunId("sub-int"), interruptAt: "post_barrier:cw"))
  check(subPaused.status == rsRunning and subPaused.lastCheckpoint.isSome)
  check(subPaused.lastCheckpoint.get().meta["subgraphCheckpoints"]["sub_n"]["marker"].getStr() == "mid")
  let subResumed = runGraph(subHostG, subHostReg, RunConfig(runId: RunId("sub-int"), resumeFrom: subPaused.lastCheckpoint))
  check(subResumed.status == rsCompleted)
  check(subResumed.finalState.getSlot(SlotId("p_out")).get().getStr() == "sub-resumed")
