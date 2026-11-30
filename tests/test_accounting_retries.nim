## Tests C5 & C6.3 : retries pré-envoi, non-relance J03 post-envoi et propagation d'erreurs EventSink (AC5.2, AC5.3, J03).
import std/[unittest, json, options, math]
import core/[ids, types, accounting]
import llm/[types as llmTypes, keys, budget, mock, gemini, openai_compat]
import roles/accounting_bridge
import accounting_test_support

suite "C5 Retries, J03 & EventSink Bridge Errors (AC5.2, AC5.3, C6.3)":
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
