## Suite de tests C4 : validation 1.1, reprise, J03 unknownEffects et points de fragilité (AC4.1-AC4.2, SI-12).
import std/[unittest, json, options]
import core/[ids, types, state, checkpoint, resume]
import checkpoint_resume_test_support

suite "C4 Checkpoint Resume Logic & J03 (AC4.1, AC4.2)":
  test "1.1 missing/corrupt fields and closed enum validation fail closed":
    let valid11 = checkpointToJson(Checkpoint(
      schemaVersion: "1.1",
      runId: RunId("r11"),
      graphId: "g_c4_unit",
      step: 1,
      nextSeq: 2,
      state: %*{"schemaVersion": "1.1", "version": 0, "slots": {"prompt": "go"}},
      readyNodes: @[NodeId("step_a")],
      channelStates: %*{"schemaVersion": "1.1", "router": {"schemaVersion": "1.1", "pending": []}},
      status: rsRunning,
      meta: newJNull()
    ))

    for reqKey in ["activations", "inTransitEnvelopes", "completedAttempts", "unknownEffects"]:
      var missing = cloneJson(valid11)
      missing.delete(reqKey)
      let res = checkpointFromJson(missing)
      check(res.issue.isSome and res.issue.get().code == "errMalformedCheckpoint")

    var badStatus = cloneJson(valid11)
    badStatus["status"] = %"corrupt_status"
    check(checkpointFromJson(badStatus).issue.isSome)

    var badActType = cloneJson(valid11)
    badActType["activations"] = %123
    check(checkpointFromJson(badActType).issue.isSome)

    var badActState = cloneJson(valid11)
    badActState["activations"] = %*[{
      "activationId": {"runId": "r11", "nodeId": "step_a", "branch": "step-1", "attempt": 0},
      "epoch": 1,
      "state": "bogus_state"
    }]
    let resAct = checkpointFromJson(badActState)
    check(resAct.issue.isSome and resAct.issue.get().code == "errInvalidActivationState")

    var badUnkStatus = cloneJson(valid11)
    badUnkStatus["unknownEffects"] = %*[{
      "activationId": {"runId": "r11", "nodeId": "step_a", "branch": "step-1", "attempt": 0},
      "epoch": 1,
      "effectKind": "llm",
      "status": "guessed_ok",
      "reason": "nope"
    }]
    let resUnk = checkpointFromJson(badUnkStatus)
    check(resUnk.issue.isSome and resUnk.issue.get().code == "errInvalidExternalEffectStatus")

    var negStep = cloneJson(valid11)
    negStep["step"] = %(-1)
    check(checkpointFromJson(negStep).issue.isSome)

  test "computeGraphHash, validateResumeCheckpoint mismatch, J03 unknownEffects, collectInTransitEnvelopes, and fragility points":
    let g1 = makeResumeTestGraph(12)
    var g2 = makeResumeTestGraph(99)
    check(computeGraphHash(g1) == computeGraphHash(makeResumeTestGraph(12)))
    check(computeGraphHash(g1) != computeGraphHash(g2))

    let stRes = newState(g1.slots)
    check(stRes.err.isNone)
    let aidA = ActivationId(runId: RunId("r-j03"), nodeId: NodeId("step_a"), branch: "step-1", attempt: 0)
    let aidB = ActivationId(runId: RunId("r-j03"), nodeId: NodeId("step_b"), branch: "step-2", attempt: 0)
    let unkB = ExternalEffectOutcome(
      activationId: aidB,
      epoch: 1,
      effectKind: "llm",
      status: eesUnknown,
      reason: "timeout_after_send"
    )
    let envQ = Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: "q-1",
      kind: mkData,
      channelId: ChannelId("ch_q"),
      fromNode: NodeId("step_a"),
      toNode: some(NodeId("step_b")),
      step: 1,
      payload: %*{"v": 1},
      meta: newJNull()
    )
    let envDir = Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: "d-0",
      kind: mkControl,
      channelId: ChannelId("ch_dir"),
      fromNode: NodeId("start"),
      toNode: some(NodeId("step_a")),
      step: 0,
      payload: newJObject(),
      meta: newJNull()
    )
    let collected = collectInTransitEnvelopes(@[envQ], @[envDir, envQ], @[envQ])
    check(collected.len == 2)
    check(collected[0].id == "d-0")
    check(collected[1].id == "q-1")

    let routerSnap = %*{
      "schemaVersion": "1.1",
      "buckets": [
        {
          "channelId": "ch_q",
          "queue": [{"targetNode": "step_b", "edgeId": "e2", "envelope": envelopeToJson(envQ)}],
          "latestItems": [],
          "barrierReceived": []
        }
      ]
    }
    let stagedA = StagedNodeOutcome(
      deltas: @[Delta(sourceNode: NodeId("step_a"), seqInNode: 0, slotId: SlotId("slot_a"),
        op: doSet, value: %"done_a", step: 1)],
      outbound: @[envQ],
      info: @[]
    )
    let cp = buildStepCheckpoint(
      g = g1,
      runId = RunId("r-j03"),
      step = 2,
      nextSeq = 11,
      currentState = stRes.state,
      readyNodes = @[NodeId("step_b")],
      completedNodes = @[NodeId("start"), NodeId("step_a")],
      pendingInbox = @[],
      routerSnapshot = routerSnap,
      activations = @[
        ActivationCheckpoint(activationId: aidA, epoch: 1, state: askCompleted, stagedOutcome: some(stagedA)),
        ActivationCheckpoint(activationId: aidB, epoch: 1, state: askUnknown)
      ],
      completedAttempts = @[aidA],
      unknownEffects = @[unkB],
      status = rsRunning,
      stagedOutbound = @[envQ]
    )

    check(cp.graphHash == computeGraphHash(g1))
    check(cp.inTransitEnvelopes.len == 1)
    check(cp.inTransitEnvelopes[0].id == "q-1")
    check(validateResumeCheckpoint(g1, cp).isNone)
    check(validateResumeCheckpoint(cp, g1).isNone)

    var badIdCp = cp
    badIdCp.graphId = "other_graph"
    let errId = validateResumeCheckpoint(g1, badIdCp)
    check(errId.isSome and errId.get().code == "errCheckpointGraphMismatch")

    let errHash = validateResumeCheckpoint(g2, cp)
    check(errHash.isSome and errHash.get().code == "errCheckpointGraphMismatch")

    var badInMem10 = cp
    badInMem10.schemaVersion = "1.0"
    badInMem10.graphHash = ""
    let err10 = validateResumeCheckpoint(g1, badInMem10)
    check(err10.isSome and err10.get().kind == ekVersion and err10.get().code == "errVersionFieldMismatch")

    var badNodeCp = cp
    badNodeCp.readyNodes = @[NodeId("ghost")]
    let errGhost = validateResumeCheckpoint(g1, badNodeCp)
    check(errGhost.isSome and errGhost.get().code == "errUnknownCheckpointNode")

    check(findCompletedActivation(cp, aidA).isSome)
    check(findCompletedActivation(cp, aidB).isNone)
    check(hasCompletedAttempt(cp, aidA))
    check(not hasCompletedAttempt(cp, aidB))
    check(not isTerminalCheckpoint(cp))

    let unks = findUnknownEffects(cp)
    check(unks.len == 1 and unks[0] == unkB)
    check(unknownEffectsForNode(cp, NodeId("step_b")).len == 1)
    check(unknownEffectsForNode(cp, NodeId("step_a")).len == 0)
    let j03Err = makeUnknownEffectError(unks[0])
    check(j03Err.kind == ekTimeout)
    check(j03Err.code == "errUnknownExternalEffect")
    check(not j03Err.recoverable)
    check(j03Err.meta["status"].getStr() == "unknown")
    check(j03Err.meta["j03"].getBool() == true)
    check(j03Err.meta["effectKind"].getStr() == "llm")

    for pt in ["pre_barrier", "pre_publish", "post_barrier", "post_publish", "pre_checkpoint", "post_checkpoint"]:
      check(parseFragilityPoint(pt).isSome)
      check(shouldInterruptAt(pt, pt, 1, true))
      check(not shouldInterruptAt(pt, pt, 1, false))
      check(not shouldInterruptAt(pt, pt, -1, true))
    check(parseFragilityPoint("invalid_pt").isNone)
    check(not shouldInterruptAt("invalid_pt", "invalid_pt", 1, true))
    check(not shouldInterruptAt("post_barrier", "pre_barrier", 1, true))

    let termCp = buildStepCheckpoint(
      g = g1, runId = RunId("r-done"), step = 4, nextSeq = 20,
      currentState = stRes.state, readyNodes = @[],
      completedNodes = mergeCompletedNodes(@[NodeId("start")], @[NodeId("step_a"), NodeId("start")]),
      pendingInbox = @[], routerSnapshot = %*{"schemaVersion": "1.1", "pending": []},
      activations = @[], completedAttempts = mergeCompletedAttempts(@[aidA], @[aidA]),
      unknownEffects = @[], status = rsCompleted
    )
    check(termCp.completedNodes == @[NodeId("start"), NodeId("step_a")])
    check(termCp.completedAttempts == @[aidA])
    check(isTerminalCheckpoint(termCp))
