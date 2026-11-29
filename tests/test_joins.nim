## Suite de tests unitaires pour C7 : politiques de jointure, reçus d'annulation et attente bornée csQueue.
import std/[unittest, json, options]
import ../src/core/[ids, types, graph, joins, runtime, events]
import ../src/channels/[channels, queue_wait]

proc mkNode(id: string, cat: NodeCategory, cfg: JsonNode = nil): NodeDef =
  result = NodeDef(id: NodeId(id), category: cat, factoryId: (if cat in {ncStart, ncEnd}: "" else: "f"), config: cfg)

proc mkEdge(id, fn, tn: string, kind: MessageKind, ch: string): EdgeDef =
  result = EdgeDef(id: EdgeId(id), fromNode: NodeId(fn), toNode: NodeId(tn),
    kind: kind, channelId: ChannelId(ch), isErrorEdge: (kind == mkError))

proc mkEnv(id, fn, ch: string, kind: MessageKind = mkData, step: int = 1, toN: string = ""): Envelope =
  result = Envelope(
    schemaVersion: CurrentSchemaVersion,
    id: id,
    kind: kind,
    channelId: ChannelId(ch),
    fromNode: NodeId(fn),
    toNode: (if toN.len > 0: some(NodeId(toN)) else: none(NodeId)),
    step: step,
    payload: (if kind == mkError: %*{"code": "errTool", "message": "boom"} else: %*{"from": fn})
  )

proc makeDiamondGraph(policyCfg: JsonNode, qWaitMs: int = 0, slowHops: bool = true): GraphDef =
  var nodes = @[
    mkNode("start", ncStart),
    mkNode("fast_1", ncLlm),
    mkNode("merge_node", ncMerge, policyCfg),
    mkNode("end", ncEnd)
  ]
  var edges = @[
    mkEdge("e_s_f1", "start", "fast_1", mkControl, "ch_bc"),
    mkEdge("e_f1_m", "fast_1", "merge_node", mkData, "ch_bar"),
    mkEdge("e_m_e", "merge_node", "end", mkControl, "ch_dir")
  ]
  if slowHops:
    for idx in [2, 3, 4]:
      let a = "slow_" & $idx & "a"
      let b = "slow_" & $idx & "b"
      let c = "slow_" & $idx & "c"
      nodes.add(mkNode(a, ncTool)); nodes.add(mkNode(b, ncTool)); nodes.add(mkNode(c, ncLlm))
      edges.add(mkEdge("e_s_" & $idx, "start", a, mkControl, "ch_bc"))
      edges.add(mkEdge("e_" & $idx & "ab", a, b, mkControl, "ch_dir"))
      edges.add(mkEdge("e_" & $idx & "bc", b, c, mkControl, "ch_dir"))
      edges.add(mkEdge("e_" & $idx & "m", c, "merge_node", mkData, "ch_bar"))
  else:
    for idx in [2, 3, 4]:
      let b = "b" & $idx
      nodes.add(mkNode(b, ncLlm))
      edges.add(mkEdge("e_s_" & $idx, "start", b, mkControl, "ch_bc"))
      edges.add(mkEdge("e_" & $idx & "m", b, "merge_node", mkData, "ch_bar"))
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "g_diamond",
    entryNode: NodeId("start"),
    maxSteps: 16,
    channels: @[
      ChannelDef(id: ChannelId("ch_bc"), semantics: csBroadcast),
      ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect),
      ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier),
      ChannelDef(id: ChannelId("ch_q"), semantics: csQueue, capacity: 1, queueWaitMs: qWaitMs)
    ],
    nodes: nodes,
    edges: edges
  )

