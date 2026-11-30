## Suite d'intégration Wave 3 M8 : comptabilité C5, événements C6 et garde 1.0 (C5, C6, AC5.1, AC6.1, AC6.3).
import std/[unittest, json, options, os, atomics]
import core/[ids, types, trace, accounting, events, runtime]
import llm/[types as llmTypes, mock, gemini, keys]
import tools/provider
import roles/[loader, factories]
import m8_test_support

suite "M8 Wave 3 Runtime Integration: Accounting & Events (C5, C6)":
  test "C5.4 & AC5.1: lease refusal & concurrent ceiling":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let g = makeSeqLlmGraph()
    var calls: Atomic[int]
    calls.store(0, moRelaxed)
    let deps = mkDeps(makeCountingClient(addr calls), catRes.catalog.roles)
    let reg = buildNodeRegistry(deps, g)

    let relLedger = mkLed(500_000'i64)
    let evLeaseOut = new(seq[StreamEvent])
    let leaseRefusedRun = runGraph(g, reg, RunConfig(
      runId: RunId("c5-lease-ref"), channelRouter: cr(), accountingSink: some(relLedger.asSink()),
      estimateMicroUsd: proc(ctx: NodeContext): int64 {.gcsafe.} = 2500'i64,
      injectFault: "lease_refused", eventSink: newMemoryEventSink(evLeaseOut)
    ))
    check(leaseRefusedRun.status == rsFailed and calls.load(moAcquire) == 0)
    let snap = relLedger.snapshotLedger()
    check(snap.releasedCount == 1 and snap.settledCount == 0 and snap.reservedMicroUsd == 0'i64)
    var sawRelEvent = false
    for ev in evLeaseOut[]:
      if ev.kind == sekAccountingReleaseBeforeSend: sawRelEvent = true
    check(sawRelEvent)

    let parG = GraphDef(
      schemaVersion: CurrentSchemaVersion, id: "c5_par_ceil", entryNode: NodeId("start"), maxSteps: 8,
      slots: @[sl("prompt", def = %"par"), sl("o1"), sl("o2"), sl("o3")], channels: @[ch("bc", csBroadcast), ch("dir", csDirect)],
      nodes: @[nd("start", ncStart), nd("b1", ncLlm, FactoryLlm, "architect", wr = @["o1"], cfg = %*{"outputSlot": "o1"}),
        nd("b2", ncLlm, FactoryLlm, "developer", wr = @["o2"], cfg = %*{"outputSlot": "o2"}),
        nd("b3", ncLlm, FactoryLlm, "reviewer", wr = @["o3"], cfg = %*{"outputSlot": "o3"}), nd("finish", ncEnd)],
      edges: @[ed("e1", "start", "b1", "bc", mkControl), ed("e2", "start", "b2", "bc", mkControl),
        ed("e3", "start", "b3", "bc", mkControl), ed("e4", "b1", "finish", "dir", mkControl),
        ed("e5", "b2", "finish", "dir", mkControl), ed("e6", "b3", "finish", "dir", mkControl)])
    let tightLedger = mkLed(3000'i64)
    let tightRun = runGraph(parG, buildNodeRegistry(deps, parG), RunConfig(
      runId: RunId("c5-tight"), executor: concurrentExecutor(3), channelRouter: cr(),
      accountingSink: some(tightLedger.asSink()), estimateMicroUsd: proc(ctx: NodeContext): int64 {.gcsafe.} = 2000'i64))
    check(tightRun.status == rsFailed and tightRun.error.isSome and tightRun.error.get().kind == ekBudget)
    check(tightLedger.snapshotLedger().settledCount <= 1)

  test "C6.1, AC6.1 & AC6.3: lifecycle events & saturation fail-closed":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let tmpDir = getTempDir() / ("m8_rt_" & $getCurrentProcessId())
    if dirExists(tmpDir): removeDir(tmpDir)
    createDir(tmpDir)
    defer: removeDir(tmpDir)
    writeFile(tmpDir / "hello.txt", "m8-tool-data")

    let fullG = GraphDef(
      schemaVersion: CurrentSchemaVersion, id: "c6_full_lifecycle", entryNode: NodeId("start"),
      maxSteps: 12, conflictPolicy: cpNodeIdOrder,
      slots: @[sl("prompt", def = %"life"), sl("shared", stAny), sl("llm_out"), sl("merged")],
      channels: @[ch("bc", csBroadcast), ch("bar", csBarrier), ch("dir", csDirect)],
      nodes: @[nd("start", ncStart), nd("n_llm", ncLlm, FactoryLlm, "architect", wr = @["shared", "llm_out"], cfg = %*{"outputSlot": "shared"}),
        nd("n_tool", ncTool, FactoryTool, tool = "dev_file_read", wr = @["shared"], cfg = %*{"toolArgs": {"path": "hello.txt"}, "outputSlot": "shared"}),
        nd("n_merge", ncMerge, FactoryMerge, rd = @["shared"], wr = @["merged"], cfg = %*{"outputSlot": "merged"}), nd("finish", ncEnd)],
      edges: @[ed("e1", "start", "n_llm", "bc", mkControl), ed("e2", "start", "n_tool", "bc", mkControl),
        ed("e3", "n_llm", "n_merge", "bar"), ed("e4", "n_tool", "n_merge", "bar"), ed("e5", "n_merge", "finish", "dir", mkControl)])
    var calls: Atomic[int]
    calls.store(0, moRelaxed)
    let deps = RoleRuntimeDeps(llmClient: makeCountingClient(addr calls), toolProvider: defaultToolProvider(tmpDir), roles: catRes.catalog.roles)
    let evs = new(seq[StreamEvent])
    let ledger = mkLed()
    let res = runGraph(fullG, buildNodeRegistry(deps, fullG), RunConfig(
      runId: RunId("c6-full"), channelRouter: cr(), accountingSink: some(ledger.asSink()), eventSink: newMemoryEventSink(evs)))
    check(res.status == rsCompleted)
    let tlRes = reconstructTimeline(evs[])
    check(tlRes.ok)
    let tl = tlRes.timeline
    check(tl.llmCalls.len == 1 and tl.toolCalls.len == 1 and tl.toolCalls[0].toolName == "dev_file_read")
    check(tl.barrierDecisions.len >= 1 and tl.resolvedConflicts.len == 1 and tl.resolvedConflicts[0].winner == NodeId("n_tool"))
    check(tl.accountingSummary.settleCount == 1)

    let satSink = newBoundedEventSink(0, 0'i64, defaultClock(),
      proc(ln: string): Option[RuntimeError] {.gcsafe.} = discard ln; none(RuntimeError))
    let satRun = runGraph(fullG, buildNodeRegistry(deps, fullG), RunConfig(runId: RunId("c6-sat"), channelRouter: cr(), eventSink: satSink))
    check(satRun.status == rsFailed and satRun.error.isSome and satRun.error.get().code == "errEventSinkSaturated")
    check(satRun.trace.records.len == 0)

    proc satOn(tk: StreamEventKind, code = "errEventSinkSaturated", m: JsonNode = newJNull()): EventSink =
      result = EventSink(emit: proc(ev: InfoEvent) {.gcsafe.} = discard ev,
        emitStream: proc(ev: StreamEvent): Option[RuntimeError] {.gcsafe.} =
          if ev.kind == tk: some(makeError(ekChannel, code, "sat " & $tk, ev.nodeId, ev.step, meta = m)) else: none(RuntimeError))
    let errG = GraphDef(
      schemaVersion: CurrentSchemaVersion, id: "c6_sat_err", entryNode: NodeId("start"), maxSteps: 8,
      slots: @[sl("prompt", def = %"hi"), sl("s1")], channels: @[ch("dir", csDirect), ch("ec", csDirect)],
      nodes: @[nd("start", ncStart), nd("n1", ncLlm, FactoryLlm, "architect", wr = @["s1"], cfg = %*{"outputSlot": "s1"}), nd("recover", ncEnd), nd("finish", ncEnd)],
      edges: @[ed("e1", "start", "n1", "dir", mkControl), ed("e2", "n1", "finish", "dir", mkControl),
        EdgeDef(id: EdgeId("ee"), fromNode: NodeId("n1"), toNode: NodeId("recover"), kind: mkError, channelId: ChannelId("ec"), isErrorEdge: true)])
    let em = newEchoMockClient("mock-model")
    let toMock = newMockLlmClient(MockLlmConfig(model: "mock-model", mode: mmEcho, simulatePostSendTimeout: true))
    proc runSat(cli: LlmClient, tk: StreamEventKind, id: string, intAt = "", code = "errEventSinkSaturated", m: JsonNode = newJNull()): RunResult =
      result = runGraph(errG, mkReg(cli, catRes.catalog.roles, errG), RunConfig(runId: RunId(id), channelRouter: cr(),
        accountingSink: some(newMemoryAccountingLedger(some(1_000_000'i64)).asSink()), interruptAt: intAt, eventSink: satOn(tk, code, m)))
    proc chkCh(r: RunResult, c: string, disk = "") =
      check(r.status == rsFailed and r.error.isSome and r.error.get().kind == ekChannel and r.error.get().code == c)
      if disk.len > 0: check(r.error.get().meta["disk"].getStr() == disk)
    for rr in [
      runSat(em, sekAccountingSettle, "s-set"), runSat(toMock, sekAccountingUnknown, "s-unk"),
      runSat(newMockLlmClient(MockLlmConfig(model: "mock-model", mode: mmSequence,
        rules: @[MockRule(error: some(makeLlmError(lekInvalidRequest, "errBadReq", "bad")), postSend: false)])), sekAccountingReleaseBeforeSend, "s-rel"),
      runSat(em, sekCheckpoint, "s-cp", "post_barrier")
    ]: chkCh(rr, "errEventSinkSaturated")
    chkCh(runSat(em, sekAccountingSettle, "s-wr", code = "errNdjsonWriteFailed"), "errNdjsonWriteFailed")
    let dm = %*{"disk": "full"}
    let badCostCli = newMockLlmClient(MockLlmConfig(model: "mock-model", mode: mmSequence,
      rules: @[MockRule(response: LlmResponse(content: "ok", usage: LlmUsage(inputTokens: 1, outputTokens: 1, estimatedCostEur: -5.0)))]))
    chkCh(runSat(newGeminiLlmClient(GeminiConfig(apiKey: initSecret(""), model: "gemini-2.5-flash")), sekAccountingReleaseBeforeSend, "s-pv", code = "errNdjsonWriteFailed", m = dm), "errNdjsonWriteFailed", "full")
    chkCh(runSat(badCostCli, sekAccountingReleaseBeforeSend, "s-bc", code = "errNdjsonWriteFailed", m = dm), "errNdjsonWriteFailed", "full")
    let metaCli = LlmClient(kind: lpMock, model: "mock-model", generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      discard req; llmErr(makeLlmError(lekProvider, "errNdjsonWriteFailed", "disk", meta = %*{"runtimeErrorKind": "channel", "disk": "full"})))
    chkCh(runSat(metaCli, sekRunEnd, "s-meta"), "errNdjsonWriteFailed", "full")
    let j03L = newMemoryAccountingLedger(some(1_000_000'i64))
    let j03G = makeSeqLlmGraph()
    let j03Evs = new(seq[StreamEvent])
    let j03R = runGraph(j03G, mkReg(toMock, catRes.catalog.roles, j03G), RunConfig(
      runId: RunId("j03-m"), channelRouter: cr(), accountingSink: some(j03L.asSink()), eventSink: newMemoryEventSink(j03Evs)))
    var unkEvs = 0
    for ev in j03Evs[]:
      if ev.kind == sekAccountingUnknown: inc unkEvs
    let j03Tl = reconstructTimeline(j03Evs[])
    check(j03R.status == rsFailed and j03L.snapshotLedger().unknownCount == 1 and j03L.snapshotLedger().settledCount == 0)
    check(unkEvs == 1 and j03Tl.ok and j03Tl.timeline.accountingSummary.unknownCount == 1)

  test "T2-P2-VER-02 & T1-P2-C3-05: 1.0 TraceFile rejects ekStale and replayTrace preserves 1.0 finalState":
    let s10 = %*{"schemaVersion": "1.0", "version": 0, "slots": {}}
    let stale10Json = %*{
      "schemaVersion": "1.0", "runId": "r-stale-10", "graphId": "g-stale-10", "graphHash": "0000",
      "initialState": s10, "finalState": s10, "records": [], "infoEvents": [], "status": "failed",
      "error": {"kind": "stale", "code": "errStaleEpoch", "message": "stale in 1.0", "nodeId": "n1", "step": 1, "recoverable": false, "meta": {}},
      "meta": {}
    }
    let tfRes = traceFromJson(stale10Json)
    check(tfRes.issue.isSome and tfRes.issue.get().clause == "I2/R9")
    let directErr = runtimeErrorFromJson(stale10Json["error"], "1.0")
    check(directErr.issue.isSome and directErr.issue.get().clause == "I2/R9")

    let memStale10 = TraceFile(
      schemaVersion: "1.0", runId: RunId("r-s"), graphId: "g-s", initialState: s10, finalState: s10,
      status: rsFailed, error: some(makeError(ekStale, "errStaleEpoch", "stale"))
    )
    let repStale = replayTrace(memStale10, @[])
    check(not repStale.ok and repStale.error.isSome and repStale.error.get().kind == ekVersion)

    let ok10Trace = TraceFile(
      schemaVersion: "1.0", runId: RunId("r-v10"), graphId: "g-v10", initialState: s10,
      finalState: %*{"schemaVersion": "1.0", "version": 1, "slots": {"a": "ok"}},
      records: @[
        TraceRecord(seq: 1'i64, step: 1, timestampMs: 10'i64, kind: teDeltaApplied, nodeId: NodeId("n1"),
          details: deltaToJson(Delta(sourceNode: NodeId("n1"), slotId: SlotId("a"), op: doSet, value: %"ok", step: 1)))
      ],
      status: rsCompleted
    )
    let repOk10 = replayTrace(ok10Trace, @[sl("a")])
    check(repOk10.ok)
