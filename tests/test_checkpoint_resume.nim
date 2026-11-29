## Suite de tests C4 : Checkpoint "1.1", compatibilité ascendante "1.0", reprise, J03 et points de fragilité (AC4.1-AC4.3, SI-12).
import std/[unittest, json, options]
import core/[ids, types, state, checkpoint, resume]

proc makeResumeTestGraph(maxSteps: int = 12): GraphDef =
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "g_c4_unit",
    name: "C4 Unit Graph",
    entryNode: NodeId("start"),
    maxSteps: maxSteps,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, required: true, defaultValue: %"go"),
      SlotDecl(id: SlotId("slot_a"), slotType: stAny, required: false),
      SlotDecl(id: SlotId("slot_b"), slotType: stInt, required: false)
    ],
    channels: @[
      ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect, capacity: 8),
      ChannelDef(id: ChannelId("ch_q"), semantics: csQueue, capacity: 8),
      ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier, capacity: 8)
    ],
    nodes: @[
      NodeDef(id: NodeId("start"), category: ncStart),
      NodeDef(id: NodeId("step_a"), category: ncLlm, factoryId: "llm"),
      NodeDef(id: NodeId("step_b"), category: ncLlm, factoryId: "llm"),
      NodeDef(id: NodeId("merge"), category: ncMerge, factoryId: "merge"),
      NodeDef(id: NodeId("finish"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("step_a"),
        kind: mkControl, channelId: ChannelId("ch_dir")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("step_a"), toNode: NodeId("step_b"),
        kind: mkData, channelId: ChannelId("ch_q")),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("step_b"), toNode: NodeId("merge"),
        kind: mkData, channelId: ChannelId("ch_bar")),
      EdgeDef(id: EdgeId("e4"), fromNode: NodeId("merge"), toNode: NodeId("finish"),
        kind: mkControl, channelId: ChannelId("ch_dir"))
    ],
    meta: newJNull()
  )

