## Tests unitaires et concurrents C5 : grand livre micro-USD, SI-15 et délégation BudgetTracker (AC5.1, AC5.4).
import std/[unittest, json, options, math]
import core/[ids, types, state, accounting]
import llm/[types as llmTypes, budget]
import roles/accounting_bridge
import accounting_test_support

suite "C5 AccountingSink Ledger & BudgetTracker Delegation (AC5.1, AC5.4)":
  test "C5.2: injective attemptKey encoding and unset != 0 distinction":
    check(attemptKey(mkAid("r1", "n1", "")) != attemptKey(mkAid("r1", "n1", "_empty")))
    check(attemptKey(mkAid("r1/a", "n1", "b")) != attemptKey(mkAid("r1_2Fa", "n1", "b")))

    let ledger = newMemoryAccountingLedger(some(100_000'i64))
    let sink = ledger.asSink()
    let scope = AccountingScope(runId: RunId("run_zero"), subgraphId: none(string))
    let aidZero = mkAid("run_zero", "llm_0")
    let aidUnk = mkAid("run_zero", "llm_unk")
    let aidRel = mkAid("run_zero", "llm_rel")

    check(sink.reserve(aidZero, scope, 10_000'i64).isNone)
    let r0 = ledger.getRecord(aidZero).get()
    check(r0.status == asReserved and r0.settledMicroUsd.isNone)
    check(sink.settle(aidZero, scope, 0'i64, %*{"tokens": 0}).isNone)
    let rz = ledger.getRecord(aidZero).get()
    check(rz.status == asSettled and rz.settledMicroUsd == some(0'i64))

    check(sink.reserve(aidUnk, scope, 40_000'i64).isNone and sink.markUnknown(aidUnk, scope).isNone)
    let ru = ledger.getRecord(aidUnk).get()
    check(ru.status == asUnknown and ru.settledMicroUsd.isNone)

    check(sink.reserve(aidRel, scope, 25_000'i64).isNone and sink.releaseBeforeSend(aidRel, scope).isNone)
    let rr = ledger.getRecord(aidRel).get()
    check(rr.status == asReleased and rr.settledMicroUsd.isNone)

    let snap = sink.snapshot()
    check(snap.spentMicroUsd == 0'i64 and snap.reservedMicroUsd == 0'i64 and snap.unknownHeldMicroUsd == 40_000'i64)
    check(snap.settledCount == 1 and snap.unknownCount == 1 and snap.releasedCount == 1)

    let overErr = sink.reserve(mkAid("run_zero", "llm_over"), scope, 60_001'i64)
    check(overErr.isSome and overErr.get().kind == ekBudget)

  test "C5.2: idempotent AttemptId writes and fail-closed conflicts":
    let sink = newMemoryAccountingSink(some(50_000'i64))
    let scope = AccountingScope(runId: RunId("r_idem"), subgraphId: some("sub1"))
    let aid = mkAid("r_idem", "n1", "b")

    check(sink.reserve(aid, scope, 10_000'i64).isNone and sink.reserve(aid, scope, 10_000'i64).isNone)
    let confResv = sink.reserve(aid, scope, 12_000'i64)
    check(confResv.isSome and confResv.get().kind == ekContract)

    check(sink.settle(aid, scope, 7_500'i64, %*{"ok": true}).isNone)
    check(sink.settle(aid, scope, 7_500'i64, %*{"ok": true}).isNone and sink.reserve(aid, scope, 10_000'i64).isNone)
    let confSettle = sink.settle(aid, scope, 8_000'i64, %*{"ok": true})
    check(confSettle.isSome and confSettle.get().kind == ekContract)
    check(sink.markUnknown(aid, scope).get().kind == ekContract and sink.releaseBeforeSend(aid, scope).get().kind == ekContract)

    let missingAid = mkAid("r_idem", "missing", "b")
    check(sink.settle(missingAid, scope, 100'i64, newJNull()).get().kind == ekContract)
    check(sink.markUnknown(missingAid, scope).get().kind == ekContract and sink.releaseBeforeSend(missingAid, scope).get().kind == ekContract)

    let noop = noopAccountingSink()
    check(noop.reserve(aid, scope, 999'i64).isNone and noop.settle(aid, scope, 999'i64, newJNull()).isNone and noop.snapshot().capMicroUsd.isNone)

  test "AC5.1: concurrent thread reservations enforce micro-USD ceiling atomically":
    when compileOption("threads"):
      let capMicro = 60_000'i64 # Exact room for 12 x 5,000 micro-USD out of 60 requests
      let sink = newMemoryAccountingSink(some(capMicro))
      let runId = RunId("run_conc")
      var args: array[4, AcctThreadArg]
      var threads: array[4, Thread[ptr AcctThreadArg]]
      for i in 0 .. 3:
        args[i] = AcctThreadArg(sink: sink, runId: runId, workerIdx: i)
      for i in 0 .. 3:
        createThread(threads[i], acctReserveWorker, addr args[i])
      joinThreads(threads)
      var totalOk = 0
      var totalBudgetErr = 0
      for i in 0 .. 3:
        totalOk = totalOk + args[i].okCount
        totalBudgetErr = totalBudgetErr + args[i].budgetErrCount
      check(totalOk == 12)
      check(totalBudgetErr == 48)
      let snap = sink.snapshot()
      check(snap.reservedMicroUsd == 60_000'i64)
      check(snap.reservedMicroUsd <= capMicro)
    else:
      let sink = newMemoryAccountingSink(some(15_000'i64))
      let scope = AccountingScope(runId: RunId("run_seq"), subgraphId: none(string))
      var okCount = 0
      for i in 0 ..< 5:
        let aid = AttemptId(runId: RunId("run_seq"), nodeId: NodeId("n" & $i), branch: "", attempt: 0)
        if sink.reserve(aid, scope, 5000'i64).isNone:
          okCount = okCount + 1
      check(okCount == 3)

  test "SI-15: IEEE-754-safe eurToMicroUsd boundary and microUsdToEur":
    for (eur, exp) in [(0.055, 60_500'i64), (0.005, 5_500'i64), (0.0, 0'i64)]:
      let c = eurToMicroUsd(eur)
      check(c.ok and c.microUsd == exp)
    let cTiny = eurToMicroUsd(1e-8)
    check(cTiny.ok and cTiny.microUsd >= 1'i64)
    check(abs(microUsdToEur(60_500'i64) - 0.055) < 1e-12 and abs(microUsdToEur(11_000_000'i64) - 10.0) < 1e-12)
    let cCustom = eurToMicroUsd(1.0, 1.25)
    check(cCustom.ok and cCustom.microUsd == 1_250_000'i64)
    for badEur in [-0.001, NaN, Inf, NegInf, 1e308]: check(not eurToMicroUsd(badEur).ok)
    for badRate in [0.0, -1.0, NaN, Inf]: check(not eurToMicroUsd(1.0, badRate).ok)

  test "C5.3 & AC5.4: BudgetTracker delegates strictly to AccountingSink via bridge":
    let capConv = eurToMicroUsd(0.10)
    check(capConv.ok)
    let ledger = newMemoryAccountingLedger(some(capConv.microUsd))
    let sink = ledger.asSink()
    let port = toLlmAccountingPort(sink)
    let btInit = newBudgetTracker(0.10, port = some(port))
    check(btInit.ok)
    let bt = btInit.tracker

    # Direct reserve+settle through BudgetTracker updates authoritative ledger
    let key1 = LlmAttemptKey(runId: "r_br", nodeId: "n1", branch: "main", attempt: 0)
    check(bt.reserveAttempt(key1, "", 0.02).isNone)
    let pricing = pricingForModel("gemini-2.5-flash")
    check(bt.commitAttempt(key1, "", LlmUsage(
      inputTokens: 100, outputTokens: 50, totalTokens: 150, estimatedCostEur: 0.015
    ), pricing, "gemini-2.5-flash").isNone)

    let btSnap = bt.snapshot()
    let coreSnap = sink.snapshot()
    check(coreSnap.spentMicroUsd == 16_500'i64) # 0.015 * 1.10 * 1e6
    check(btSnap.requestCount == coreSnap.settledCount)
    check(abs(btSnap.spentEur - microUsdToEur(coreSnap.spentMicroUsd)) < 1e-12)

    # Direct write on core AccountingSink is immediately visible in BudgetTracker.snapshot()
    let aid2 = AttemptId(runId: RunId("r_br"), nodeId: NodeId("n2"), branch: "main", attempt: 0)
    let scope2 = AccountingScope(runId: RunId("r_br"), subgraphId: none(string))
    check(sink.reserve(aid2, scope2, 11_000'i64).isNone)
    check(sink.settle(aid2, scope2, 11_000'i64, %*{}).isNone)
    let btSnap2 = bt.snapshot()
    check(btSnap2.requestCount == 2)
    check(abs(btSnap2.spentEur - 0.025) < 1e-12)

    # Bridge context helpers & J03 unknown effect outcome
    let aid3 = AttemptId(runId: RunId("r_br"), nodeId: NodeId("n3"), branch: "main", attempt: 0)
    var ctx = NodeContext(
      runId: RunId("r_br"),
      step: 2,
      node: NodeDef(id: NodeId("n3"), category: ncLlm),
      activationId: aid3,
      accountingScope: scope2,
      accounting: sink,
      preReservedMicroUsd: 0'i64
    )
    let baseReq = LlmRequest(model: "gemini-2.5-flash", messages: @[LlmMessage(role: lrUser, content: "hi")])
    let resvCtx = reserveForLlmContext(ctx, baseReq, "gemini-2.5-flash")
    check(resvCtx.ok)
    check(resvCtx.reservedMicroUsd > 0'i64)
    ctx.preReservedMicroUsd = resvCtx.reservedMicroUsd
    let enriched = buildLlmAccountingRequest(ctx, baseReq)
    check(enriched.attemptKey == some(toLlmAttemptKey(aid3)))
    check(enriched.preReservedAttempt0)
    check(enriched.accountingPort.isSome)

    # Release on lease refusal (C5.4) clears pre-reservation without touching spent
    check(releaseBeforeSendForLlmContext(ctx, 0).isNone)
    check(sink.snapshot().releasedCount == 1)
    check(sink.snapshot().spentMicroUsd == 27_500'i64)

    let unkOutcome = buildUnknownEffectOutcome(
      ctx, 3'i64, "llm_generate", makeError(ekTimeout, "errTimeout", "post-send timeout", NodeId("n3"), 2)
    )
    check(unkOutcome.status == eesUnknown)
    check(unkOutcome.epoch == 3'i64)
    check(unkOutcome.activationId == aid3)
