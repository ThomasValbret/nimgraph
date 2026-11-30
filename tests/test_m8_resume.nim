## Suite d'intégration Wave 3 M8 : reprise multi-run, points de fragilité et J03 (C4, AC4.1, J03).
import std/[unittest, json, options, atomics]
import core/[ids, types, checkpoint, resume, accounting, events, runtime]
import channels/channels
import roles/[loader, factories]
import m8_test_support

suite "M8 Wave 3 Runtime Integration: Resume & J03 (C4)":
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
