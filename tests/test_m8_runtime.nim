## Suite d'intégration Wave 3 M8 : C4, C5, C6.
import std/[unittest, json, options, os, atomics]
import core/[ids, types, state, trace, checkpoint, resume, accounting, events, runtime]
import channels/channels
import llm/[types as llmTypes, mock, gemini, keys]
import tools/provider
import roles/[loader, factories]

proc sl(id: string, t: SlotType = stString, def: JsonNode = nil): SlotDecl =
  result = SlotDecl(id: SlotId(id), slotType: t, defaultValue: def)

proc ch(id: string, sem: ChannelSemantics): ChannelDef =
  result = ChannelDef(id: ChannelId(id), semantics: sem, capacity: 16)

proc cr(): Option[ChannelRouter] = some(newChannelRouter())
proc mkDeps(c: LlmClient, r: seq[RoleSpec], tp = newToolProvider()): RoleRuntimeDeps =
  RoleRuntimeDeps(llmClient: c, toolProvider: tp, roles: r)
proc mkReg(c: LlmClient, r: seq[RoleSpec], g: GraphDef, tp = newToolProvider()): NodeRegistry =
  buildNodeRegistry(mkDeps(c, r, tp), g)
proc stStr(r: RunResult): string = toCanonicalJsonString(stateToJson(r.finalState))
proc mkLed(c = 1_000_000'i64): MemoryAccountingLedger = newMemoryAccountingLedger(some(c))

proc ed(id, fr, to, cid: string, k: MessageKind = mkData): EdgeDef =
  result = EdgeDef(id: EdgeId(id), fromNode: NodeId(fr), toNode: NodeId(to), kind: k, channelId: ChannelId(cid))

proc nd(id: string, cat: NodeCategory, fac = "", role = "", tool = "",
        rd: seq[string] = @[], wr: seq[string] = @[], cfg: JsonNode = nil): NodeDef =
  var rs, ws: seq[SlotId] = @[]
  for x in rd: rs.add(SlotId(x))
  for x in wr: ws.add(SlotId(x))
  result = NodeDef(id: NodeId(id), category: cat, factoryId: fac, roleId: role, toolName: tool,
    reads: rs, writes: ws, config: cfg)

proc makeSeqLlmGraph(): GraphDef =
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion, id: "m8_seq_llm", name: "M8 Sequential LLM",
    entryNode: NodeId("start"), maxSteps: 16, conflictPolicy: cpFailClosed,
    slots: @[sl("prompt", def = %"hello m8"), sl("s1"), sl("s2"), sl("s3")],
    channels: @[ch("ch_dir", csDirect)],
    nodes: @[
      nd("start", ncStart),
      nd("n1", ncLlm, FactoryLlm, "architect", wr = @["s1"], cfg = %*{"promptTemplate": "1:{{prompt}}", "outputSlot": "s1"}),
      nd("n2", ncLlm, FactoryLlm, "developer", wr = @["s2"], cfg = %*{"promptTemplate": "2:{{slot:s1}}", "outputSlot": "s2"}),
      nd("n3", ncLlm, FactoryLlm, "reviewer", wr = @["s3"], cfg = %*{"promptTemplate": "3:{{slot:s2}}", "outputSlot": "s3"}),
      nd("finish", ncEnd)
    ],
    edges: @[
      ed("e1", "start", "n1", "ch_dir", mkControl), ed("e2", "n1", "n2", "ch_dir"),
      ed("e3", "n2", "n3", "ch_dir"), ed("e4", "n3", "finish", "ch_dir", mkControl)
    ]
  )

proc makeCountingClient(counter: ptr Atomic[int], failTimeout: bool = false): LlmClient =
  let inner = newEchoMockClient("mock-model")
  let cnt = counter
  result = LlmClient(
    kind: lpMock, model: "mock-model",
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      discard cnt[].fetchAdd(1, moRelaxed)
      if failTimeout:
        result = llmErr(makeLlmError(lekTimeout, "errMockPostSendTimeout", "post-send timeout", retryable = false))
      else:
        result = inner.generate(req)
  )

