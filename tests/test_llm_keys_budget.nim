## Suite de tests hors-ligne des audits statiques, secrets .keys et garde budgétaire LLM (T1, R2, R36, R37).
import std/[unittest, options, strutils, os, math]
import llm/llm
import llm_test_support

suite "LLM Static Audit, Keys & Budget (T1, R2, R36, R37)":
  test "T1: static audit of forbidden imports and zero inheritance in src/llm":
    const llmFiles = [
      staticRead("../src/llm/types.nim"),
      staticRead("../src/llm/keys.nim"),
      staticRead("../src/llm/budget.nim"),
      staticRead("../src/llm/mock.nim"),
      staticRead("../src/llm/replay.nim"),
      staticRead("../src/llm/replay_codec.nim"),
      staticRead("../src/llm/gemini.nim"),
      staticRead("../src/llm/gemini_codec.nim"),
      staticRead("../src/llm/openai_compat.nim"),
      staticRead("../src/llm/openai_codec.nim"),
      staticRead("../src/llm/openai_sse.nim"),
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

  test "R3 regression (keys & budget): quotes/trailing text and satAddInt64 saturation":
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

    # 2. satAddInt64 and budget.nim commitCall saturation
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
