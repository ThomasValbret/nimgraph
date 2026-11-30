## Suite de tests C7 : politiques de jointure, quorum, first_success et reçus d'annulation (AC7.1-AC7.4, C7.1-C7.2).
import std/[unittest, json, options]
import ../src/core/[ids, types, graph, joins]
import joins_test_support

suite "C7 Join Policies & Cancel Receipts (AC7.1, AC7.2, AC7.4)":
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
