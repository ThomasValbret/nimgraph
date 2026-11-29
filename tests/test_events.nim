## Suite de tests C6 : flux d'événements NDJSON versionné, saturation bornée et timeline (AC6.1-AC6.3).
import std/[unittest, json, options, os, strutils, atomics]
import core/[ids, types, events]
import store/event_sink
import roles/event_sink_bridge

proc makeTempEventsDir(tag: string): string =
  let dir = getTempDir() / ("nimgraph_test_events_" & tag & "_" & $getCurrentProcessId())
  if dirExists(dir):
    removeDir(dir)
  createDir(dir)
  result = dir

proc makeSimClock(startMs: int64 = 100): tuple[clock: Clock, tickPtr: ptr Atomic[int64]] =
  var box = create(Atomic[int64])
  box[].store(startMs, moRelaxed)
  let clk = Clock(
    nowMs: proc(): int64 {.gcsafe.} =
      result = box[].fetchAdd(1'i64, moRelaxed)
  )
  result = (clk, box)

when compileOption("threads"):
  type
    SatWorkerArg = object
      sink: EventSink
      err: Option[RuntimeError]

  proc slowDownstreamWorker(arg: ptr SatWorkerArg) {.thread.} =
    let ev = makeStreamEvent(sekInfo, RunId("sat_run"), 1'i64, 10'i64, 0, NodeId("w1"), "ok")
    arg[].err = arg[].sink.emitStream(ev)

suite "C6 Versioned NDJSON EventSink & Timeline (AC6.1-AC6.3)":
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

  test "AC6.3: newBoundedEventSink saturation fail-closed with zero silent drops and newMemoryEventSink":
    proc runBoundedChecks() =
      let sim = makeSimClock(100)
      defer: dealloc(sim.tickPtr)
      let seenRef = new(seq[string])
      let infoRef = new(seq[string])
      let zeroCapSink = newBoundedEventSink(0, 5'i64, sim.clock,
        proc(line: string): Option[RuntimeError] {.gcsafe.} =
          seenRef[].add(line)
          result = none(RuntimeError),
        proc(ev: InfoEvent) {.gcsafe.} =
          infoRef[].add(ev.text))
      let ev1 = makeStreamEvent(sekRunStart, RunId("r_sat"), 1, 100, 0)
      let satErr = zeroCapSink.emitStream(ev1)
      check(satErr.isSome)
      check(satErr.get().kind == ekChannel)
      check(satErr.get().code == "errEventSinkSaturated")
      check(seenRef[].len == 0)
      zeroCapSink.emit(InfoEvent(seq: 1, timestampMs: 100, kind: "info", text: "forwarded"))
      check(infoRef[] == @["forwarded"])

      let busySink = newBoundedEventSink(1, 3'i64, sim.clock,
        proc(line: string): Option[RuntimeError] {.gcsafe.} =
          discard line
          result = some(makeError(ekChannel, "errEventSinkBusy", "busy", recoverable = true)))
      let busyErr = busySink.emitStream(ev1)
      check(busyErr.isSome)
      check(busyErr.get().kind == ekChannel)
      check(busyErr.get().code == "errEventSinkSaturated")

      var memEvs = new(seq[StreamEvent])
      let memSink = newMemoryEventSink(memEvs)
      check(memSink.emitStream(ev1).isNone)
      memSink.emit(InfoEvent(seq: 2, timestampMs: 101, nodeId: NodeId("n1"), kind: "info", text: "hi"))
      check(memEvs[].len == 2)
    runBoundedChecks()

    when compileOption("threads"):
      var entered: Atomic[bool]
      var releaseFlag: Atomic[bool]
      entered.store(false, moRelaxed)
      releaseFlag.store(false, moRelaxed)
      let enteredPtr = addr entered
      let releasePtr = addr releaseFlag
      let sim2 = makeSimClock(500)
      defer: dealloc(sim2.tickPtr)
      let concSink = newBoundedEventSink(1, 5'i64, sim2.clock,
        proc(line: string): Option[RuntimeError] {.gcsafe.} =
          discard line
          enteredPtr[].store(true, moRelease)
          while not releasePtr[].load(moAcquire):
            sleep(1)
          result = none(RuntimeError))
      var wArg = SatWorkerArg(sink: concSink)
      var th: Thread[ptr SatWorkerArg]
      createThread(th, slowDownstreamWorker, addr wArg)
      while not entered.load(moAcquire):
        sleep(1)
      let secondErr = concSink.emitStream(makeStreamEvent(sekRunEnd, RunId("sat_run"), 2, 11, 1))
      releaseFlag.store(true, moRelease)
      joinThread(th)
      check(wArg.err.isNone)
      check(secondErr.isSome)
      check(secondErr.get().kind == ekChannel)
      check(secondErr.get().code == "errEventSinkSaturated")

  test "C6.3: wrapAccountingWithEventSink observes accounting and propagates failures/saturation":
    proc runAcctChecks() =
      var memEvs = new(seq[StreamEvent])
      let memSink = newMemoryEventSink(memEvs)
      let seqBox = create(Atomic[int64])
      seqBox[].store(0'i64, moRelaxed)
      defer: dealloc(seqBox)
      let mockAcc = AccountingSink(
        reserve: proc(id: AttemptId, scope: AccountingScope, est: int64): Option[RuntimeError] {.gcsafe.} =
          if est > 5000'i64:
            result = some(makeError(ekBudget, "errBudgetExceeded", "over cap", id.nodeId))
          else:
            result = none(RuntimeError),
        settle: proc(id: AttemptId, scope: AccountingScope, act: int64, u: JsonNode): Option[RuntimeError] {.gcsafe.} = none(RuntimeError),
        markUnknown: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} = none(RuntimeError),
        releaseBeforeSend: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} = none(RuntimeError)
      )
      let sim = makeSimClock(10)
      defer: dealloc(sim.tickPtr)
      let nextSeqFn = proc(): int64 {.gcsafe.} =
        result = seqBox[].fetchAdd(1'i64, moRelaxed) + 1'i64
      let stepFn = proc(): int {.gcsafe.} = 2
      let rid = RunId("r_acc")
      let observed = wrapAccountingWithEventSink(mockAcc, memSink.emitStream, sim.clock, nextSeqFn, stepFn, rid)
      let aid = AttemptId(runId: rid, nodeId: NodeId("n1"), branch: "b0", attempt: 0)
      let scope = AccountingScope(runId: rid)

      check(observed.reserve(aid, scope, 9999'i64).isSome)
      check(memEvs[].len == 0)
      check(observed.reserve(aid, scope, 1200'i64).isNone)
      check(observed.settle(aid, scope, 800'i64, %*{"tokens": 5}).isNone)
      check(observed.markUnknown(aid, scope).isNone)
      check(observed.releaseBeforeSend(aid, scope).isNone)
      check(memEvs[].len == 4)
      check(memEvs[][0].kind == sekAccountingReserve)
      check(memEvs[][0].step == 2)
      check(memEvs[][1].kind == sekAccountingSettle)
      check(memEvs[][2].kind == sekAccountingUnknown)
      check(memEvs[][3].kind == sekAccountingReleaseBeforeSend)

      let satSink = newBoundedEventSink(0, 1'i64, sim.clock,
        proc(line: string): Option[RuntimeError] {.gcsafe.} = none(RuntimeError))
      let satAcc = wrapAccountingWithEventSink(mockAcc, satSink.emitStream, sim.clock, nextSeqFn, stepFn, rid)
      let satRes = satAcc.reserve(aid, scope, 100'i64)
      check(satRes.isSome)
      check(satRes.get().kind == ekChannel)
      check(satRes.get().code == "errEventSinkSaturated")
    runAcctChecks()

  test "NdjsonFileWriter, newFileEventSink, secret redaction, saturation mode, and unwritable path fail-closed":
    let tmpDir = makeTempEventsDir("file")
    defer:
      if dirExists(tmpDir):
        removeDir(tmpDir)

    let missingRes = newFileEventSink(tmpDir / "missing_dir" / "events.ndjson")
    check(not missingRes.ok)
    check(missingRes.err.len > 0)
    check(not dirExists(tmpDir / "missing_dir"))

    when defined(posix):
      let roDir = tmpDir / "ro_dir"
      createDir(roDir)
      setFilePermissions(roDir, {fpUserRead, fpUserExec})
      defer:
        setFilePermissions(roDir, {fpUserRead, fpUserWrite, fpUserExec})
      let roRes = openNdjsonWriter(roDir / "events.ndjson")
      if roRes.ok:
        close(roRes.writer)
      else:
        check(roRes.errCode == "errEventSinkOpenFailed")

    let ndjsonPath = tmpDir / "stream.ndjson"
    let sinkRes = newFileEventSink(ndjsonPath, secrets = @["SECRET_TOKEN_XYZ"])
    check(sinkRes.ok)
    let e1 = makeStreamEvent(sekRunStart, RunId("r_file"), 1, 100, 0, payload = %*{"graphId": "g1"})
    let e2 = makeStreamEvent(sekInfo, RunId("r_file"), 2, 101, 0, NodeId("n1"), "ok",
      payload = %*{"note": "bearer SECRET_TOKEN_XYZ leaked"})
    let e3 = makeStreamEvent(sekRunEnd, RunId("r_file"), 3, 102, 1, status = "completed")
    check(sinkRes.sink.emitStream(e1).isNone)
    check(sinkRes.sink.emitStream(e2).isNone)
    check(sinkRes.sink.emitStream(e3).isNone)
    sinkRes.closeFn()

    let readBack = readNdjsonFile(ndjsonPath)
    check(readBack.ok)
    check(not readBack.content.contains("SECRET_TOKEN_XYZ"))
    check(readBack.content.contains("[REDACTED]"))

    let insp = inspectNdjsonFile(ndjsonPath)
    check(insp.ok)
    check(insp.events.len == 3)
    check(insp.timeline.runId == RunId("r_file"))
    check(insp.timeline.graphId == "g1")
    check(insp.timeline.status == "completed")

    let sim = makeSimClock(1)
    defer: dealloc(sim.tickPtr)
    let satFileRes = newFileEventSink(tmpDir / "sat.ndjson", maxWaitMs = 2'i64,
      clock = sim.clock, simulateSaturation = true)
    check(satFileRes.ok)
    let satErr = satFileRes.sink.emitStream(e1)
    check(satErr.isSome)
    check(satErr.get().code == "errEventSinkSaturated")
    satFileRes.closeFn()

    let wOpen = openNdjsonWriter(tmpDir / "closed.ndjson")
    check(wOpen.ok)
    close(wOpen.writer)
    let afterClose = writeLine(wOpen.writer, "{}")
    check(not afterClose.ok)
    check(not readNdjsonFile(tmpDir / "does_not_exist.ndjson").ok)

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
