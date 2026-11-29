# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Suite de tests hors-ligne des clients LLM, secrets .keys et garde budgétaire (T1, T4, T5, T9, I1, I2, R2, R9, R12, R28, R36, R37).
import std/[unittest, json, options, strutils, os, math]
import llm/llm

type
  CapturedTransport = ref object
    requests: seq[HttpRequest]
    nextResult: HttpTransportResult
    callCount: int

  ChunkCollector = ref object
    chunks: seq[string]

proc makeChunkCollector(col: ChunkCollector): LlmChunkProc =
  result = proc(chunk: string) {.gcsafe.} =
    col.chunks.add(chunk)

proc makeMockTransport(box: CapturedTransport): HttpTransport =
  result = HttpTransport(
    send: proc(req: HttpRequest): HttpTransportResult {.gcsafe.} =
      box.callCount = box.callCount + 1
      box.requests.add(req)
      result = box.nextResult
  )

when compileOption("threads"):
  type
    BudgetThreadTask = object
      tracker: BudgetTracker
      pricing: ModelPricing
      succeeded: int
      rejected: int

  proc budgetWorker(arg: ptr BudgetThreadTask) {.thread.} =
    for i in 0 ..< 10:
      let resv = reserveCall(arg[].tracker, 0.005)
      if resv.ok:
        let errOpt = commitCall(
          arg[].tracker,
          resv.reservedEur,
          LlmUsage(inputTokens: 1000, outputTokens: 500, totalTokens: 1500, estimatedCostEur: 0.005),
          arg[].pricing
        )
        if errOpt.isNone:
          arg[].succeeded = arg[].succeeded + 1
        else:
          arg[].rejected = arg[].rejected + 1
      else:
        arg[].rejected = arg[].rejected + 1