suite "C4 Checkpoint 1.1 & Resume Helpers (AC4.1-AC4.3, SI-12)":
  test "Canonical JSON round-trip with sorting and deduplication (R12, C4.1)":
    let aidA = ActivationId(runId: RunId("r1"), nodeId: NodeId("step_a"), branch: "step-1", attempt: 0)
    let aidB = ActivationId(runId: RunId("r1"), nodeId: NodeId("step_b"), branch: "step-2", attempt: 0)
    let leaseB = Lease(activationId: aidB, epoch: 2, acquiredAtMs: 100, expiresAtMs: 5000, released: true)
    let env1 = Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: "env-1",
      kind: mkData,
      channelId: ChannelId("ch_q"),
      fromNode: NodeId("step_a"),
      toNode: some(NodeId("step_b")),
      step: 1,
      payload: %*{"b": 2, "a": 1},
      interlocutorId: InterlocutorId("arch"),
      meta: newJNull()
    )
    let env2 = Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: "env-0",
      kind: mkControl,
      channelId: ChannelId("ch_dir"),
      fromNode: NodeId("start"),
      toNode: some(NodeId("step_a")),
      step: 0,
      payload: newJObject(),
      meta: newJNull()
    )
    let staged = StagedNodeOutcome(
      deltas: @[Delta(sourceNode: NodeId("step_b"), seqInNode: 0, slotId: SlotId("slot_b"),
        op: doSet, value: %42, step: 2, reason: "ok", meta: newJNull())],
      outbound: @[env1],
      info: @[InfoEvent(seq: 9, timestampMs: 250, nodeId: NodeId("step_b"),
        interlocutorId: InterlocutorId("dev"), kind: "utterance", text: "done", meta: newJNull())]
    )
    let unk = ExternalEffectOutcome(
      activationId: aidB,
      epoch: 2,
      effectKind: "llm",
      status: eesUnknown,
      reason: "timeout_after_send"
    )
    let cp1 = Checkpoint(
      schemaVersion: "",
      runId: RunId("r1"),
      graphId: "g_c4_unit",
      graphHash: "abcd1234",
      step: 2,
      nextSeq: 10,
      state: %*{"schemaVersion": "1.1", "version": 2, "slots": {"slot_b": 42, "prompt": "go"}},
      readyNodes: @[NodeId("step_b"), NodeId("merge")],
      completedNodes: @[NodeId("step_a"), NodeId("start"), NodeId("step_a")],
      channelStates: %*{"schemaVersion": "1.1", "router": {"schemaVersion": "1.1", "pending": []}},
      activations: @[
        ActivationCheckpoint(activationId: aidB, epoch: 2, state: askCompleted,
          lease: some(leaseB), stagedOutcome: some(staged)),
        ActivationCheckpoint(activationId: aidA, epoch: 1, state: askCompleted)
      ],
      inTransitEnvelopes: @[env1, env2],
      completedAttempts: @[aidB, aidA, aidB],
      unknownEffects: @[unk],
      status: rsRunning,
      meta: %*{"z": 1, "a": 2}
    )
    let cp2 = Checkpoint(
      schemaVersion: "1.1",
      runId: RunId("r1"),
      graphId: "g_c4_unit",
      graphHash: "abcd1234",
      step: 2,
      nextSeq: 10,
      state: %*{"version": 2, "slots": {"prompt": "go", "slot_b": 42}, "schemaVersion": "1.1"},
      readyNodes: @[NodeId("merge"), NodeId("step_b")],
      completedNodes: @[NodeId("start"), NodeId("step_a")],
      channelStates: %*{"router": {"pending": [], "schemaVersion": "1.1"}, "schemaVersion": "1.1"},
      activations: @[cp1.activations[1], cp1.activations[0]],
      inTransitEnvelopes: @[env2, env1],
      completedAttempts: @[aidA, aidB],
      unknownEffects: @[unk],
      status: rsRunning,
      meta: %*{"a": 2, "z": 1}
    )

    let j1 = checkpointToJson(cp1)
    let j2 = checkpointToJson(cp2)
    check(toCanonicalJsonString(j1) == toCanonicalJsonString(j2))
    check(j1["schemaVersion"].getStr() == "1.1")
    check(j1["completedNodes"].len == 2)
    check(j1["completedAttempts"].len == 2)
    check(j1["completedNodes"][0].getStr() == "start")
    check(j1["completedNodes"][1].getStr() == "step_a")

    let dec = checkpointFromJson(j1)
    check(dec.issue.isNone)
    check(dec.checkpoint.schemaVersion == "1.1")
    check(dec.checkpoint.graphHash == "abcd1234")
    check(dec.checkpoint.activations.len == 2)
    check(dec.checkpoint.activations[0].activationId == aidA)
    check(dec.checkpoint.activations[1].stagedOutcome.isSome)
    check(dec.checkpoint.activations[1].lease.isSome)
    check(dec.checkpoint.inTransitEnvelopes.len == 2)
    check(dec.checkpoint.inTransitEnvelopes[0].id == "env-0")
    check(dec.checkpoint.unknownEffects.len == 1)
    check(toCanonicalJsonString(checkpointToJson(dec.checkpoint)) == toCanonicalJsonString(j1))

  test "1.0 forward-read compatibility incl. stAny null slots & strict 1.0 rejection of 1.1 (AC4.3, SI-12)":
    let cp10Json = %*{
      "schemaVersion": "1.0",
      "runId": "cli-run",
      "graphId": "g_c4_unit",
      "step": 2,
      "nextSeq": 8,
      "status": "running",
      "readyNodes": ["step_b"],
      "completedNodes": ["start", "step_a"],
      "state": {
        "schemaVersion": "1.0",
        "version": 1,
        "slots": {
          "prompt": "v1 forward read",
          "slot_a": nil
        }
      },
      "channelStates": {
        "schemaVersion": "1.0",
        "pendingInbox": [
          {
            "nodeId": "step_b",
            "envelopes": [
              {
                "schemaVersion": "1.0",
                "id": "m1",
                "kind": "data",
                "channelId": "ch_q",
                "fromNode": "step_a",
                "toNode": "step_b",
                "step": 1,
                "payload": {"ok": true},
                "interlocutorId": "arch",
                "meta": nil
              }
            ]
          }
        ],
        "router": {
          "schemaVersion": "1.0",
          "pending": []
        }
      }
    }

    let dec10 = checkpointFromJson(cp10Json)
    check(dec10.issue.isNone)
    check(dec10.checkpoint.schemaVersion == "1.0")
    check(dec10.checkpoint.activations.len == 0)
    check(dec10.checkpoint.inTransitEnvelopes.len == 0)
    check(dec10.checkpoint.completedAttempts.len == 0)
    check(dec10.checkpoint.unknownEffects.len == 0)
    check(dec10.checkpoint.completedNodes == @[NodeId("start"), NodeId("step_a")])

    let strict10Ok = checkpointFromJsonStrict(cp10Json, "1.0")
    check(strict10Ok.issue.isNone)

    var g10 = makeResumeTestGraph()
    g10.schemaVersion = "1.0"
    check(validateResumeCheckpoint(g10, dec10.checkpoint).isNone)

    # Round-trip of 1.0 checkpoint emits empty v1.1 arrays which still pass 1.0 forward-read
    let rt10 = checkpointFromJson(checkpointToJson(dec10.checkpoint))
    check(rt10.issue.isNone)

    # Strict 1.0 consumer rejects 1.1 checkpoint with ekVersion
    let cp11 = Checkpoint(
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
    )
    let rej11By10 = checkpointFromJsonStrict(checkpointToJson(cp11), "1.0")
    check(rej11By10.issue.isSome)
    check(rej11By10.issue.get().code == "errUnsupportedSchemaVersion")
    check(checkpointIssueToError(rej11By10.issue.get()).kind == ekVersion)

  test "1.0 rejects embedded 1.1 sub-artifacts and non-empty/malformed 1.1 fields (AC4.3)":
    let base10 = %*{
      "schemaVersion": "1.0",
      "runId": "r10",
      "graphId": "g_c4_unit",
      "step": 1,
      "nextSeq": 2,
      "status": "running",
      "readyNodes": ["step_a"],
      "state": {"schemaVersion": "1.0", "version": 0, "slots": {"prompt": "go"}},
      "channelStates": {"schemaVersion": "1.0", "router": {"schemaVersion": "1.0", "pending": []}}
    }

    var badSt11 = cloneJson(base10)
    badSt11["state"]["schemaVersion"] = %"1.1"
    let rSt11 = checkpointFromJson(badSt11)
    check(rSt11.issue.isSome and checkpointIssueToError(rSt11.issue.get()).kind == ekVersion)

    var badSt12 = cloneJson(base10)
    badSt12["state"]["schemaVersion"] = %"1.2"
    let rSt12 = checkpointFromJson(badSt12)
    check(rSt12.issue.isSome and checkpointIssueToError(rSt12.issue.get()).kind == ekVersion)

    var badCs11 = cloneJson(base10)
    badCs11["channelStates"]["schemaVersion"] = %"1.1"
    let rCs11 = checkpointFromJson(badCs11)
    check(rCs11.issue.isSome and checkpointIssueToError(rCs11.issue.get()).kind == ekVersion)

    var badRt11 = cloneJson(base10)
    badRt11["channelStates"]["router"]["schemaVersion"] = %"1.1"
    let rRt11 = checkpointFromJson(badRt11)
    check(rRt11.issue.isSome and checkpointIssueToError(rRt11.issue.get()).kind == ekVersion)

    var badEnv11 = cloneJson(base10)
    badEnv11["channelStates"]["pendingInbox"] = %*[
      {
        "nodeId": "step_a",
        "envelopes": [{
          "schemaVersion": "1.1", "id": "e1", "kind": "control",
          "channelId": "ch_dir", "fromNode": "start", "toNode": "step_a",
          "step": 0, "payload": {}, "interlocutorId": "", "meta": nil
        }]
      }
    ]
    let rEnv11 = checkpointFromJson(badEnv11)
    check(rEnv11.issue.isSome and checkpointIssueToError(rEnv11.issue.get()).kind == ekVersion)

    var badBucketEnv11 = cloneJson(base10)
    badBucketEnv11["channelStates"]["router"]["buckets"] = %*[
      {
        "channelId": "ch_dir",
        "queue": [{
          "targetNode": "step_a",
          "edgeId": "e1",
          "envelope": {
            "schemaVersion": "1.1", "id": "e1", "kind": "control",
            "channelId": "ch_dir", "fromNode": "start", "toNode": "step_a",
            "step": 0, "payload": {}, "interlocutorId": "", "meta": nil
          }
        }],
        "latestItems": [],
        "barrierReceived": []
      }
    ]
    let rBuck11 = checkpointFromJson(badBucketEnv11)
    check(rBuck11.issue.isSome and checkpointIssueToError(rBuck11.issue.get()).kind == ekVersion)

    var badUnk10 = cloneJson(base10)
    badUnk10["unknownEffects"] = %*[{
      "activationId": {"runId": "r10", "nodeId": "step_a", "branch": "main", "attempt": 1},
      "epoch": 1, "effectKind": "llm", "status": "unknown", "reason": "timeout"
    }]
    let rUnk10 = checkpointFromJson(badUnk10)
    check(rUnk10.issue.isSome)
    check(rUnk10.issue.get().code == "errVersionFieldMismatch")
    check(checkpointIssueToError(rUnk10.issue.get()).kind == ekVersion)

    var badType1 = cloneJson(base10)
    badType1["activations"] = %123
    check(checkpointFromJson(badType1).issue.isSome)
    var badType2 = cloneJson(base10)
    badType2["unknownEffects"] = %"bad"
    check(checkpointFromJson(badType2).issue.isSome)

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
