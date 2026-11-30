## Suite de tests C6 : isolation statique, codec NDJSON versionné et timeline (AC6.1, AC6.2).
import std/[unittest, json, options, strutils]
import core/[ids, types, events]
import roles/event_sink_bridge

suite "C6 Versioned NDJSON Codec & Timeline (AC6.1, AC6.2)":
  test "Static isolation: events.nim and store/event_sink.nim respect BR-1, BR-5, BR-6, BR-10":
    const evSrc = staticRead("../src/core/events.nim")
    const storeSinkSrc = staticRead("../src/store/event_sink.nim")
    for pat in ["of RootObj", "of CatchableError", "of Exception", "except:"]:
      check(not evSrc.contains(pat))
      check(not storeSinkSrc.contains(pat))
    for line in evSrc.splitLines():
      let t = line.strip()
      if t.startsWith("import ") or t.startsWith("from "):
        for bad in ["os", "times", "random", "httpclient", "store", "roles", "channels", "motifs", "cli"]:
          check(not t.contains("/" & bad))
          check(not t.contains(" " & bad))
    for line in storeSinkSrc.splitLines():
      let t = line.strip()
      if t.startsWith("import ") or t.startsWith("from "):
        for bad in ["core", "channels", "roles", "motifs", "cli", "llm", "tools"]:
          check(not t.contains("/" & bad))
          check(not t.contains(" " & bad))

  test "Canonical NDJSON serialization and round-trip across all StreamEventKind":
    var lines: seq[string] = @[]
    var seqNo = 1'i64
    for kind in StreamEventKind:
      let payload = if kind in {sekAccountingReserve, sekAccountingSettle}:
                      %*{"attemptId": "r1/n1/b0/0", "microUsd": 4200, "z": 1, "a": 2}
                    else:
                      %*{"zKey": "last", "aKey": "first"}
      let ev = makeStreamEvent(kind, RunId("run_rt"), seqNo, 1000'i64 + seqNo,
        step = int(seqNo), nodeId = NodeId("n_" & $seqNo), status = "ok", payload = payload)
      let line = toNdjsonLine(ev)
      check(not ('\n' in line))
      check(line.find("\"aKey\"") < line.find("\"zKey\"") or kind in {sekAccountingReserve, sekAccountingSettle})
      check(line.contains("\"schemaVersion\":\"1.1\""))
      check(line.contains("\"eventType\":\"" & $kind & "\""))
      lines.add(line)
      seqNo = seqNo + 1

    let parsedRes = parseNdjsonStream(lines.join("\n") & "\n")
    check(parsedRes.ok)
    check(parsedRes.error.isNone)
    check(parsedRes.events.len == ord(high(StreamEventKind)) + 1)
    for idx, ev in parsedRes.events:
      check(ev.schemaVersion == "1.1")
      check(ev.seq == int64(idx + 1))
      check(ev.runId == RunId("run_rt"))

  test "AC6.1: parse events_valid_1_1.ndjson and reconstruct full timeline":
    let fxValid = "tests/e2e/fixtures/phase2/c5_c6_accounting_events/events_valid_1_1.ndjson"
    let fxRes = inspectNdjsonFile(fxValid)
    check(fxRes.ok)
    check(fxRes.events.len == 2)
    check(fxRes.timeline.runId == RunId("r_ok"))
    check(fxRes.timeline.status == "completed")
    check(fxRes.timeline.eventCount == 2)
    check(toNdjsonLine(fxRes.events[0]) == readFile(fxValid).splitLines()[0])

    let rid = RunId("run_full")
    let fullEvents = @[
      makeStreamEvent(sekRunStart, rid, 1, 100, 0, payload = %*{"graphId": "g_full"}),
      makeStreamEvent(sekStepStart, rid, 2, 101, 0, payload = %*{"readyCount": 2}),
      makeStreamEvent(sekActivationStart, rid, 3, 102, 0, NodeId("arch_llm"), "started",
        %*{"branch": "main", "attempt": 0, "epoch": 1}),
      makeStreamEvent(sekAccountingReserve, rid, 4, 103, 0, NodeId("arch_llm"), "reserved",
        %*{"attemptId": "run_full/arch_llm/main/0", "estimateMicroUsd": 5000}),
      makeStreamEvent(sekLlmCall, rid, 5, 110, 0, NodeId("arch_llm"), "completed",
        %*{"roleId": "architect", "model": "mock-model", "attemptId": "run_full/arch_llm/main/0",
           "usage": %*{"inputTokens": 10, "outputTokens": 20}}),
      makeStreamEvent(sekAccountingSettle, rid, 6, 111, 0, NodeId("arch_llm"), "settled",
        %*{"attemptId": "run_full/arch_llm/main/0", "actualMicroUsd": 3200}),
      makeStreamEvent(sekToolCall, rid, 7, 115, 0, NodeId("tool_ok"), "ok",
        %*{"toolName": "dev_file_list", "verdict": "ok", "durationMs": 4}),
      makeStreamEvent(sekBarrierDecision, rid, 8, 120, 0, NodeId("barrier_merge"), "released",
        %*{"channelId": "barrier_ch", "decision": "released"}),
      makeStreamEvent(sekConflictResolved, rid, 9, 121, 0, NodeId("barrier_merge"), "resolved",
        %*{"slotId": "shared", "winner": "worker_b", "overridden": ["worker_a"]}),
      makeStreamEvent(sekAccountingReserve, rid, 10, 122, 0, NodeId("late_llm"), "reserved",
        %*{"attemptId": "run_full/late_llm/main/0", "estimateMicroUsd": 1500}),
      makeStreamEvent(sekAccountingUnknown, rid, 11, 123, 0, NodeId("late_llm"), "unknown",
        %*{"attemptId": "run_full/late_llm/main/0"}),
      makeStreamEvent(sekAccountingReserve, rid, 12, 124, 0, NodeId("denied_llm"), "reserved",
        %*{"attemptId": "run_full/denied_llm/main/0", "estimateMicroUsd": 900}),
      makeStreamEvent(sekAccountingReleaseBeforeSend, rid, 13, 125, 0, NodeId("denied_llm"), "released",
        %*{"attemptId": "run_full/denied_llm/main/0"}),
      makeStreamEvent(sekError, rid, 14, 126, 0, NodeId("late_llm"), "stale",
        %*{"kind": "stale", "code": "errStaleEpoch", "message": "epoch mismatch"}),
      makeStreamEvent(sekActivationEnd, rid, 15, 127, 0, NodeId("arch_llm"), "completed",
        %*{"branch": "main", "attempt": 0, "verdict": "completed"}),
      makeStreamEvent(sekStepEnd, rid, 16, 128, 0),
      makeStreamEvent(sekRunEnd, rid, 17, 130, 1, status = "completed")
    ]
    var ndjsonLines: seq[string] = @[]
    for ev in fullEvents:
      ndjsonLines.add(toNdjsonLine(ev))
    let parsed = parseNdjsonStream(ndjsonLines.join("\n") & "\n")
    check(parsed.ok)

    let tlRes = reconstructTimeline(parsed.events)
    check(tlRes.ok)
    let tl = tlRes.timeline
    check(tl.runId == rid)
    check(tl.graphId == "g_full")
    check(tl.status == "completed")
    check(tl.eventCount == fullEvents.len)
    check(tl.steps.len == 1)
    check(tl.steps[0].readyCount == 2)
    check(tl.activations.len == 1)
    check(tl.activations[0].verdict == "completed")
    check(tl.llmCalls.len == 1)
    check(tl.llmCalls[0].roleId == "architect")
    check(tl.toolCalls.len == 1)
    check(tl.toolCalls[0].toolName == "dev_file_list")
    check(tl.toolCalls[0].durationMs == 4)
    check(tl.barrierDecisions.len == 1)
    check(tl.barrierDecisions[0].decision == "released")
    check(tl.resolvedConflicts.len == 1)
    check(tl.resolvedConflicts[0].winner == NodeId("worker_b"))
    check(tl.accountingSummary.reservedMicroUsd == 0'i64)
    check(tl.accountingSummary.settledMicroUsd == 3200'i64)
    check(tl.accountingSummary.unknownHeldMicroUsd == 1500'i64)
    check(tl.accountingSummary.releasedMicroUsd == 900'i64)
    check(tl.accountingSummary.unknownCount == 1)
    check(tl.accountingSummary.releasedCount == 1)
    check(tl.accountingSummary.unknownAttempts == @["run_full/late_llm/main/0"])
    check(tl.errors.len == 1)
    check(tl.errors[0].kind == "stale")
    check(tl.errors[0].code == "errStaleEpoch")

    let tlJson = toCanonicalJsonString(timelineToJson(tl))
    check(tlJson.contains("\"settledMicroUsd\":3200"))
    check(tlJson.contains("\"errStaleEpoch\""))
    check(not reconstructTimeline(@[]).ok)

  test "AC6.2: strict fail-closed rejection of 1.2, 1.0, missing version, truncated JSON, and bad seq":
    let badVerFx = inspectNdjsonFile("tests/e2e/fixtures/phase2/c5_c6_accounting_events/events_bad_version.ndjson")
    check(not badVerFx.ok)
    check(badVerFx.error.isSome)
    check(badVerFx.error.get().kind == ekVersion)
    check(badVerFx.error.get().code == "errUnsupportedSchemaVersion")

    let truncFx = inspectNdjsonFile("tests/e2e/fixtures/phase2/c5_c6_accounting_events/events_truncated.ndjson")
    check(not truncFx.ok)
    check(truncFx.error.get().kind == ekValidation)
    check(truncFx.error.get().code == "errMalformedNdjson")

    let v10 = parseNdjsonLine("""{"eventType":"run_start","runId":"r1","schemaVersion":"1.0","seq":1,"step":0,"timestampMs":1}""")
    check(not v10.ok)
    check(v10.error.get().kind == ekVersion)

    let noVer = parseNdjsonLine("""{"eventType":"run_start","runId":"r1","seq":1,"step":0,"timestampMs":1}""")
    check(not noVer.ok)
    check(noVer.error.get().kind == ekVersion)

    let badKind = parseNdjsonLine("""{"eventType":"bogus_event","runId":"r1","schemaVersion":"1.1","seq":1,"step":0,"timestampMs":1}""")
    check(not badKind.ok)
    check(badKind.error.get().kind == ekValidation)

    let negStep = parseNdjsonLine("""{"eventType":"run_start","runId":"r1","schemaVersion":"1.1","seq":1,"step":-1,"timestampMs":1}""")
    check(not negStep.ok)
    check(negStep.error.get().kind == ekValidation)

    let negTs = parseNdjsonLine("""{"eventType":"run_start","runId":"r1","schemaVersion":"1.1","seq":1,"step":0,"timestampMs":-5}""")
    check(not negTs.ok)
    check(negTs.error.get().kind == ekValidation)

    let emptyRun = parseNdjsonLine("""{"eventType":"run_start","runId":"","schemaVersion":"1.1","seq":1,"step":0,"timestampMs":1}""")
    check(not emptyRun.ok)
    check(emptyRun.error.get().kind == ekValidation)

    let emptyStream = parseNdjsonStream("   \n ")
    check(not emptyStream.ok)
    check(emptyStream.error.get().kind == ekValidation)

    let blankMiddle = parseNdjsonStream(
      "{\"eventType\":\"run_start\",\"runId\":\"r1\",\"schemaVersion\":\"1.1\",\"seq\":1,\"step\":0,\"timestampMs\":1}\n\n" &
      "{\"eventType\":\"run_end\",\"runId\":\"r1\",\"schemaVersion\":\"1.1\",\"seq\":2,\"step\":0,\"timestampMs\":2}\n"
    )
    check(not blankMiddle.ok)
    check(blankMiddle.error.get().kind == ekValidation)

    let nonMono = parseNdjsonStream(
      "{\"eventType\":\"run_start\",\"runId\":\"r1\",\"schemaVersion\":\"1.1\",\"seq\":2,\"step\":0,\"timestampMs\":1}\n" &
      "{\"eventType\":\"run_end\",\"runId\":\"r1\",\"schemaVersion\":\"1.1\",\"seq\":2,\"step\":0,\"timestampMs\":2}\n"
    )
    check(not nonMono.ok)
    check(nonMono.error.get().code == "errNonMonotonicSeq")

  test "C6.1: reconstructTimeline idempotent on repeated unknown/releaseBeforeSend":
    let rid = RunId("r_id")
    template se(k: StreamEventKind, q: int64, n, st: string, p: JsonNode): untyped =
      makeStreamEvent(k, rid, q, 100 + q, 0, NodeId(n), st, p)
    let a1 = %*{"attemptId": "r_id/n1/b0/0", "estimateMicroUsd": 1500}
    let a2 = %*{"attemptId": "r_id/n2/b0/0", "estimateMicroUsd": 900}
    let tlR = reconstructTimeline(@[
      se(sekRunStart, 1, "", "", %*{"graphId": "g"}),
      se(sekAccountingReserve, 2, "n1", "reserved", a1),
      se(sekAccountingUnknown, 3, "n1", "unknown", a1),
      se(sekAccountingUnknown, 4, "n1", "unknown", a1),
      se(sekAccountingReserve, 5, "n2", "reserved", a2),
      se(sekAccountingReleaseBeforeSend, 6, "n2", "released", a2),
      se(sekAccountingReleaseBeforeSend, 7, "n2", "released", a2),
      se(sekRunEnd, 8, "", "failed", nil)
    ])
    check(tlR.ok)
    let s = tlR.timeline.accountingSummary
    check(s.reservedMicroUsd == 0 and s.unknownCount == 1 and s.unknownHeldMicroUsd == 1500)
    check(s.unknownAttempts == @["r_id/n1/b0/0"] and s.releasedCount == 1 and s.releasedMicroUsd == 900)