suite "LLM Providers, Keys & Budget (T1, T4, T5, T9, R2, R28, R36, R37)":
  test "T1: static audit of forbidden imports and zero inheritance in src/llm":
    const llmFiles = [
      staticRead("../src/llm/types.nim"),
      staticRead("../src/llm/keys.nim"),
      staticRead("../src/llm/budget.nim"),
      staticRead("../src/llm/mock.nim"),
      staticRead("../src/llm/replay.nim"),
      staticRead("../src/llm/gemini.nim"),
      staticRead("../src/llm/openai_compat.nim"),
      staticRead("../src/llm/llm.nim")
    ]
    for src in llmFiles:
      for pat in ["of RootObj", "of CatchableError", "of Exception"]:
        check(not src.contains(pat))
      for line in src.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in [
            "core", "channels", "tools", "store", "roles", "motifs", "cli",
            "sha1", "threadpool"
          ]:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))
            check(not trimmed.contains("," & modName))

    # defaultHttpTransport fails closed on invalid method / empty URL without network
    let t = defaultHttpTransport()
    let badMeth = t.send(HttpRequest(httpMethod: "BOGUS", url: "https://example.invalid"))
    check(not badMeth.ok)
    check(badMeth.error.get().kind == lekInvalidRequest)
    let emptyUrl = t.send(HttpRequest(httpMethod: "POST", url: ""))
    check(not emptyUrl.ok)
    check(emptyUrl.error.get().kind == lekInvalidRequest)

  test "R37: synthetic .keys parsing, secret masking, and redaction":
    let tmpDir = getTempDir() / ("nimgraph_test_keys_" & $getCurrentProcessId())
    createDir(tmpDir)
    let keysPath = tmpDir / "synthetic.keys"
    try:
      let fakeGitToken = "ghp_synthetic_secret_token_123456"
      let fakeGemini = "AIzaSy_Synthetic_Gemini_Secret_987654"
      let fakeOpenAi = "sk-synthetic-openai-secret-abcdef"
      let syntheticContent =
        "# Synthetic test fixture\n" &
        "\n" &
        "githubname: \"synthetic-user\"\n" &
        "githubkey: '" & fakeGitToken & "'\n" &
        "geminikey: " & fakeGemini & "\n" &
        "openaikey: \"" & fakeOpenAi & "\"\n" &
        "custom_extra: extra_secret_value\n"
      writeFile(keysPath, syntheticContent)

      let loaded = loadKeysFile(keysPath)
      check(loaded.ok)
      check(loaded.keys.githubName == "synthetic-user")
      check(loaded.keys.githubKey.unsafeReveal() == fakeGitToken)
      check(loaded.keys.geminiKey.unsafeReveal() == fakeGemini)
      check(loaded.keys.openaiKey.unsafeReveal() == fakeOpenAi)
      check(loaded.keys.extra.len == 1)
      check(loaded.keys.extra[0].key == "custom_extra")
      check(loaded.keys.extra[0].value.unsafeReveal() == "extra_secret_value")

      # Secret masking on $ and repr (including KeysLoadResult)
      let secStr = $loaded.keys.geminiKey
      let secRepr = repr(loaded.keys.geminiKey)
      let cfgStr = $loaded.keys
      let cfgRepr = repr(loaded.keys)
      let resStr = $loaded
      let resRepr = repr(loaded)
      for secret in [fakeGitToken, fakeGemini, fakeOpenAi, "extra_secret_value"]:
        check(not secStr.contains(secret))
        check(not secRepr.contains(secret))
        check(not cfgStr.contains(secret))
        check(not cfgRepr.contains(secret))
        check(not resStr.contains(secret))
        check(not resRepr.contains(secret))

      # Longest-first secret redaction + single-pass avoids re-redacting [REDACTED]
      let masked = redactSecrets(
        "auth failed for abc and abcdef_longer and " & fakeGemini,
        @["abc", "abcdef_longer", fakeGemini]
      )
      check(masked == "auth failed for [REDACTED] and [REDACTED] and [REDACTED]")
      let singlePass = redactSecrets(
        "leak secret_token_full and ED",
        @["secret_token_full", "ED"]
      )
      check(singlePass == "leak [REDACTED] and [REDACTED]")
      check(not redactSecrets("key=" & fakeOpenAi, loaded.keys).contains(fakeOpenAi))

      # UTF-8 BOM stripping and inline # comments (unquoted stripped, quoted preserved)
      let bomAndComments =
        "\xEF\xBB\xBFgemini_key: AIza_bom_secret # inline comment\n" &
        "openai_key: \"sk-keep#inside\" # trailing comment\n" &
        "github_key: 'ghp_keep # single'\n" &
        "github_name: bom-user # comment\n"
      let parsedBom = parseKeysContent(bomAndComments)
      check(parsedBom.ok)
      check(parsedBom.keys.geminiKey.unsafeReveal() == "AIza_bom_secret")
      check(parsedBom.keys.openaiKey.unsafeReveal() == "sk-keep#inside")
      check(parsedBom.keys.githubKey.unsafeReveal() == "ghp_keep # single")
      check(parsedBom.keys.githubName == "bom-user")
      check(parsedBom.keys.extra.len == 0)

      # Malformed line must fail closed and omit raw line text
      let badLineSecret = "super_secret_without_colon"
      let malformed = parseKeysContent("geminikey: ok\n" & badLineSecret & "\n")
      check(not malformed.ok)
      check(malformed.error.isSome)
      check(malformed.error.get().kind == lekParse)
      check(not malformed.error.get().message.contains(badLineSecret))

      # Missing file fails closed without raising
      let missing = loadKeysFile(tmpDir / "nonexistent.keys")
      check(not missing.ok)
      check(missing.error.get().kind == lekNotFound)
    finally:
      if dirExists(tmpDir):
        removeDir(tmpDir)

  test "R36: BudgetTracker strict < 10.0 EUR cap, reservation lifecycle, and concurrency":
    for badCap in [-1.0, 0.0, 10.0, 10.01, NaN, Inf, NegInf]:
      let initBad = newBudgetTracker(badCap)
      check(not initBad.ok)
      check(initBad.error.get().kind == lekBudget)

    let initMaxOk = newBudgetTracker(9.99)
    check(initMaxOk.ok)

    let initTight = newBudgetTracker(0.05)
    check(initTight.ok)
    let bt = initTight.tracker
    let pricing = pricingForModel("gemini-2.5-flash")

    check(bt.canSpend(0.05))
    check(not bt.canSpend(0.06))

    let r1 = reserveCall(bt, 0.03)
    check(r1.ok)
    let rTooBig = reserveCall(bt, 0.03)
    check(not rTooBig.ok)
    check(rTooBig.error.get().kind == lekBudget)

    # Release and re-reserve
    releaseReservation(bt, r1.reservedEur)
    check(bt.snapshot().reservedEur == 0.0)

    let r2 = reserveCall(bt, 0.04)
    check(r2.ok)
    let cErr = commitCall(bt, r2.reservedEur, LlmUsage(
      inputTokens: 1000, outputTokens: 200, totalTokens: 1200, estimatedCostEur: 0.035
    ), pricing)
    check(cErr.isNone)
    let snap = bt.snapshot()
    check(snap.requestCount == 1)
    check(snap.inputTokens == 1000)
    check(snap.outputTokens == 200)
    check(abs(snap.spentEur - 0.035) < 1e-9)
    check(snap.reservedEur == 0.0)
    check(not bt.canSpend(0.02))

    # Overflow in estimateCostEur must return Inf (never 0.0) and fail closed
    let overflowPricing = ModelPricing(inputEurPerMillion: 1e308, outputEurPerMillion: 1e308)
    let overflowCost = estimateCostEur(10_000_000'i64, 10_000_000'i64, overflowPricing)
    check(classify(overflowCost) == fcInf)
    check(not bt.canSpend(overflowCost))
    let rOverflow = reserveCall(bt, overflowCost)
    check(not rOverflow.ok)
    check(rOverflow.error.get().kind == lekBudget)
    check(estimateCostEur(-100'i64, -50'i64, pricing) == 0.0)

    # commitCall rejects NaN/Inf/NegInf/<0.0 estimatedCostEur fail-closed without fallback
    let btCheck = newBudgetTracker(0.50).tracker
    for badCost in [NaN, Inf, NegInf, -0.01]:
      let rTmp = reserveCall(btCheck, 0.02)
      check(rTmp.ok)
      let badCommit = commitCall(btCheck, rTmp.reservedEur, LlmUsage(
        inputTokens: 1000, outputTokens: 500, totalTokens: 1500, estimatedCostEur: badCost
      ), pricing)
      check(badCommit.isSome)
      check(badCommit.get().kind == lekBudget)
      check(badCommit.get().code == "errInvalidUsageCost")
      check(btCheck.snapshot().reservedEur == 0.0)
      check(btCheck.snapshot().spentEur == 0.0)

    # commitCall with estimatedCostEur == 0.0 computes from tokens and fails closed on overflow
    let rZero = reserveCall(btCheck, 0.02)
    check(rZero.ok)
    let zeroOverflowCommit = commitCall(btCheck, rZero.reservedEur, LlmUsage(
      inputTokens: 10_000_000, outputTokens: 10_000_000, totalTokens: 20_000_000, estimatedCostEur: 0.0
    ), overflowPricing)
    check(zeroOverflowCommit.isSome)
    check(zeroOverflowCommit.get().kind == lekBudget)
    check(zeroOverflowCommit.get().code == "errInvalidUsageCost")
    check(btCheck.snapshot().reservedEur == 0.0)

    when compileOption("threads"):
      let concInit = newBudgetTracker(0.055)
      check(concInit.ok)
      var tasks: array[4, BudgetThreadTask]
      var threads: array[4, Thread[ptr BudgetThreadTask]]
      for i in 0 .. 3:
        tasks[i] = BudgetThreadTask(tracker: concInit.tracker, pricing: pricing)
      for i in 0 .. 3:
        createThread(threads[i], budgetWorker, addr tasks[i])
      joinThreads(threads)
      let cSnap = concInit.tracker.snapshot()
      check(cSnap.spentEur <= 0.055 + 1e-9)
      check(cSnap.requestCount == 11)
      check(cSnap.reservedEur == 0.0)

  test "MockLlmClient modes, UTF-8 safe streaming, tool calls, and errors":
    # Sequence mode + exhaustion
    let seqClient = newScriptedMockClient(@[
      LlmResponse(
        content: "Héllo 🌍 world",
        toolCalls: @[LlmToolCall(id: "c1", name: "dev_file_read", arguments: %*{"path": "README.md"})]
      )
    ])
    let col = ChunkCollector()
    let s1 = seqClient.generateStream(
      LlmRequest(messages: @[LlmMessage(role: lrUser, content: "hi")]),
      makeChunkCollector(col)
    )
    check(s1.ok)
    check(col.chunks.join("") == "Héllo 🌍 world")
    check(s1.response.toolCalls.len == 1)
    check(s1.response.toolCalls[0].name == "dev_file_read")

    let exhausted = seqClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "again")]))
    check(not exhausted.ok)
    check(exhausted.error.get().kind == lekNotFound)

    # Pattern mode + simulated error
    let patClient = newMockLlmClient(MockLlmConfig(
      mode: mmPattern,
      rules: @[
        MockRule(containsText: "fail", error: some(makeLlmError(lekRateLimit, "errRate", "slow down"))),
        MockRule(containsText: "sql", response: LlmResponse(content: "SELECT 1"))
      ],
      defaultResponse: LlmResponse(content: "fallback")
    ))
    let rFail = patClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "please fail")]))
    check(not rFail.ok)
    check(rFail.error.get().kind == lekRateLimit)
    let rSql = patClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "run sql check")]))
    check(rSql.ok)
    check(rSql.response.content == "SELECT 1")
    let rDef = patClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "other")]))
    check(rDef.ok)
    check(rDef.response.content == "fallback")

    # Echo mode
    let echoClient = newEchoMockClient()
    let rEcho = echoClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "ping")]))
    check(rEcho.ok)
    check(rEcho.response.content == "ping")

  test "T4, T5, R28: ReplayLlmClient strict schemaVersion, canonical round-trip, and modes":
    # Reject missing / invalid schemaVersion
    check(not replayTraceFromJson(%*{"entries": []}).ok)
    check(not replayTraceFromJson(%*{"schemaVersion": 1, "entries": []}).ok)
    check(not replayTraceFromJson(%*{"schemaVersion": "2.0", "entries": []}).ok)
    let badClient = newReplayLlmClient(ReplayTrace(schemaVersion: "2.0", entries: @[]))
    check(not badClient.ok)
    check(badClient.error.get().kind == lekVersion)

    # Reject negative usage fields, non-finite cost, and non-object toolCall.arguments
    for badUsage in [
      %*{"inputTokens": -1},
      %*{"outputTokens": -2},
      %*{"totalTokens": -3},
      %*{"estimatedCostEur": -0.5}
    ]:
      let badTraceRes = replayTraceFromJson(%*{
        "schemaVersion": "1.0",
        "entries": [{"response": {"content": "ok", "usage": badUsage}}]
      })
      check(not badTraceRes.ok)
      check(badTraceRes.error.get().kind == lekParse)

    var nanUsageNode = %*{"schemaVersion": "1.0", "entries": [{"response": {"content": "ok", "usage": {}}}]}
    nanUsageNode["entries"][0]["response"]["usage"]["estimatedCostEur"] = newJFloat(NaN)
    let nanTraceRes = replayTraceFromJson(nanUsageNode)
    check(not nanTraceRes.ok)
    check(nanTraceRes.error.get().kind == lekParse)

    for badArgs in [%*123, %*["a"], %*"str"]:
      let badTcRes = replayTraceFromJson(%*{
        "schemaVersion": "1.0",
        "entries": [{"response": {"toolCalls": [{"name": "t", "arguments": badArgs}]}}]
      })
      check(not badTcRes.ok)
      check(badTcRes.error.get().kind == lekParse)

    let nullArgsRes = replayTraceFromJson(%*{
      "schemaVersion": "1.0",
      "entries": [{"response": {"toolCalls": [{"name": "t", "arguments": nil}]}}]
    })
    check(nullArgsRes.ok)
    check(nullArgsRes.trace.entries[0].response.toolCalls[0].arguments.kind == JObject)

    # computeRequestKey includes temperature and maxTokens when isSome
    let reqBase = LlmRequest(model: "m", messages: @[LlmMessage(role: lrUser, content: "hi")])
    let reqTempA = LlmRequest(model: "m", messages: @[LlmMessage(role: lrUser, content: "hi")], temperature: some(0.1))
    let reqTempB = LlmRequest(model: "m", messages: @[LlmMessage(role: lrUser, content: "hi")], temperature: some(0.9))
    let reqMax = LlmRequest(model: "m", messages: @[LlmMessage(role: lrUser, content: "hi")], maxTokens: some(64))
    check(computeRequestKey(reqBase) != computeRequestKey(reqTempA))
    check(computeRequestKey(reqTempA) != computeRequestKey(reqTempB))
    check(computeRequestKey(reqBase) != computeRequestKey(reqMax))

    let req1 = LlmRequest(
      model: "gemini-2.5-flash",
      systemPrompt: "sys",
      messages: @[LlmMessage(role: lrUser, content: "first")]
    )
    let req2 = LlmRequest(
      model: "gemini-2.5-flash",
      systemPrompt: "sys",
      messages: @[LlmMessage(role: lrUser, content: "second")]
    )
    let trace = ReplayTrace(
      schemaVersion: CurrentLlmSchemaVersion,
      entries: @[
        ReplayEntry(
          requestKey: computeRequestKey(req1),
          model: "gemini-2.5-flash",
          response: LlmResponse(content: "ans1", finishReason: "STOP"),
          chunks: @["an", "s1"]
        ),
        ReplayEntry(
          requestKey: computeRequestKey(req2),
          model: "gemini-2.5-flash",
          response: LlmResponse(content: "ans2", finishReason: "STOP")
        ),
        ReplayEntry(
          requestKey: "err_key",
          model: "gemini-2.5-flash",
          error: some(makeLlmError(lekRateLimit, "errReplayedRate", "replayed error"))
        )
      ]
    )

    let tmpDir = getTempDir() / ("nimgraph_test_replay_" & $getCurrentProcessId())
    createDir(tmpDir)
    let tracePath = tmpDir / "trace.json"
    try:
      check(saveReplayTrace(tracePath, trace).isNone)
      let reloaded = loadReplayTrace(tracePath)
      check(reloaded.ok)
      check($replayTraceToJson(reloaded.trace) == $replayTraceToJson(trace))

      # Sequential mode + stream
      let seqRep = newReplayLlmClient(reloaded.trace, mode = rmSequential)
      check(seqRep.ok)
      let col = ChunkCollector()
      let g1 = seqRep.client.generateStream(req1, makeChunkCollector(col))
      check(g1.ok)
      check(col.chunks == @["an", "s1"])
      let g2 = seqRep.client.generate(req2)
      check(g2.ok)
      check(g2.response.content == "ans2")
      let gErr = seqRep.client.generate(req1)
      check(not gErr.ok)
      check(gErr.error.get().code == "errReplayedRate")
      let g3 = seqRep.client.generate(req1)
      check(not g3.ok)
      check(g3.error.get().kind == lekNotFound)

      # By-request-key mode
      let keyRep = newReplayLlmClient(reloaded.trace, mode = rmByRequestKey)
      check(keyRep.ok)
      check(keyRep.client.generate(req2).response.content == "ans2")
      check(keyRep.client.generate(req1).response.content == "ans1")
      let miss = keyRep.client.generate(LlmRequest(model: "gemini-2.5-flash",
        messages: @[LlmMessage(role: lrUser, content: "unknown")]))
      check(not miss.ok)
      check(miss.error.get().kind == lekNotFound)
    finally:
      if dirExists(tmpDir):
        removeDir(tmpDir)

  test "GeminiLlmClient v1beta request mapping, SSE streaming, tool grouping, redaction, and budget gate":
    let fakeKey = "AIzaSy_Test_Only_Fake_Key_0001"
    let box = CapturedTransport(
      nextResult: HttpTransportResult(
        ok: true,
        response: HttpResponse(
          statusCode: 200,
          body: $(%*{
            "candidates": [{
              "content": {
                "parts": [
                  {"text": "Checking files."},
                  {"functionCall": {"name": "dev_file_read", "args": {"path": "docs/SPEC.md"}}}
                ]
              },
              "finishReason": "STOP"
            }],
            "usageMetadata": {
              "promptTokenCount": 120,
              "candidatesTokenCount": 30,
              "totalTokenCount": 150
            }
          })
        )
      )
    )
    let btRes = newBudgetTracker(0.50)
    check(btRes.ok)

    let client = newGeminiLlmClient(GeminiConfig(
      apiKey: initSecret(fakeKey),
      model: "gemini-2.5-flash",
      budget: btRes.tracker,
      transport: some(makeMockTransport(box))
    ))

    let req = LlmRequest(
      systemPrompt: "Be concise.",
      messages: @[
        LlmMessage(role: lrUser, content: "Inspect"),
        LlmMessage(role: lrAssistant, content: "", toolCalls: @[
          LlmToolCall(id: "c1", name: "t1", arguments: %*{"a": 1}),
          LlmToolCall(id: "c2", name: "t2", arguments: %*{"b": 2})
        ]),
        LlmMessage(role: lrTool, name: "t1", toolCallId: "c1", content: """{"ok":true}"""),
        LlmMessage(role: lrTool, name: "t2", toolCallId: "c2", content: "plain text")
      ],
      tools: @[LlmToolSpec(name: "dev_file_read", description: "Read file",
        parameters: %*{"type": "object"})]
    )

    let res = client.generate(req)
    check(res.ok)
    check(res.response.content == "Checking files.")
    check(res.response.toolCalls.len == 1)
    check(res.response.toolCalls[0].name == "dev_file_read")
    check(res.response.usage.inputTokens == 120)
    check(res.response.usage.outputTokens == 30)

    # Verify v1beta URL, x-goog-api-key header, NO key in URL, and consecutive lrTool grouping
    check(box.callCount == 1)
    let sent = box.requests[0]
    check(sent.url == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
    check(not sent.url.contains(fakeKey))
    check((key: "x-goog-api-key", value: fakeKey) in sent.headers)
    let sentBody = parseJson(sent.body)
    check(sentBody["systemInstruction"]["parts"][0]["text"].getStr() == "Be concise.")
    check(sentBody["contents"].len == 3) # user, model, grouped user tool responses
    check(sentBody["contents"][2]["role"].getStr() == "user")
    check(sentBody["contents"][2]["parts"].len == 2)
    check(sentBody["contents"][2]["parts"][0]["functionResponse"]["response"]["ok"].getBool() == true)
    check(sentBody["contents"][2]["parts"][1]["functionResponse"]["response"]["result"].getStr() == "plain text")
    check(sentBody["tools"][0]["functionDeclarations"][0]["name"].getStr() == "dev_file_read")

    # SSE streaming + cumulative usageMetadata
    box.nextResult = HttpTransportResult(
      ok: true,
      response: HttpResponse(
        statusCode: 200,
        body: "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hello \"}]}}],\"usageMetadata\":{\"promptTokenCount\":50,\"candidatesTokenCount\":5,\"totalTokenCount\":55}}\n\n" &
              "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Gemini\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":50,\"candidatesTokenCount\":12,\"totalTokenCount\":62}}\n\n"
      )
    )
    let col = ChunkCollector()
    let sRes = client.generateStream(
      LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Stream")]),
      makeChunkCollector(col)
    )
    check(sRes.ok)
    check(col.chunks == @["Hello ", "Gemini"])
    check(sRes.response.content == "Hello Gemini")
    check(sRes.response.usage.outputTokens == 12)
    check(box.requests[1].url.endsWith(":streamGenerateContent?alt=sse"))

    # HTTP error echoing secret must be redacted
    box.nextResult = HttpTransportResult(
      ok: true,
      response: HttpResponse(statusCode: 401, body: "Invalid API key: " & fakeKey)
    )
    let errRes = client.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Fail")]))
    check(not errRes.ok)
    check(errRes.error.get().kind == lekAuth)
    check(not errRes.error.get().message.contains(fakeKey))
    check(errRes.error.get().message.contains("[REDACTED]"))

    # Budget exhaustion must block pre-flight without calling transport
    let tinyBt = newBudgetTracker(0.000001)
    check(tinyBt.ok)
    let gatedBox = CapturedTransport()
    let gatedClient = newGeminiLlmClient(GeminiConfig(
      apiKey: initSecret(fakeKey),
      budget: tinyBt.tracker,
      transport: some(makeMockTransport(gatedBox))
    ))
    let gatedRes = gatedClient.generate(LlmRequest(
      messages: @[LlmMessage(role: lrUser, content: "Blocked")],
      maxTokens: some(4096)
    ))
    check(not gatedRes.ok)
    check(gatedRes.error.get().kind == lekBudget)
    check(gatedBox.callCount == 0)

    # Missing/empty candidates and promptFeedback.blockReason must fail closed
    let blockedResp = parseGeminiResponse("""{"promptFeedback":{"blockReason":"SAFETY"}}""", "gemini-2.5-flash")
    check(not blockedResp.ok)
    check(blockedResp.error.get().kind == lekProvider)
    check(blockedResp.error.get().code == "errGeminiBlocked")

    let emptyCandResp = parseGeminiResponse("""{"candidates":[]}""", "gemini-2.5-flash")
    check(not emptyCandResp.ok)
    check(emptyCandResp.error.get().kind == lekProvider)
    check(emptyCandResp.error.get().code == "errGeminiNoCandidates")

    let noCandResp = parseGeminiResponse("""{}""", "gemini-2.5-flash")
    check(not noCandResp.ok)
    check(noCandResp.error.get().kind == lekProvider)
    check(noCandResp.error.get().code == "errGeminiNoCandidates")

    let blockedSse = parseGeminiSseBody(
      "data: {\"promptFeedback\":{\"blockReason\":\"PROHIBITED_CONTENT\",\"secret\":\"" & fakeKey & "\"}}\n\n",
      "gemini-2.5-flash",
      nil,
      @[fakeKey]
    )
    check(not blockedSse.ok)
    check(blockedSse.error.get().kind == lekProvider)
    check(blockedSse.error.get().code == "errGeminiBlocked")
    check(not blockedSse.error.get().message.contains(fakeKey))

    let noCandSse = parseGeminiSseBody(
      "data: {\"candidates\":[]}\n\n",
      "gemini-2.5-flash",
      nil
    )
    check(not noCandSse.ok)
    check(noCandSse.error.get().kind == lekProvider)
    check(noCandSse.error.get().code == "errGeminiNoCandidates")

    # SSE stream with candidate followed by usageMetadata-only trailing event still succeeds
    let splitUsageCol = ChunkCollector()
    let splitUsageSse = parseGeminiSseBody(
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hi\"}]},\"finishReason\":\"STOP\"}]}\n\n" &
      "data: {\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":7,\"totalTokenCount\":17}}\n\n",
      "gemini-2.5-flash",
      makeChunkCollector(splitUsageCol)
    )
    check(splitUsageSse.ok)
    check(splitUsageSse.response.content == "hi")
    check(splitUsageSse.response.usage.outputTokens == 7)

  test "OpenAiCompatibleLlmClient request/response, SSE tool fragments, redaction, and budget gate":
    let fakeKey = "sk-test-openai-compat-secret-999"
    let box = CapturedTransport(
      nextResult: HttpTransportResult(
        ok: true,
        response: HttpResponse(
          statusCode: 200,
          body: $(%*{
            "model": "gpt-4o-mini",
            "choices": [{
              "message": {
                "role": "assistant",
                "content": "Running tool",
                "tool_calls": [{
                  "id": "call_1",
                  "type": "function",
                  "function": {
                    "name": "sql_check",
                    "arguments": "{\"db\":\"test.sqlite\"}"
                  }
                }]
              },
              "finish_reason": "tool_calls"
            }],
            "usage": {"prompt_tokens": 40, "completion_tokens": 15, "total_tokens": 55}
          })
        )
      )
    )
    let client = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
      apiKey: initSecret(fakeKey),
      model: "gpt-4o-mini",
      baseUrl: "https://api.openai.com/v1",
      transport: some(makeMockTransport(box))
    ))

    let res = client.generate(LlmRequest(
      systemPrompt: "Audit SQL",
      messages: @[LlmMessage(role: lrUser, content: "Check DB")],
      tools: @[LlmToolSpec(name: "sql_check", description: "SQL check", parameters: %*{"type": "object"})]
    ))
    check(res.ok)
    check(res.response.content == "Running tool")
    check(res.response.toolCalls.len == 1)
    check(res.response.toolCalls[0].arguments["db"].getStr() == "test.sqlite")
    check(box.requests[0].url == "https://api.openai.com/v1/chat/completions")
    check((key: "Authorization", value: "Bearer " & fakeKey) in box.requests[0].headers)

    # SSE streaming with fragmented tool_calls and [DONE]
    box.nextResult = HttpTransportResult(
      ok: true,
      response: HttpResponse(
        statusCode: 200,
        body: "data: {\"model\":\"gpt-4o-mini\",\"choices\":[{\"delta\":{\"content\":\"Hi \"}}]}\n\n" &
              "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"tc_0\",\"function\":{\"name\":\"dev_\",\"arguments\":\"{\\\"k\\\":\"}}]}}]}\n\n" &
              "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"read\",\"arguments\":\"1}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":8,\"total_tokens\":18}}\n\n" &
              "data: [DONE]\n\n"
      )
    )
    let col = ChunkCollector()
    let sRes = client.generateStream(
      LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Stream")]),
      makeChunkCollector(col)
    )
    check(sRes.ok)
    check(col.chunks == @["Hi "])
    check(sRes.response.toolCalls.len == 1)
    check(sRes.response.toolCalls[0].id == "tc_0")
    check(sRes.response.toolCalls[0].name == "dev_read")
    check(sRes.response.toolCalls[0].arguments["k"].getInt() == 1)
    check(sRes.response.usage.totalTokens == 18)

    # Error redaction + missing key fail-closed by default
    box.nextResult = HttpTransportResult(
      ok: true,
      response: HttpResponse(statusCode: 429, body: "Rate limit hit with token " & fakeKey)
    )
    let errRes = client.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Fail")]))
    check(not errRes.ok)
    check(errRes.error.get().kind == lekRateLimit)
    check(errRes.error.get().retryable)
    check(not errRes.error.get().message.contains(fakeKey))
    check(errRes.error.get().message.contains("[REDACTED]"))

    let noKeyClient = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
      model: "gpt-4o-mini",
      transport: some(makeMockTransport(box))
    ))
    let noKeyRes = noKeyClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "NoKey")]))
    check(not noKeyRes.ok)
    check(noKeyRes.error.get().kind == lekAuth)

    # allowUnauthenticated=true skips Authorization header and allows empty key
    let anonBox = CapturedTransport(
      nextResult: HttpTransportResult(
        ok: true,
        response: HttpResponse(
          statusCode: 200,
          body: $(%*{
            "choices": [{"message": {"role": "assistant", "content": "local ok"}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 5, "completion_tokens": 2, "total_tokens": 7}
          })
        )
      )
    )
    let anonClient = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
      model: "local-llm",
      baseUrl: "http://localhost:11434/v1",
      allowUnauthenticated: true,
      transport: some(makeMockTransport(anonBox))
    ))
    let anonRes = anonClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Local")]))
    check(anonRes.ok)
    check(anonRes.response.content == "local ok")
    for h in anonBox.requests[0].headers:
      check(h.key != "Authorization")

    # Budget exhaustion blocks OpenAiCompatibleLlmClient pre-flight without calling transport
    let tinyBt = newBudgetTracker(0.000001)
    check(tinyBt.ok)
    let gatedBox = CapturedTransport()
    let gatedClient = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
      apiKey: initSecret(fakeKey),
      budget: tinyBt.tracker,
      transport: some(makeMockTransport(gatedBox))
    ))
    let gatedRes = gatedClient.generate(LlmRequest(
      messages: @[LlmMessage(role: lrUser, content: "Blocked")],
      maxTokens: some(4096)
    ))
    check(not gatedRes.ok)
    check(gatedRes.error.get().kind == lekBudget)
    check(gatedBox.callCount == 0)

    # Multi-line SSE data: frames (both LF and CRLF) and EOF [DONE] without trailing newline
    let multiLineCol = ChunkCollector()
    let multiLineSse = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":\r\n" &
      "data: {\"content\":\"multi_oai\"}}]}\r\n" &
      "\r\n" &
      "data: [DONE]",
      "gpt-4o-mini",
      makeChunkCollector(multiLineCol)
    )
    check(multiLineSse.ok)
    check(multiLineSse.response.content == "multi_oai")
    check(multiLineCol.chunks == @["multi_oai"])

    # Multiple streamed delta.tool_calls omitting "index" must use array position (not merge into 0)
    let multiToolNoIdx = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"c1\",\"function\":{\"name\":\"tool_a\",\"arguments\":\"{\\\"a\\\":1}\"}}," &
      "{\"id\":\"c2\",\"function\":{\"name\":\"tool_b\",\"arguments\":\"{\\\"b\\\":2}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(multiToolNoIdx.ok)
    check(multiToolNoIdx.response.toolCalls.len == 2)
    check(multiToolNoIdx.response.toolCalls[0].id == "c1")
    check(multiToolNoIdx.response.toolCalls[0].name == "tool_a")
    check(multiToolNoIdx.response.toolCalls[0].arguments["a"].getInt() == 1)
    check(multiToolNoIdx.response.toolCalls[1].id == "c2")
    check(multiToolNoIdx.response.toolCalls[1].name == "tool_b")
    check(multiToolNoIdx.response.toolCalls[1].arguments["b"].getInt() == 2)

    # Trailing multi-line data: frame flushed cleanly at EOF without [DONE] or trailing blank line
    let eofFlushSse = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":\n" &
      "data: {\"content\":\"eof_ok\"}}]}",
      "gpt-4o-mini",
      nil
    )
    check(eofFlushSse.ok)
    check(eofFlushSse.response.content == "eof_ok")

  test "R3 regression: keys quotes/trailing text, int64 token overflow, mixed SSE tool_calls, and replay null response":
    # 1. keys.nim: fail-closed unclosed quotes and trailing non-comment text without leaking raw line
    let unclosedDouble = parseKeysContent("gemini_key: \"abc#123\n")
    check(not unclosedDouble.ok)
    check(unclosedDouble.error.isSome)
    check(unclosedDouble.error.get().kind == lekParse)
    check(unclosedDouble.error.get().code == "errMalformedKeysQuote")
    check(not unclosedDouble.error.get().message.contains("abc#123"))

    let unclosedSingle = parseKeysContent("gemini_key: 'abc#123\n")
    check(not unclosedSingle.ok)
    check(unclosedSingle.error.get().kind == lekParse)
    check(unclosedSingle.error.get().code == "errMalformedKeysQuote")
    check(not unclosedSingle.error.get().message.contains("abc#123"))

    let singleQuoteChar = parseKeysContent("gemini_key: \"\n")
    check(not singleQuoteChar.ok)
    check(singleQuoteChar.error.get().code == "errMalformedKeysQuote")

    let trailingGarbage = parseKeysContent("gemini_key: \"abc_secret\" garbage\n")
    check(not trailingGarbage.ok)
    check(trailingGarbage.error.get().kind == lekParse)
    check(trailingGarbage.error.get().code == "errMalformedKeysTrailingText")
    check(not trailingGarbage.error.get().message.contains("abc_secret"))
    check(not trailingGarbage.error.get().message.contains("garbage"))

    let validQuotedComment = parseKeysContent("gemini_key: \"abc#123\" # ok comment\n")
    check(validQuotedComment.ok)
    check(validQuotedComment.keys.geminiKey.unsafeReveal() == "abc#123")

    # 2. satAddInt64, budget.nim commitCall saturation, and fail-closed token sum/negative validation
    check(satAddInt64(high(int64), 1'i64) == high(int64))
    check(satAddInt64(high(int64), high(int64)) == high(int64))
    check(satAddInt64(low(int64), -1'i64) == low(int64))
    check(satAddInt64(10'i64, 20'i64) == 30'i64)

    let zeroPricing = ModelPricing(inputEurPerMillion: 0.0, outputEurPerMillion: 0.0)
    let btSat = newBudgetTracker(1.0).tracker
    for i in 0 .. 1:
      let resv = reserveCall(btSat, 0.0)
      check(resv.ok)
      let cErr = commitCall(btSat, resv.reservedEur, LlmUsage(
        inputTokens: high(int64),
        outputTokens: high(int64),
        totalTokens: high(int64),
        estimatedCostEur: 0.0
      ), zeroPricing)
      check(cErr.isNone)
    let satSnap = btSat.snapshot()
    check(satSnap.inputTokens == high(int64))
    check(satSnap.outputTokens == high(int64))
    check(satSnap.spentEur == 0.0)
    check(satSnap.requestCount == 2)

    let gemOverflowResp = parseGeminiResponse(
      """{"candidates":[{"content":{"parts":[{"text":"ok"}]}}],"usageMetadata":{"promptTokenCount":9223372036854775807,"candidatesTokenCount":1}}""",
      "gemini-2.5-flash"
    )
    check(not gemOverflowResp.ok)
    check(gemOverflowResp.error.get().kind == lekParse)
    check(gemOverflowResp.error.get().code == "errInvalidUsageTokens")

    let gemOverflowSse = parseGeminiSseBody(
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"ok\"}]}}],\"usageMetadata\":{\"promptTokenCount\":9223372036854775807,\"candidatesTokenCount\":1}}\n\n",
      "gemini-2.5-flash",
      nil
    )
    check(not gemOverflowSse.ok)
    check(gemOverflowSse.error.get().kind == lekParse)
    check(gemOverflowSse.error.get().code == "errInvalidUsageTokens")

    let gemNegResp = parseGeminiResponse(
      """{"candidates":[{"content":{"parts":[{"text":"ok"}]}}],"usageMetadata":{"promptTokenCount":-1,"candidatesTokenCount":5}}""",
      "gemini-2.5-flash"
    )
    check(not gemNegResp.ok)
    check(gemNegResp.error.get().code == "errInvalidUsageTokens")

    let oaiOverflowResp = parseOpenAiResponse(
      """{"choices":[{"message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":9223372036854775807,"completion_tokens":1}}""",
      "gpt-4o-mini"
    )
    check(not oaiOverflowResp.ok)
    check(oaiOverflowResp.error.get().kind == lekParse)
    check(oaiOverflowResp.error.get().code == "errInvalidUsageTokens")

    let oaiOverflowSse = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}],\"usage\":{\"prompt_tokens\":9223372036854775807,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not oaiOverflowSse.ok)
    check(oaiOverflowSse.error.get().kind == lekParse)
    check(oaiOverflowSse.error.get().code == "errInvalidUsageTokens")

    let oaiNegResp = parseOpenAiResponse(
      """{"choices":[{"message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":1,"completion_tokens":-5}}""",
      "gpt-4o-mini"
    )
    check(not oaiNegResp.ok)
    check(oaiNegResp.error.get().code == "errInvalidUsageTokens")

    # 3. openai_compat.nim: mixed omitted-index and explicit index: 0 do not collide
    let mixedAcrossChunks = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"a\\\":1}\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c2\",\"function\":{\"name\":\"f2\",\"arguments\":\"{\\\"b\\\":2}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(mixedAcrossChunks.ok)
    check(mixedAcrossChunks.response.toolCalls.len == 2)
    check(mixedAcrossChunks.response.toolCalls[0].id == "c2")
    check(mixedAcrossChunks.response.toolCalls[0].name == "f2")
    check(mixedAcrossChunks.response.toolCalls[0].arguments["b"].getInt() == 2)
    check(mixedAcrossChunks.response.toolCalls[1].id == "c1")
    check(mixedAcrossChunks.response.toolCalls[1].name == "f1")
    check(mixedAcrossChunks.response.toolCalls[1].arguments["a"].getInt() == 1)

    let mixedSameChunk = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"c1\",\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"a\\\":\"}}," &
      "{\"index\":0,\"id\":\"c2\",\"function\":{\"name\":\"f2\",\"arguments\":\"{\\\"b\\\":2}\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"arguments\":\"1}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(mixedSameChunk.ok)
    check(mixedSameChunk.response.toolCalls.len == 2)
    check(mixedSameChunk.response.toolCalls[0].id == "c2")
    check(mixedSameChunk.response.toolCalls[0].arguments["b"].getInt() == 2)
    check(mixedSameChunk.response.toolCalls[1].id == "c1")
    check(mixedSameChunk.response.toolCalls[1].name == "f1")
    check(mixedSameChunk.response.toolCalls[1].arguments["a"].getInt() == 1)

    # 4. replay.nim: error-only entry with explicit "response": null succeeds; both null/absent fail closed
    let errWithNullResp = replayTraceFromJson(%*{
      "schemaVersion": "1.0",
      "entries": [{
        "error": {"kind": "http", "code": "e500", "message": "boom"},
        "response": newJNull()
      }]
    })
    check(errWithNullResp.ok)
    check(errWithNullResp.trace.entries.len == 1)
    check(errWithNullResp.trace.entries[0].error.isSome)
    check(errWithNullResp.trace.entries[0].error.get().code == "e500")

    let bothNull = replayTraceFromJson(%*{
      "schemaVersion": "1.0",
      "entries": [{"error": newJNull(), "response": newJNull()}]
    })
    check(not bothNull.ok)
    check(bothNull.error.get().kind == lekParse)
    check(bothNull.error.get().code == "errMissingReplayOutcome")

    let bothAbsent = replayTraceFromJson(%*{
      "schemaVersion": "1.0",
      "entries": [{}]
    })
    check(not bothAbsent.ok)
    check(bothAbsent.error.get().kind == lekParse)
    check(bothAbsent.error.get().code == "errMissingReplayOutcome")

  test "R4 regression: mock satAddInt64, OpenAI mixed/invalid SSE tool_calls, and Gemini SSE/args parity":
    # 1. mock.nim: high(int64) token addition saturates without OverflowDefect
    let satMock = newScriptedMockClient(@[
      LlmResponse(
        content: "saturated",
        usage: LlmUsage(inputTokens: high(int64), outputTokens: 1'i64, totalTokens: 0'i64)
      )
    ])
    let satRes = satMock.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "hi")]))
    check(satRes.ok)
    check(satRes.response.usage.totalTokens == high(int64))

    # 2. openai_compat.nim: Probe 1, CaseA, CaseB, interleaved, swapped order, sequential implicit
    let probe1 = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"c0\",\"function\":{\"name\":\"f0\",\"arguments\":\"{\\\"x\\\":\"}}," &
      "{\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"y\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"function\":{\"arguments\":\"1}\"}}," &
      "{\"function\":{\"arguments\":\"2}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(probe1.ok)
    check(probe1.response.toolCalls.len == 2)
    check(probe1.response.toolCalls[0].name == "f0")
    check(probe1.response.toolCalls[0].arguments["x"].getInt() == 1)
    check(probe1.response.toolCalls[1].name == "f1")
    check(probe1.response.toolCalls[1].arguments["y"].getInt() == 2)

    let caseA = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"exp0\",\"function\":{\"name\":\"fe\",\"arguments\":\"{\\\"b\\\":\"}}," &
      "{\"id\":\"imp0\",\"function\":{\"name\":\"fi\",\"arguments\":\"{\\\"a\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"function\":{\"arguments\":\"2}\"}}," &
      "{\"function\":{\"arguments\":\"1}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(caseA.ok)
    check(caseA.response.toolCalls.len == 2)
    check(caseA.response.toolCalls[0].id == "exp0")
    check(caseA.response.toolCalls[0].arguments["b"].getInt() == 2)
    check(caseA.response.toolCalls[1].id == "imp0")
    check(caseA.response.toolCalls[1].arguments["a"].getInt() == 1)

    let caseB = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"imp0\",\"function\":{\"name\":\"fi\",\"arguments\":\"{\\\"a\\\":\"}}," &
      "{\"index\":0,\"id\":\"exp0\",\"function\":{\"name\":\"fe\",\"arguments\":\"{\\\"b\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"function\":{\"arguments\":\"2}\"}}," &
      "{\"function\":{\"arguments\":\"1}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(caseB.ok)
    check(caseB.response.toolCalls.len == 2)
    check(caseB.response.toolCalls[0].id == "exp0")
    check(caseB.response.toolCalls[0].arguments["b"].getInt() == 2)
    check(caseB.response.toolCalls[1].id == "imp0")
    check(caseB.response.toolCalls[1].arguments["a"].getInt() == 1)

    let interleaved = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":1,\"id\":\"e1\",\"function\":{\"name\":\"fe1\",\"arguments\":\"{\\\"e1\\\":\"}}," &
      "{\"id\":\"i0\",\"function\":{\"name\":\"fi0\",\"arguments\":\"{\\\"i0\\\":\"}}," &
      "{\"index\":0,\"id\":\"e0\",\"function\":{\"name\":\"fe0\",\"arguments\":\"{\\\"e0\\\":\"}}," &
      "{\"id\":\"i1\",\"function\":{\"name\":\"fi1\",\"arguments\":\"{\\\"i1\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"function\":{\"arguments\":\"10}\"}}," &
      "{\"function\":{\"arguments\":\"20}\"}}," &
      "{\"index\":1,\"function\":{\"arguments\":\"11}\"}}," &
      "{\"function\":{\"arguments\":\"21}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(interleaved.ok)
    check(interleaved.response.toolCalls.len == 4)
    check(interleaved.response.toolCalls[0].id == "e0")
    check(interleaved.response.toolCalls[0].arguments["e0"].getInt() == 10)
    check(interleaved.response.toolCalls[1].id == "e1")
    check(interleaved.response.toolCalls[1].arguments["e1"].getInt() == 11)
    check(interleaved.response.toolCalls[2].id == "i0")
    check(interleaved.response.toolCalls[2].arguments["i0"].getInt() == 20)
    check(interleaved.response.toolCalls[3].id == "i1")
    check(interleaved.response.toolCalls[3].arguments["i1"].getInt() == 21)

    let swappedImplicit = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"i0\",\"function\":{\"name\":\"f0\",\"arguments\":\"{\\\"k\\\":\"}}," &
      "{\"id\":\"i1\",\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"k\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"i1\",\"function\":{\"arguments\":\"2\"}}," &
      "{\"id\":\"i0\",\"function\":{\"arguments\":\"1\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"function\":{\"arguments\":\"0}\"}}," &
      "{\"function\":{\"arguments\":\"5}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(swappedImplicit.ok)
    check(swappedImplicit.response.toolCalls.len == 2)
    check(swappedImplicit.response.toolCalls[0].id == "i0")
    check(swappedImplicit.response.toolCalls[0].arguments["k"].getInt() == 15)
    check(swappedImplicit.response.toolCalls[1].id == "i1")
    check(swappedImplicit.response.toolCalls[1].arguments["k"].getInt() == 20)

    let seqImplicit = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"i0\",\"function\":{\"name\":\"f0\",\"arguments\":\"{\\\"a\\\":1\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"}\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"i1\",\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"b\\\":2\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(seqImplicit.ok)
    check(seqImplicit.response.toolCalls.len == 2)
    check(seqImplicit.response.toolCalls[0].arguments["a"].getInt() == 1)
    check(seqImplicit.response.toolCalls[1].arguments["b"].getInt() == 2)

    # 3. openai_compat.nim: repeated id/name deduplication vs split name preservation
    let repMeta = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"call_abc\",\"function\":{\"name\":\"fn\",\"arguments\":\"{\\\"a\\\":\"}}," &
      "{\"id\":\"imp_xyz\",\"function\":{\"name\":\"imp_fn\",\"arguments\":\"{\\\"b\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"call_abc\",\"function\":{\"name\":\"fn\",\"arguments\":\"1}\"}}," &
      "{\"id\":\"imp_xyz\",\"function\":{\"name\":\"imp_fn\",\"arguments\":\"2}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(repMeta.ok)
    check(repMeta.response.toolCalls.len == 2)
    check(repMeta.response.toolCalls[0].id == "call_abc")
    check(repMeta.response.toolCalls[0].name == "fn")
    check(repMeta.response.toolCalls[1].id == "imp_xyz")
    check(repMeta.response.toolCalls[1].name == "imp_fn")

    # 4. openai_compat.nim: index validation (neg, non-int fail; null falls back)
    let negIdx = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":-1,\"id\":\"c1\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not negIdx.ok)
    check(negIdx.error.get().kind == lekParse)
    check(negIdx.error.get().code == "errOpenAiInvalidToolCallIndex")

    for badIdxJson in ["\"0\"", "1.5", "true", "[]", "{}"]:
      let nonIntIdx = parseOpenAiSseBody(
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":" & badIdxJson & ",\"id\":\"c1\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}]}}]}\n\ndata: [DONE]\n\n",
        "gpt-4o-mini",
        nil
      )
      check(not nonIntIdx.ok)
      check(nonIntIdx.error.get().kind == lekParse)
      check(nonIntIdx.error.get().code == "errOpenAiInvalidToolCallIndex")

    let nullIdx = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":null,\"id\":\"c_null\",\"function\":{\"name\":\"fn\",\"arguments\":\"{\\\"k\\\":9}\"}}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(nullIdx.ok)
    check(nullIdx.response.toolCalls.len == 1)
    check(nullIdx.response.toolCalls[0].id == "c_null")
    check(nullIdx.response.toolCalls[0].arguments["k"].getInt() == 9)

    # 5. openai_compat.nim: malformed tool_calls, missing/malformed function, arguments variants
    let badRespTcArr = parseOpenAiResponse(
      """{"choices":[{"message":{"role":"assistant","tool_calls":"bad"}}]}""",
      "gpt-4o-mini"
    )
    check(not badRespTcArr.ok)
    check(badRespTcArr.error.get().code == "errOpenAiInvalidToolCall")

    let badSseTcArr = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":123}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not badSseTcArr.ok)
    check(badSseTcArr.error.get().code == "errOpenAiInvalidToolCall")

    let nonObjFrag = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[\"bad\"]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not nonObjFrag.ok)
    check(nonObjFrag.error.get().code == "errOpenAiInvalidToolCall")

    let badFnSse = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":\"bad\"}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not badFnSse.ok)
    check(badFnSse.error.get().code == "errOpenAiInvalidToolCall")

    let missingFnExp = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\"}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not missingFnExp.ok)
    check(missingFnExp.error.get().code == "errOpenAiInvalidToolCall")

    let missingFnImp = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c2\"}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not missingFnImp.ok)
    check(missingFnImp.error.get().code == "errOpenAiInvalidToolCall")

    let splitHeaderThenFn = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\"}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"fn\",\"arguments\":\"{\\\"a\\\":1}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(splitHeaderThenFn.ok)
    check(splitHeaderThenFn.response.toolCalls.len == 1)
    check(splitHeaderThenFn.response.toolCalls[0].arguments["a"].getInt() == 1)

    # Arguments normalization & non-object rejection across Response and SSE
    let respNullArgs = parseOpenAiResponse(
      """{"choices":[{"message":{"role":"assistant","tool_calls":[{"id":"c1","function":{"name":"fn","arguments":null}},{"id":"c2","function":{"name":"fn2","arguments":""}},{"id":"c3","function":{"name":"fn3"}}]}}]}""",
      "gpt-4o-mini"
    )
    check(respNullArgs.ok)
    check(respNullArgs.response.toolCalls.len == 3)
    for tc in respNullArgs.response.toolCalls:
      check(tc.arguments.kind == JObject)
      check(tc.arguments.len == 0)

    let sseArgsObjAndNull = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"fn1\",\"arguments\":null}}," &
      "{\"index\":1,\"id\":\"c2\",\"function\":{\"name\":\"fn2\",\"arguments\":{\"a\":1}}}" &
      "]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(sseArgsObjAndNull.ok)
    check(sseArgsObjAndNull.response.toolCalls[0].arguments.kind == JObject)
    check(sseArgsObjAndNull.response.toolCalls[1].arguments["a"].getInt() == 1)

    let sseObjAfterStr = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"fn\",\"arguments\":\"{\\\"a\\\":\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":{\"b\":2}}}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not sseObjAfterStr.ok)
    check(sseObjAfterStr.error.get().code == "errOpenAiInvalidToolArgs")

    for badArgLiteral in ["\"123\"", "\"[1,2]\"", "\"\\\"x\\\"\"", "\"null\"", "123"]:
      let badRespArg = parseOpenAiResponse(
        "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"name\":\"fn\",\"arguments\":" & badArgLiteral & "}}]}}]}",
        "gpt-4o-mini"
      )
      check(not badRespArg.ok)
      check(badRespArg.error.get().code == "errOpenAiInvalidToolArgs")

      let badSseArg = parseOpenAiSseBody(
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"fn\",\"arguments\":" & badArgLiteral & "}}]}}]}\n\ndata: [DONE]\n\n",
        "gpt-4o-mini",
        nil
      )
      check(not badSseArg.ok)
      check(badSseArg.error.get().code == "errOpenAiInvalidToolArgs")

    # 6. gemini.nim: partial SSE usageMetadata merge, cross-event overflow, functionCall/args validation
    let gemPartialSse = parseGeminiSseBody(
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hi \"}]}}],\"usageMetadata\":{\"promptTokenCount\":50}}\n\n" &
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"there\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"candidatesTokenCount\":12}}\n\n",
      "gemini-2.5-flash",
      nil
    )
    check(gemPartialSse.ok)
    check(gemPartialSse.response.usage.inputTokens == 50)
    check(gemPartialSse.response.usage.outputTokens == 12)
    check(gemPartialSse.response.usage.totalTokens == 62)

    let gemPartialOverflowSse = parseGeminiSseBody(
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hi\"}]}}],\"usageMetadata\":{\"promptTokenCount\":9223372036854775807}}\n\n" &
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"!\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"candidatesTokenCount\":1}}\n\n",
      "gemini-2.5-flash",
      nil
    )
    check(not gemPartialOverflowSse.ok)
    check(gemPartialOverflowSse.error.get().kind == lekParse)
    check(gemPartialOverflowSse.error.get().code == "errInvalidUsageTokens")

    let gemBadUsageMeta = parseGeminiResponse(
      """{"candidates":[{"content":{"parts":[{"text":"ok"}]}}],"usageMetadata":123}""",
      "gemini-2.5-flash"
    )
    check(not gemBadUsageMeta.ok)
    check(gemBadUsageMeta.error.get().code == "errInvalidUsageTokens")

    let gemNormArgs = parseGeminiResponse(
      """{"candidates":[{"content":{"parts":[{"functionCall":{"name":"t1","args":null}},{"functionCall":{"name":"t2"}}]}}]}""",
      "gemini-2.5-flash"
    )
    check(gemNormArgs.ok)
    check(gemNormArgs.response.toolCalls.len == 2)
    check(gemNormArgs.response.toolCalls[0].arguments.kind == JObject)
    check(gemNormArgs.response.toolCalls[1].arguments.kind == JObject)

    for badFcArgs in ["[1,2]", "\"str\"", "42"]:
      let badGemArgs = parseGeminiResponse(
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"t1\",\"args\":" & badFcArgs & "}}]}}]}",
        "gemini-2.5-flash"
      )
      check(not badGemArgs.ok)
      check(badGemArgs.error.get().kind == lekParse)
      check(badGemArgs.error.get().code == "errGeminiInvalidToolArgs")

    for badFc in ["\"bad\"", "{\"args\":{}}", "{\"name\":\"\",\"args\":{}}"]:
      let badGemFc = parseGeminiResponse(
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":" & badFc & "}]}}]}",
        "gemini-2.5-flash"
      )
      check(not badGemFc.ok)
      check(badGemFc.error.get().kind == lekParse)
      check(badGemFc.error.get().code == "errGeminiInvalidToolCall")

    let gemReqNullArgs = buildGeminiRequestBody(LlmRequest(
      messages: @[LlmMessage(
        role: lrAssistant,
        toolCalls: @[LlmToolCall(id: "c1", name: "t1", arguments: newJNull())]
      )]
    ))
    check(gemReqNullArgs["contents"][0]["parts"][0]["functionCall"]["args"].kind == JObject)

    # Normalisation des types union JSON Schema et tableaux sans items (ex. sql_tools) pour Gemini v1beta
    let gemReqUnionSchema = buildGeminiRequestBody(LlmRequest(
      messages: @[LlmMessage(role: lrUser, content: "check sql")],
      tools: @[LlmToolSpec(
        name: "sql_check",
        description: "SQL check",
        parameters: %*{
          "type": "object",
          "properties": {
            "assertions": {"type": "array"},
            "setupSql": {"type": ["string", "array"]},
            "optNote": {"type": ["null", "string"]}
          }
        }
      )]
    ))
    let props = gemReqUnionSchema["tools"][0]["functionDeclarations"][0]["parameters"]["properties"]
    check(props["assertions"]["type"].getStr() == "array")
    check(props["assertions"].hasKey("items"))
    check(props["assertions"]["items"]["type"].getStr() == "string")
    check(props["setupSql"]["type"].kind == JString)
    check(props["setupSql"]["type"].getStr() == "string")
    check(props["optNote"]["type"].kind == JString)
    check(props["optNote"]["type"].getStr() == "string")
    check(props["optNote"]["nullable"].getBool() == true)

    # Parité OpenAI-compatible : même normalisation portable des schémas d'outils et responseSchema
    let oaiReqUnionSchema = buildOpenAiRequestBody(LlmRequest(
      messages: @[LlmMessage(role: lrUser, content: "check sql")],
      tools: @[LlmToolSpec(
        name: "sql_check",
        description: "SQL check",
        parameters: %*{
          "type": "object",
          "properties": {
            "assertions": {"type": "array"},
            "setupSql": {"type": ["string", "array"]},
            "optNote": {"type": ["null", "string"]},
            "nestedObj": {"type": "object"}
          }
        }
      )],
      responseSchema: %*{
        "type": "object",
        "properties": {
          "tags": {"type": "array"}
        }
      }
    ), "gpt-4o-mini", streaming = false)
    let oaiProps = oaiReqUnionSchema["tools"][0]["function"]["parameters"]["properties"]
    check(oaiProps["assertions"]["type"].getStr() == "array")
    check(oaiProps["assertions"]["items"]["type"].getStr() == "string")
    check(oaiProps["setupSql"]["type"].kind == JString)
    check(oaiProps["setupSql"]["type"].getStr() == "string")
    check(oaiProps["optNote"]["type"].getStr() == "string")
    check(oaiProps["optNote"]["nullable"].getBool() == true)
    check(oaiProps["nestedObj"]["properties"].kind == JObject)
    let oaiRespProps = oaiReqUnionSchema["response_format"]["json_schema"]["schema"]["properties"]
    check(oaiRespProps["tags"]["items"]["type"].getStr() == "string")

    # Réponse OpenAI-compatible avec content en tableau de fragments texte (passerelles OpenRouter/Anthropic/Azure)
    let oaiPartsResp = parseOpenAiResponse(
      """{"model":"gpt-4o-mini","choices":[{"message":{"role":"assistant","content":[{"type":"text","text":"Hello "},{"type":"text","text":"world"}]},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}""",
      "gpt-4o-mini"
    )
    check(oaiPartsResp.ok)
    check(oaiPartsResp.response.content == "Hello world")
