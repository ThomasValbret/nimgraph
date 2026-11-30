## Suite de tests C6 : puits d'événements bornés, saturation, pont comptable et NDJSON fichier (AC6.3).
import std/[unittest, json, options, os, strutils, atomics]
import core/[ids, types, events]
import store/event_sink
import roles/event_sink_bridge
import events_test_support

suite "C6 EventSink Bounded Saturation & File Sinks (AC6.3)":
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