suite "M8 Wave 3 Runtime Integration (C4, C5, C6, E2E Watchpoints)":
  test "C4.4 & AC4.1: 6 fragility points resume with 0 dup LLM calls":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let g = makeSeqLlmGraph()
    var baseCalls: Atomic[int]
    baseCalls.store(0, moRelaxed)
    let baseRun = runGraph(g, mkReg(makeCountingClient(addr baseCalls), catRes.catalog.roles, g), RunConfig(runId: RunId("m8-base"), channelRouter: cr()))
    check(baseRun.status == rsCompleted and baseCalls.load(moAcquire) == 3)
    let baseStateStr = stStr(baseRun)

    for pt in ["pre_barrier", "pre_publish", "post_barrier", "post_publish", "pre_checkpoint", "post_checkpoint"]:
      var partCalls: Atomic[int]
      partCalls.store(0, moRelaxed)
      let partReg = mkReg(makeCountingClient(addr partCalls), catRes.catalog.roles, g)
      let interrupted = runGraph(g, partReg, RunConfig(runId: RunId("m8-" & pt), channelRouter: cr(), interruptAt: pt))
      check(interrupted.status == rsRunning and interrupted.lastCheckpoint.isSome)
      let cp = interrupted.lastCheckpoint.get()
      check(cp.schemaVersion == CurrentSchemaVersion and cp.graphHash == computeGraphHash(g))
      let cpDec = checkpointFromJson(checkpointToJson(cp))
      check(cpDec.issue.isNone and partCalls.load(moAcquire) == 1)

      let resumed = runGraph(g, partReg, RunConfig(runId: RunId("m8-" & pt), channelRouter: cr(), resumeFrom: some(cpDec.checkpoint)))
      check(resumed.status == rsCompleted and partCalls.load(moAcquire) == 3 and stStr(resumed) == baseStateStr)
      check(resumed.lastCheckpoint.isSome and resumed.lastCheckpoint.get().completedAttempts.len >= 5)

  test "C4.1 & C4.4: fanout csQueue+csBarrier resume & terminal checkpoints":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let fanG = GraphDef(
      schemaVersion: CurrentSchemaVersion, id: "m8_fanout_bar", entryNode: NodeId("start"),
      maxSteps: 16, conflictPolicy: cpNodeIdOrder,
      slots: @[sl("prompt", def = %"fan"), sl("shared"), sl("a_out"), sl("b_out"), sl("m_out")],
      channels: @[ch("ch_bc", csBroadcast), ch("ch_q", csQueue), ch("ch_bar", csBarrier), ch("ch_dir", csDirect)],
      nodes: @[
        nd("start", ncStart),
        nd("wa", ncLlm, FactoryLlm, "architect", wr = @["a_out"], cfg = %*{"promptTemplate": "A:{{prompt}}", "outputSlot": "a_out"}),
        nd("wb_pre", ncLlm, FactoryLlm, "developer", wr = @["b_out"], cfg = %*{"promptTemplate": "BP:{{prompt}}", "outputSlot": "b_out"}),
        nd("wb", ncLlm, FactoryLlm, "reviewer", wr = @["b_out"], cfg = %*{"promptTemplate": "B:{{slot:b_out}}", "outputSlot": "b_out"}),
        nd("m", ncMerge, FactoryMerge, rd = @["a_out", "b_out"], wr = @["m_out"], cfg = %*{"outputSlot": "m_out"}),
        nd("finish", ncEnd)
      ],
      edges: @[
        ed("e1", "start", "wa", "ch_bc", mkControl), ed("e2", "start", "wb_pre", "ch_bc", mkControl),
        ed("e3", "wa", "m", "ch_bar"), ed("e4", "wb_pre", "wb", "ch_q"),
        ed("e5", "wb", "m", "ch_bar"), ed("e6", "m", "finish", "ch_dir", mkControl)
      ]
    )
    let router = newChannelRouter()
    check(router.init(fanG).isNone and not channels.hasPending(router) and channels.allPendingEnvelopes(router).len == 0)

    var calls: Atomic[int]
    calls.store(0, moRelaxed)
    let reg = mkReg(makeCountingClient(addr calls), catRes.catalog.roles, fanG)
    let cont = runGraph(fanG, reg, RunConfig(runId: RunId("fan-cont"), channelRouter: cr()))
    check(cont.status == rsCompleted and calls.load(moAcquire) == 3)

    calls.store(0, moRelaxed)
    let paused = runGraph(fanG, reg, RunConfig(runId: RunId("fan-res"), channelRouter: cr(), interruptAt: "post_barrier"))
    check(paused.status == rsRunning and paused.lastCheckpoint.isSome and paused.lastCheckpoint.get().inTransitEnvelopes.len == 2)

    let resumed = runGraph(fanG, reg, RunConfig(runId: RunId("fan-res"), channelRouter: cr(), resumeFrom: paused.lastCheckpoint))
    check(resumed.status == rsCompleted and calls.load(moAcquire) == 3 and stStr(resumed) == stStr(cont))

    calls.store(0, moRelaxed)
    let termOk = runGraph(fanG, reg, RunConfig(runId: RunId("fan-term-ok"), channelRouter: cr(), resumeFrom: resumed.lastCheckpoint))
    check(termOk.status == rsCompleted and calls.load(moAcquire) == 0)

    var failCp = resumed.lastCheckpoint.get()
    failCp.status = rsFailed
    failCp.readyNodes = @[]
    let termFail = runGraph(fanG, reg, RunConfig(runId: RunId("fan-term-fail"), channelRouter: cr(), resumeFrom: some(failCp)))
    check(termFail.status == rsFailed and calls.load(moAcquire) == 0)

  test "C4.3 & J03: post_send_timeout & unknownEffects never auto-retry":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let g = makeSeqLlmGraph()
    var calls: Atomic[int]
    calls.store(0, moRelaxed)
    let ledger = mkLed()
    let reg = mkReg(makeCountingClient(addr calls, failTimeout = true), catRes.catalog.roles, g)
    let evOut = new(seq[StreamEvent])
    let runFail = runGraph(g, reg, RunConfig(runId: RunId("j03-live"), channelRouter: cr(),
      accountingSink: some(ledger.asSink()), eventSink: newMemoryEventSink(evOut)))
    check(runFail.status == rsFailed and calls.load(moAcquire) == 1 and runFail.lastCheckpoint.isSome)
    let cpUnk = runFail.lastCheckpoint.get()
    check(cpUnk.unknownEffects.len == 1 and cpUnk.unknownEffects[0].status == eesUnknown)
    check(ledger.snapshotLedger().unknownCount == 1 and ledger.snapshotLedger().settledCount == 0)

    calls.store(0, moRelaxed)
    let evResOut = new(seq[StreamEvent])
    let resJ03 = runGraph(g, reg, RunConfig(runId: RunId("j03-live"), channelRouter: cr(),
      resumeFrom: some(cpUnk), eventSink: newMemoryEventSink(evResOut)))
    check(resJ03.status == rsFailed and calls.load(moAcquire) == 0 and resJ03.error.isSome and resJ03.error.get().code == "errUnknownExternalEffect")
    var sawErrStream = false
    for ev in evResOut[]:
      if ev.kind == sekError and ev.payload.hasKey("code") and ev.payload["code"].getStr() == "errUnknownExternalEffect": sawErrStream = true
    check(sawErrStream)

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
