## Suite de tests C4 : codec Checkpoint 1.1, compatibilité ascendante 1.0 et rejet strict 1.0->1.1 (AC4.1-AC4.3, SI-12).
import std/[unittest, json, options]
import core/[ids, types, checkpoint, resume]
import checkpoint_resume_test_support

suite "C4 Checkpoint 1.1 Codec & 1.0 Compatibility (AC4.3, SI-12)":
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