suite "C7 Joins & Bounded csQueue":
  test "JoinPolicy parsing, branch counting, validation, and barrierReleaseThreshold (C7.1)":
    check(parseJoinPolicy("all_required") == some(jpAllRequired))
    check(parseJoinPolicy("quorum") == some(jpQuorum))
    check(parseJoinPolicy("first_success") == some(jpFirstSuccess))
    check(parseJoinPolicy("majority").isNone)

    let validG = makeDiamondGraph(%*{"joinPolicy": "quorum", "quorum": 2})
    check(validateJoinPolicies(validG).len == 0)
    check(incomingJoinBranchCount(validG, NodeId("merge_node")) == 4)

    var dedupG = validG
    dedupG.edges.add(mkEdge("e_f1_err", "fast_1", "merge_node", mkError, "ch_dir"))
    check(incomingJoinBranchCount(dedupG, NodeId("merge_node")) == 4)

    for badCfg in [
      %*{"joinPolicy": "majority"},
      %*{"joinPolicy": 42},
      %*{"joinPolicy": "quorum"},
      %*{"joinPolicy": "quorum", "quorum": 0},
      %*{"joinPolicy": "quorum", "quorum": -2},
      %*{"joinPolicy": "quorum", "quorum": "2"},
      %*{"joinPolicy": "quorum", "quorum": 5}
    ]:
      let bg = makeDiamondGraph(badCfg)
      check(validateJoinPolicies(bg).len > 0)

    let barCh = ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier)
    check(barrierReleaseThreshold(makeDiamondGraph(%*{"joinPolicy": "all_required"}), barCh, 4) == 4)
    check(barrierReleaseThreshold(makeDiamondGraph(%*{"joinPolicy": "first_success"}), barCh, 4) == 1)
    check(barrierReleaseThreshold(makeDiamondGraph(%*{"joinPolicy": "quorum", "quorum": 2}), barCh, 4) == 1)

  test "ChannelDef.queueWaitMs JSON omit-when-zero parity and fail-closed validation (C7.5, AC8.1)":
    let chZero = ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect, capacity: 0,
      allowedKinds: @[mkControl, mkData, mkError], meta: newJObject())
    let jZero = channelDefToJson(chZero)
    check(not jZero.hasKey("queueWaitMs"))
    check(toCanonicalJsonString(jZero) == """{"allowedKinds":["control","data","error"],"capacity":0,"id":"ch_direct","meta":{},"semantics":"direct"}""")

    let chWait = ChannelDef(id: ChannelId("ch_q"), semantics: csQueue, capacity: 2, queueWaitMs: 2500,
      allowedKinds: @[mkData], meta: newJObject())
    let jWait = channelDefToJson(chWait)
    check(jWait.hasKey("queueWaitMs") and jWait["queueWaitMs"].getInt() == 2500)
    let decOk = channelDefFromJson(jWait)
    check(decOk.issue.isNone and decOk.channel.queueWaitMs == 2500)

    for badVal in [%(-1), %"500", %true, newJNull()]:
      let badCh = %*{"id": "ch_q", "semantics": "queue", "capacity": 1, "queueWaitMs": badVal}
      let decBad = channelDefFromJson(badCh)
      check(decBad.issue.isSome and decBad.issue.get().code == "errInvalidQueueWaitMs")

  test "first_success resolves early, emits cancel receipts, and rejects late arrivals (AC7.1, AC7.2)":
    let g = makeDiamondGraph(%*{"joinPolicy": "first_success"})
    var coord = initJoinCoordinator(g)

    let step1Delivs = @[
      (nodeId: NodeId("merge_node"), envelopes: @[mkEnv("m-f1", "fast_1", "ch_bar", mkData, 1, "merge_node")]),
      (nodeId: NodeId("slow_2b"), envelopes: @[mkEnv("m-2a", "slow_2a", "ch_dir", mkControl, 1, "slow_2b")]),
      (nodeId: NodeId("slow_3b"), envelopes: @[mkEnv("m-3a", "slow_3a", "ch_dir", mkControl, 1, "slow_3b")]),
      (nodeId: NodeId("slow_4b"), envelopes: @[mkEnv("m-4a", "slow_4a", "ch_dir", mkControl, 1, "slow_4b")])
    ]
    let dRes = coord.onDeliveries(step1Delivs, 1)
    check(dRes.resolution.readyMerges.len == 1)
    check(dRes.resolution.readyMerges[0].nodeId == NodeId("merge_node"))
    check(dRes.resolution.readyMerges[0].envelopes.len == 1)
    check(dRes.resolution.cancelReceipts.len == 3)
    check(dRes.resolution.lateRejections.len == 3)
    check(dRes.filteredDeliveries.len == 1 and dRes.filteredDeliveries[0].nodeId == NodeId("merge_node"))
    check(not coord.isNodeCancelled(NodeId("fast_1")))
    for cn in ["slow_2a", "slow_2b", "slow_2c", "slow_3a", "slow_3b", "slow_3c", "slow_4a", "slow_4b", "slow_4c"]:
      check(coord.isNodeCancelled(NodeId(cn)))

    let pubErr = coord.checkLatePublication(NodeId("slow_2b"), 2)
    check(pubErr.isSome and pubErr.get().code == "errJoinCancelledLateArrival")

    let lateMerge = coord.onDeliveries(@[
      (nodeId: NodeId("merge_node"), envelopes: @[mkEnv("m-late", "slow_2c", "ch_bar", mkData, 3, "merge_node")])
    ], 3)
    check(lateMerge.filteredDeliveries.len == 0)
    check(lateMerge.resolution.lateRejections.len == 1)
    check(lateMerge.resolution.lateRejections[0].error.code == "errJoinCancelledLateArrival")

    let snap = joinCoordinatorToJson(coord)
    let rest = joinCoordinatorFromJson(g, snap)
    check(rest.err.isNone)
    check(toCanonicalJsonString(joinCoordinatorToJson(rest.coord)) == toCanonicalJsonString(snap))

  test "quorum(2) succeeds at 2, fails early when unreachable, and all_required aborts on failure (AC7.4, C7.2)":
    let qg = makeDiamondGraph(%*{"joinPolicy": "quorum", "quorum": 2}, slowHops = false)
    var qCoord = initJoinCoordinator(qg)
    let r1 = qCoord.onDeliveries(@[
      (nodeId: NodeId("merge_node"), envelopes: @[mkEnv("q1", "fast_1", "ch_bar", mkData, 1, "merge_node")])
    ], 1)
    check(r1.filteredDeliveries.len == 0 and qCoord.hasUnresolvedJoin())
    let r2 = qCoord.onDeliveries(@[
      (nodeId: NodeId("merge_node"), envelopes: @[mkEnv("q2", "b2", "ch_bar", mkData, 2, "merge_node")])
    ], 2)
    check(r2.filteredDeliveries.len == 1 and r2.filteredDeliveries[0].envelopes.len == 2)
    check(r2.resolution.cancelReceipts.len == 2)

    var failQ = initJoinCoordinator(qg)
    let rf = failQ.onDeliveries(@[
      (nodeId: NodeId("merge_node"), envelopes: @[
        mkEnv("e1", "fast_1", "ch_dir", mkError, 1, "merge_node"),
        mkEnv("e2", "b2", "ch_dir", mkError, 1, "merge_node"),
        mkEnv("e3", "b3", "ch_dir", mkError, 1, "merge_node")
      ])
    ], 1)
    check(rf.resolution.failedMerges.len == 1)
    check(rf.resolution.failedMerges[0].error.code == "errJoinQuorumUnreachable")
    check(failQ.isNodeCancelled(NodeId("b4")))

    let ag = makeDiamondGraph(%*{"joinPolicy": "all_required"}, slowHops = false)
    var aCoord = initJoinCoordinator(ag)
    let ra = aCoord.onDeliveries(@[
      (nodeId: NodeId("merge_node"), envelopes: @[
        mkEnv("ok1", "fast_1", "ch_bar", mkData, 1, "merge_node"),
        mkEnv("err2", "b2", "ch_dir", mkError, 1, "merge_node")
      ])
    ], 1)
    check(ra.filteredDeliveries.len == 0)
    check(ra.resolution.failedMerges.len == 1 and ra.resolution.failedMerges[0].error.code == "errJoinAllRequiredFailed")

    # T3-14: branch node failure without mkError edge handled cleanly under first_success
    let fsG = makeDiamondGraph(%*{"joinPolicy": "first_success"}, slowHops = false)
    var fsCoord = initJoinCoordinator(fsG)
    let bfRes = fsCoord.onBranchNodeFailure(NodeId("b2"), 1, makeError(ekNode, "errSubgraphFailed", "missing_nonexistent.txt"))
    check(bfRes.handled and bfRes.resolution.failedMerges.len == 0)
    let okAfter = fsCoord.onDeliveries(@[
      (nodeId: NodeId("merge_node"), envelopes: @[mkEnv("ok-f1", "fast_1", "ch_bar", mkData, 2, "merge_node")])
    ], 2)
    check(okAfter.filteredDeliveries.len == 1 and okAfter.resolution.readyMerges.len == 1)

  test "csQueue bounded wait drains across steps and times out fail-closed via injected Clock (C7.5, AC7.3)":
    var nowVal = 100'i64
    let simClock = Clock(nowMs: proc(): int64 {.gcsafe.} = result = nowVal)
    let g = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_queue_wait",
      entryNode: NodeId("start"),
      maxSteps: 10,
      channels: @[ChannelDef(id: ChannelId("ch_q"), semantics: csQueue, capacity: 1, queueWaitMs: 50)],
      nodes: @[
        mkNode("start", ncStart), mkNode("p1", ncLlm), mkNode("p2", ncLlm), mkNode("p3", ncLlm),
        mkNode("consumer", ncMerge, %*{"joinPolicy": "all_required"}), mkNode("end", ncEnd)
      ],
      edges: @[
        mkEdge("e1", "p1", "consumer", mkData, "ch_q"),
        mkEdge("e2", "p2", "consumer", mkData, "ch_q"),
        mkEdge("e3", "p3", "consumer", mkData, "ch_q"),
        mkEdge("e4", "consumer", "end", mkControl, "ch_q")
      ]
    )
    var router = newChannelRouter(simClock)
    check(router.init(g).isNone)
    check(router.admit(mkEnv("q1", "p1", "ch_q", mkData, 1, "consumer")).ok)
    check(router.admit(mkEnv("q2", "p2", "ch_q", mkData, 1, "consumer")).ok)
    check(router.hasPending())

    nowVal = 120'i64
    let d1 = router.deliver(1)
    check(d1.error.isNone and d1.deliveries.len == 1 and d1.deliveries[0].envelopes[0].id == "q1")
    check(router.hasPending()) # q2 promoted from waitQueue into queue

    let snap = router.snapshot()
    var r2 = newChannelRouter()
    r2.setClock(simClock)
    check(r2.init(g).isNone and r2.restore(snap).isNone)
    nowVal = 140'i64
    let d2 = r2.deliver(2)
    check(d2.error.isNone and d2.deliveries.len == 1 and d2.deliveries[0].envelopes[0].id == "q2")
    check(not r2.hasPending())

    # Timeout case: 3 items, capacity=1, clock hits deadlineMs=150
    nowVal = 100'i64
    var rTo = newChannelRouter(simClock)
    check(rTo.init(g).isNone)
    check(rTo.admit(mkEnv("t1", "p1", "ch_q", mkData, 1, "consumer")).ok)
    check(rTo.admit(mkEnv("t2", "p2", "ch_q", mkData, 1, "consumer")).ok)
    check(rTo.admit(mkEnv("t3", "p3", "ch_q", mkData, 1, "consumer")).ok)
    nowVal = 150'i64
    let dTimeout = rTo.deliver(1)
    check(dTimeout.error.isSome)
    check(dTimeout.error.get().kind == ekChannel)
    check(dTimeout.error.get().code == "errChannelQueueWaitTimeout")

    # Direct queue_wait helper check (enqueueOrWait, drainWaitQueue, hasWaitPending, checkWaitTimeouts)
    var wq = WaitQueueState(items: @[])
    check(not hasWaitPending(wq))
    nowVal = 200'i64
    check(enqueueOrWait(wq, NodeId("consumer"), EdgeId("e1"), mkEnv("wq1", "p1", "ch_q"), simClock, 10, 1).isNone)
    check(hasWaitPending(wq))
    check(checkWaitTimeouts(wq, ChannelId("ch_q"), simClock, 1).isNone)
    nowVal = 210'i64
    check(checkWaitTimeouts(wq, ChannelId("ch_q"), simClock, 2).isSome)
    check(drainWaitQueue(wq, 1).len == 1 and not hasWaitPending(wq))

    # Early barrier release via ChannelRouter for jpFirstSuccess
    let bg = makeDiamondGraph(%*{"joinPolicy": "first_success"})
    var br = newChannelRouter(simClock)
    check(br.init(bg).isNone)
    check(br.admit(mkEnv("b1", "fast_1", "ch_bar", mkData, 1, "merge_node")).ok)
    let bd = br.deliver(1)
    check(bd.error.isNone and bd.deliveries.len == 1 and bd.deliveries[0].envelopes.len == 1)

  test "Regression Defect 1: first_success cancels slow hop-2 nodes sorted < merge without delivering (C7.3, AC7.2)":
    proc runDefect1() =
      var nodes = @[mkNode("start", ncStart), mkNode("fast_1", ncLlm),
        mkNode("merge", ncMerge, %*{"joinPolicy": "first_success"}), mkNode("end", ncEnd)]
      var edges = @[mkEdge("esf", "start", "fast_1", mkControl, "ch_bc"),
        mkEdge("efm", "fast_1", "merge", mkData, "ch_bar"),
        mkEdge("eme", "merge", "end", mkControl, "ch_dir")]
      for ch in ["a", "b", "c"]:
        let n1 = "a_slow_" & ch & "1"; let n2 = "a_slow_" & ch & "2"
        nodes.add(mkNode(n1, ncTool)); nodes.add(mkNode(n2, ncLlm))
        edges.add(mkEdge("es" & ch, "start", n1, mkControl, "ch_bc"))
        edges.add(mkEdge("e12" & ch, n1, n2, mkControl, "ch_dir"))
        edges.add(mkEdge("em" & ch, n2, "merge", mkData, "ch_bar"))
      let g = GraphDef(schemaVersion: CurrentSchemaVersion, id: "g_alpha_cancel",
        entryNode: NodeId("start"), maxSteps: 16, channels: @[
          ChannelDef(id: ChannelId("ch_bc"), semantics: csBroadcast),
          ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect),
          ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier)
        ], nodes: nodes, edges: edges)
      var coord = initJoinCoordinator(g)
      let unitRes = coord.onDeliveries(@[
        (nodeId: NodeId("a_slow_a2"), envelopes: @[mkEnv("u-a", "a_slow_a1", "ch_dir", mkControl, 1, "a_slow_a2")]),
        (nodeId: NodeId("a_slow_b2"), envelopes: @[mkEnv("u-b", "a_slow_b1", "ch_dir", mkControl, 1, "a_slow_b2")]),
        (nodeId: NodeId("a_slow_c2"), envelopes: @[mkEnv("u-c", "a_slow_c1", "ch_dir", mkControl, 1, "a_slow_c2")]),
        (nodeId: NodeId("merge"), envelopes: @[mkEnv("u-f", "fast_1", "ch_bar", mkData, 1, "merge")])
      ], 1)
      check(unitRes.filteredDeliveries.len == 1 and unitRes.filteredDeliveries[0].nodeId == NodeId("merge"))
      check(unitRes.resolution.cancelReceipts.len == 3 and unitRes.resolution.lateRejections.len == 3)

      let slow2Calls = new(int); let evs = new(seq[StreamEvent])
      let reg: NodeRegistry = @[("f", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        let nid = $ctx.node.id
        if nid == "fast_1":
          result = NodeOutcome(outbound: @[mkEnv("f-o", nid, "ch_bar", mkData, ctx.step, "merge")])
        elif nid in ["a_slow_a1", "a_slow_b1", "a_slow_c1"]:
          result = NodeOutcome(outbound: @[mkEnv("s1-" & nid, nid, "ch_dir", mkControl, ctx.step, nid[0 .. ^2] & "2")])
        elif nid in ["a_slow_a2", "a_slow_b2", "a_slow_c2"]:
          slow2Calls[] = slow2Calls[] + 1
          result = NodeOutcome(outbound: @[mkEnv("s2-" & nid, nid, "ch_bar", mkData, ctx.step, "merge")])
        else:
          result = NodeOutcome(outbound: @[mkEnv("m-o", nid, "ch_dir", mkControl, ctx.step, "end")])
      ))]
      let runRes = runGraph(g, reg, RunConfig(
        runId: RunId("reg-d1"), channelRouter: some(newChannelRouter()), eventSink: newMemoryEventSink(evs)
      ))
      check(runRes.status == rsCompleted and slow2Calls[] == 0)
      var delivSlow2, cancelEv, rejectedErr = 0
      for ev in evs[]:
        if ev.kind == sekEnvelopeDelivered and $ev.nodeId in ["a_slow_a2", "a_slow_b2", "a_slow_c2"]: inc delivSlow2
        elif ev.kind == sekBarrierDecision and ev.status == "cancelled": inc cancelEv
        elif ev.kind == sekError and ev.status == "rejected" and ev.payload.hasKey("code") and ev.payload["code"].getStr() == "errJoinCancelledLateArrival": inc rejectedErr
      check(delivSlow2 == 0 and cancelEv == 3 and rejectedErr == 3)
    runDefect1()

  test "Regression Defect 2: csBarrier with mkError edges fails quorum(2) before hop-2 executes (AC7.4)":
    proc runDefect2() =
      let g = GraphDef(
        schemaVersion: CurrentSchemaVersion, id: "g_bar_mkerr_quorum", entryNode: NodeId("start"), maxSteps: 16,
        channels: @[
          ChannelDef(id: ChannelId("ch_bc"), semantics: csBroadcast),
          ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect),
          ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier)
        ],
        nodes: @[
          mkNode("start", ncStart), mkNode("b1", ncTool), mkNode("b2", ncTool), mkNode("b3", ncTool),
          mkNode("b4_1", ncTool), mkNode("b4_2", ncLlm),
          mkNode("merge", ncMerge, %*{"joinPolicy": "quorum", "quorum": 2}), mkNode("end", ncEnd)
        ],
        edges: @[
          mkEdge("es1", "start", "b1", mkControl, "ch_bc"), mkEdge("es2", "start", "b2", mkControl, "ch_bc"),
          mkEdge("es3", "start", "b3", mkControl, "ch_bc"), mkEdge("es4", "start", "b4_1", mkControl, "ch_bc"),
          mkEdge("e1m", "b1", "merge", mkError, "ch_bar"), mkEdge("e2m", "b2", "merge", mkError, "ch_bar"),
          mkEdge("e3m", "b3", "merge", mkError, "ch_bar"), mkEdge("e412", "b4_1", "b4_2", mkControl, "ch_dir"),
          mkEdge("e42m", "b4_2", "merge", mkData, "ch_bar"), mkEdge("eme", "merge", "end", mkControl, "ch_dir")
        ]
      )
      let hop2Calls = new(int); let evs = new(seq[StreamEvent])
      let reg: NodeRegistry = @[("f", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        let nid = $ctx.node.id
        if nid in ["b1", "b2", "b3"]:
          result = NodeOutcome(err: some(makeError(ekNode, "errBranchBoom", "boom", ctx.node.id, ctx.step)))
        elif nid == "b4_1":
          result = NodeOutcome(outbound: @[mkEnv("b4-1-2", nid, "ch_dir", mkControl, ctx.step, "b4_2")])
        elif nid == "b4_2":
          hop2Calls[] = hop2Calls[] + 1
          result = NodeOutcome(outbound: @[mkEnv("b4-2-m", nid, "ch_bar", mkData, ctx.step, "merge")])
        else:
          result = NodeOutcome(outbound: @[mkEnv("m-end", nid, "ch_dir", mkControl, ctx.step, "end")])
      ))]
      let runRes = runGraph(g, reg, RunConfig(
        runId: RunId("reg-d2"), channelRouter: some(newChannelRouter()), eventSink: newMemoryEventSink(evs)
      ))
      check(runRes.status == rsFailed and runRes.error.isSome and runRes.error.get().code == "errJoinQuorumUnreachable")
      check(hop2Calls[] == 0)
      var delivB42, cancelEv, rejectedB42, releasedEv = 0
      for ev in evs[]:
        if ev.kind == sekEnvelopeDelivered and ev.nodeId == NodeId("b4_2"): inc delivB42
        elif ev.kind == sekBarrierDecision and ev.status == "cancelled": inc cancelEv
        elif ev.kind == sekBarrierDecision and ev.status == "released": inc releasedEv
        elif ev.kind == sekError and ev.status == "rejected" and ev.payload.hasKey("code") and ev.payload["code"].getStr() == "errJoinCancelledLateArrival": inc rejectedB42
      check(delivB42 == 0 and cancelEv >= 1 and rejectedB42 >= 1 and releasedEv >= 1)
    runDefect2()
