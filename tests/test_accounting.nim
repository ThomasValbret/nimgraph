## Tests unitaires et concurrents pour C5 AccountingSink, SI-15 et BudgetTracker consommateur (AC5.1-AC5.4).
import std/[unittest, json, options, math]
import core/[ids, types, state, accounting]
import llm/[types as llmTypes, keys, budget, mock, gemini, openai_compat]
import roles/accounting_bridge

type
  ScriptedHttpBox = ref object
    callCount: int
    outcomes: seq[HttpTransportResult]

proc makeScriptedHttpTransport(box: ScriptedHttpBox): HttpTransport =
  result = HttpTransport(
    send: proc(req: HttpRequest): HttpTransportResult {.gcsafe.} =
      discard req
      let idx = box.callCount
      box.callCount = box.callCount + 1
      if idx < box.outcomes.len:
        result = box.outcomes[idx]
      else:
        result = box.outcomes[^1]
  )

when compileOption("threads"):
  type
    AcctThreadArg = object
      sink: AccountingSink
      runId: RunId
      workerIdx: int
      okCount: int
      budgetErrCount: int

  proc acctReserveWorker(arg: ptr AcctThreadArg) {.thread.} =
    let scope = AccountingScope(runId: arg[].runId, subgraphId: none(string))
    for i in 0 ..< 15:
      let aid = AttemptId(
        runId: arg[].runId,
        nodeId: NodeId("n_" & $arg[].workerIdx & "_" & $i),
        branch: "b0",
        attempt: Natural(0)
      )
      let errOpt = arg[].sink.reserve(aid, scope, 5000'i64)
      if errOpt.isNone:
        arg[].okCount = arg[].okCount + 1
      elif errOpt.get().kind == ekBudget:
        arg[].budgetErrCount = arg[].budgetErrCount + 1

proc mkAid(r, n: string, b = "main", a = 0): AttemptId =
  AttemptId(runId: RunId(r), nodeId: NodeId(n), branch: b, attempt: Natural(a))

suite "C5 AccountingSink, SI-15 & BudgetTracker Consumer (AC5.1-AC5.4)":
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

  test "AC5.2, AC5.3 & J03: pre-send retry, post-send no-auto-retry (Mock/Gemini/OpenAI), and EventSink bridge":
    let aidBase = AttemptId(runId: RunId("r_ret"), nodeId: NodeId("n_llm"), branch: "b0", attempt: 0)
    let aidRetry1 = AttemptId(runId: RunId("r_ret"), nodeId: NodeId("n_llm"), branch: "b0", attempt: 1)
    let userMsg = @[LlmMessage(role: lrUser, content: "hello")]
    let req0 = LlmRequest(attemptKey: some(toLlmAttemptKey(aidBase)), messages: userMsg)
    template mkPort(l: MemoryAccountingLedger): LlmAccountingPort = toLlmAccountingPort(l.asSink())
    template led(): MemoryAccountingLedger = newMemoryAccountingLedger(some(1_000_000'i64))

    # 1. Pre-send transport error -> releaseBeforeSend + retry succeeds on Attempt 1
    let ledger1 = led()
    let sink1 = ledger1.asSink()
    let clientRetryOk = newMockLlmClient(MockLlmConfig(
      model: "gemini-2.5-flash", mode: mmSequence, accountingPort: some(toLlmAccountingPort(sink1)),
      retryEnabled: true, maxTransportRetries: 1,
      rules: @[MockRule(error: some(makeLlmError(lekNetwork, "errSimNet", "connect reset", retryable = true)), postSend: false),
               MockRule(response: LlmResponse(content: "ok after retry"))]
    ))
    let resRetryOk = clientRetryOk.generate(req0)
    check(resRetryOk.ok and resRetryOk.response.content == "ok after retry")
    check(ledger1.getRecord(aidBase).get().status == asReleased and ledger1.getRecord(aidRetry1).get().status == asSettled)
    check(sink1.snapshot().releasedCount == 1 and sink1.snapshot().unknownCount == 0 and sink1.snapshot().settledCount == 1)

    # 2. J03: postSend=true + retryable=true + follow-up rule MUST NOT auto-retry
    let ledgerJ03Rule = led()
    let clientJ03Rule = newMockLlmClient(MockLlmConfig(
      model: "gemini-2.5-flash", mode: mmSequence, accountingPort: some(mkPort(ledgerJ03Rule)),
      rules: @[MockRule(error: some(makeLlmError(lekTimeout, "errSimTimeout", "timeout after send", retryable = true)), postSend: true),
               MockRule(response: LlmResponse(content: "converted"))]
    ))
    let resJ03Rule = clientJ03Rule.generate(req0)
    check(not resJ03Rule.ok and resJ03Rule.error.get().kind == lekTimeout)
    check(ledgerJ03Rule.getRecord(aidBase).get().status == asUnknown and ledgerJ03Rule.getRecord(aidBase).get().settledMicroUsd.isNone)
    check(ledgerJ03Rule.getRecord(aidRetry1).isNone and ledgerJ03Rule.snapshotLedger().unknownCount == 1 and ledgerJ03Rule.snapshotLedger().settledCount == 0)

    # 3. J03: simulatePostSendTimeout=true with default retryEnabled=true yields unknownCount=1 (0 auto-retries)
    let ledgerSimTo = led()
    let clientSimTo = newMockLlmClient(MockLlmConfig(
      model: "gemini-2.5-flash", mode: mmEcho, accountingPort: some(mkPort(ledgerSimTo)), simulatePostSendTimeout: true
    ))
    let resSimTo = clientSimTo.generate(req0)
    check(not resSimTo.ok and resSimTo.error.get().kind == lekTimeout and ledgerSimTo.getRecord(aidBase).get().status == asUnknown)
    check(ledgerSimTo.getRecord(aidRetry1).isNone and ledgerSimTo.snapshotLedger().unknownCount == 1)

    # 4. retryEnabled = false disables pre-send transport retry
    let ledgerNoRetry = led()
    let clientNoRetry = newMockLlmClient(MockLlmConfig(
      model: "gemini-2.5-flash", mode: mmSequence, accountingPort: some(mkPort(ledgerNoRetry)),
      retryEnabled: false, maxTransportRetries: 2,
      rules: @[MockRule(error: some(makeLlmError(lekNetwork, "errSimNet", "connect reset", retryable = true)), postSend: false),
               MockRule(response: LlmResponse(content: "should not reach"))]
    ))
    let resNoRetry = clientNoRetry.generate(req0)
    check(not resNoRetry.ok and resNoRetry.error.get().kind == lekNetwork)
    check(ledgerNoRetry.getRecord(aidBase).get().status == asReleased and ledgerNoRetry.getRecord(aidRetry1).isNone)

    # 5. Offline Gemini & OpenAI-compat: lekNetwork retries (pre-send), lekTimeout does NOT auto-retry (J03)
    const gemBody = """{"candidates":[{"content":{"parts":[{"text":"gem ok"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":5,"totalTokenCount":15}}"""
    const oaiBody = """{"model":"gpt-4o-mini","choices":[{"message":{"role":"assistant","content":"oai ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}"""
    let netErr = some(makeLlmError(lekNetwork, "errHttpNet", "reset", retryable = true))
    let toErr = some(makeLlmError(lekTimeout, "errHttpTimeout", "timed out", retryable = true))
    template runG(e: Option[LlmError], b: string): auto =
      let bx = ScriptedHttpBox(outcomes: @[HttpTransportResult(ok: false, error: e), HttpTransportResult(ok: true, response: HttpResponse(statusCode: 200, body: b))])
      let lg = led()
      let r = newGeminiLlmClient(GeminiConfig(apiKey: initSecret("AIza_fake_offline_key"), model: "gemini-2.5-flash",
        accountingPort: some(mkPort(lg)), transport: some(makeScriptedHttpTransport(bx)))).generate(req0)
      (bx, lg, r)
    template runO(e: Option[LlmError], b: string): auto =
      let bx = ScriptedHttpBox(outcomes: @[HttpTransportResult(ok: false, error: e), HttpTransportResult(ok: true, response: HttpResponse(statusCode: 200, body: b))])
      let lg = led()
      let r = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(apiKey: initSecret("sk_fake_offline_key"), model: "gpt-4o-mini",
        accountingPort: some(mkPort(lg)), transport: some(makeScriptedHttpTransport(bx)))).generate(req0)
      (bx, lg, r)
    let (gemNetBox, gemNetL, gemNetR) = runG(netErr, gemBody)
    check(gemNetR.ok and gemNetR.response.content == "gem ok" and gemNetBox.callCount == 2)
    check(gemNetL.getRecord(aidBase).get().status == asReleased and gemNetL.getRecord(aidRetry1).get().status == asSettled)
    let (gemToBox, gemToL, gemToR) = runG(toErr, "{}")
    check(not gemToR.ok and gemToR.error.get().kind == lekTimeout and gemToBox.callCount == 1)
    check(gemToL.getRecord(aidBase).get().status == asUnknown and gemToL.getRecord(aidRetry1).isNone)
    let (oaiNetBox, oaiNetL, oaiNetR) = runO(netErr, oaiBody)
    check(oaiNetR.ok and oaiNetR.response.content == "oai ok" and oaiNetBox.callCount == 2)
    check(oaiNetL.getRecord(aidBase).get().status == asReleased and oaiNetL.getRecord(aidRetry1).get().status == asSettled)
    let (oaiToBox, oaiToL, oaiToR) = runO(toErr, "{}")
    check(not oaiToR.ok and oaiToR.error.get().kind == lekTimeout and oaiToBox.callCount == 1)
    check(oaiToL.getRecord(aidBase).get().status == asUnknown and oaiToL.getRecord(aidRetry1).isNone)

    # 6. C6.3: bridge round-trips ekChannel/errEventSinkSaturated without collapsing into ekNode
    let satLlm = runtimeErrorToLlmError(makeError(ekChannel, "errEventSinkSaturated", "Saturated"))
    let backRt = llmErrorToRuntimeError(satLlm, NodeId("n1"), 2)
    check(satLlm.code == "errEventSinkSaturated" and backRt.kind == ekChannel and backRt.code == "errEventSinkSaturated")

  test "C6.3: toAccountingSink & relPreErr preserve non-sat ekChannel & meta":
    proc runC63() =
      let dm = %*{"runtimeErrorKind": "channel", "disk": "full", "errno": 28}
      let chPort = LlmAccountingPort(
        reserve: proc(k: LlmAttemptKey, s: string, est: int64): Option[LlmError] {.gcsafe.} =
          discard (k, s, est); some(makeLlmError(lekProvider, "errEventSinkOther", "sink", meta = %*{"disk": "full"})),
        settle: proc(k: LlmAttemptKey, s: string, act: int64, u: JsonNode): Option[LlmError] {.gcsafe.} =
          discard (k, s, act, u); some(makeLlmError(lekProvider, "errNdjsonWriteFailed", "wr", meta = dm)),
        releaseBeforeSend: proc(k: LlmAttemptKey, s: string): Option[LlmError] {.gcsafe.} =
          discard (k, s); some(makeLlmError(lekProvider, "errNdjsonWriteFailed", "wr", meta = dm))
      )
      let sink = toAccountingSink(chPort)
      let aid = mkAid("rm", "n1", "b0")
      let sc = AccountingScope(runId: RunId("rm"), subgraphId: none(string))
      let rErr = sink.reserve(aid, sc, 100'i64)
      check(rErr.isSome and rErr.get().kind == ekChannel and rErr.get().code == "errEventSinkOther" and rErr.get().meta["disk"].getStr() == "full")
      let sErr = sink.settle(aid, sc, 100'i64, newJObject())
      check(sErr.isSome and sErr.get().kind == ekChannel and sErr.get().code == "errNdjsonWriteFailed" and sErr.get().meta["disk"].getStr() == "full" and sErr.get().meta["errno"].getInt() == 28)
      let preReq = LlmRequest(attemptKey: some(toLlmAttemptKey(aid)), preReservedAttempt0: true, accountingPort: some(chPort), messages: @[LlmMessage(role: lrUser, content: "hi")])
      let gemPre = newGeminiLlmClient(GeminiConfig(apiKey: initSecret(""), model: "gemini-2.5-flash")).generate(preReq)
      check(not gemPre.ok and gemPre.error.get().code == "errNdjsonWriteFailed" and gemPre.error.get().meta["disk"].getStr() == "full")
      let nrPort = LlmAccountingPort(reserve: proc(k: LlmAttemptKey, s: string, est: int64): Option[LlmError] {.gcsafe.} = discard (k, s, est); none(LlmError), releaseBeforeSend: chPort.releaseBeforeSend)
      let okCb = proc(): Option[LlmError] {.gcsafe.} = none(LlmError)
      let estR = executeWithAttemptAccounting(nil, some(nrPort), preReq, ModelPricing(inputEurPerMillion: NaN), false, 0, okCb,
        proc(i: int): tuple[res: LlmResult, postSendTimeout: bool] {.gcsafe.} = discard i; (llmOk(LlmResponse(content: "ok")), false))
      let actR = executeWithAttemptAccounting(nil, some(nrPort), preReq, pricingForModel("gemini-2.5-flash"), false, 0, okCb,
        proc(i: int): tuple[res: LlmResult, postSendTimeout: bool] {.gcsafe.} = discard i; (llmOk(LlmResponse(content: "ok", usage: LlmUsage(estimatedCostEur: 1e18))), false))
      check(not estR.ok and estR.error.get().code == "errNdjsonWriteFailed" and estR.error.get().meta["disk"].getStr() == "full")
      check(not actR.ok and actR.error.get().code == "errNdjsonWriteFailed" and actR.error.get().meta["disk"].getStr() == "full")
    runC63()
