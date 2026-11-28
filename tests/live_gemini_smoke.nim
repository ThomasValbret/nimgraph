## Bounded live Gemini smoke test (R4, R36, R37) — excluded from offline nimble test.
import std/[json, options, os, osproc, streams, strtabs, strutils]
import llm/llm

proc failSmoke(msg: string, secrets: openArray[string]) =
  let safeMsg = redactSecrets(msg, secrets)
  stderr.writeLine("[FAIL] " & safeMsg)
  quit(1)

proc assertSmoke(cond: bool, msg: string, secrets: openArray[string]) =
  if not cond:
    failSmoke(msg, secrets)

proc assertNoSecrets(label: string, text: string, secrets: openArray[string]) =
  for s in secrets:
    if s.len > 0 and text.contains(s):
      failSmoke("Secret leakage detected in " & label, secrets)
  if redactSecrets(text, secrets) != text:
    failSmoke("Secret redaction mismatch in " & label, secrets)

proc resolveKeysFilePath(): string =
  if fileExists(".keys"):
    result = ".keys"
  elif fileExists("docs" / ".keys"):
    result = "docs" / ".keys"
  else:
    result = ""

proc buildChildEnvWithoutNoColor(): StringTableRef =
  if not existsEnv("NO_COLOR"):
    result = nil
    return
  var envTab = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if k != "NO_COLOR":
      envTab[k] = v
  result = envTab

proc runOrchChild(orchBin: string, args: seq[string]): tuple[exitCode: int, stdoutText: string, stderrText: string] =
  let childEnv = buildChildEnvWithoutNoColor()
  let p = startProcess(
    orchBin,
    workingDir = getCurrentDir(),
    args = args,
    env = childEnv,
    options = {poUsePath}
  )
  let outStr = p.outputStream().readAll()
  let errStr = p.errorStream().readAll()
  let code = p.waitForExit()
  p.close()
  result = (exitCode: code, stdoutText: outStr, stderrText: errStr)

proc writeTest2Fixtures(tmpDir: string) =
  let rolesDir = tmpDir / "roles"
  createDir(rolesDir)

  let archRole = %*{
    "schemaVersion": "1.0",
    "id": "architect",
    "name": "System Architect",
    "interlocutorId": "architect",
    "color": "cyan",
    "systemPrompt": "You are a concise Nim systems architect. Reply in at most 20 words.",
    "model": "gemini-3.8-flash",
    "allowedTools": [],
    "temperature": 0.2,
    "maxTokens": 256,
    "meta": {}
  }
  let revRole = %*{
    "schemaVersion": "1.0",
    "id": "reviewer",
    "name": "Quality Reviewer",
    "interlocutorId": "reviewer",
    "color": "yellow",
    "systemPrompt": "You are a concise Nim quality reviewer. Reply in at most 20 words.",
    "model": "gemini-3.8-flash",
    "allowedTools": [],
    "temperature": 0.2,
    "maxTokens": 256,
    "meta": {}
  }
  writeFile(rolesDir / "architect.json", archRole.pretty() & "\n")
  writeFile(rolesDir / "reviewer.json", revRole.pretty() & "\n")

  let panelGraph = %*{
    "schemaVersion": "1.0",
    "id": "live_gemini_panel_2",
    "name": "Live Gemini 2-Interlocutor Concurrent Panel",
    "motif": "concurrentPanel",
    "maxSteps": 16,
    "slots": {},
    "nodes": [
      {"id": "start", "category": "ncStart", "meta": {}},
      {
        "id": "arch_panel",
        "category": "ncLlm",
        "roleId": "architect",
        "interlocutorId": "architect",
        "promptTemplate": "Architecture tip for: {{prompt}}",
        "outputSlot": "arch_out",
        "meta": {}
      },
      {
        "id": "rev_panel",
        "category": "ncLlm",
        "roleId": "reviewer",
        "interlocutorId": "reviewer",
        "promptTemplate": "Review tip for: {{prompt}}",
        "outputSlot": "rev_out",
        "meta": {}
      },
      {
        "id": "panel_merge",
        "category": "ncMerge",
        "outputSlot": "panel_bundle",
        "meta": {}
      },
      {"id": "end", "category": "ncEnd", "meta": {}}
    ],
    "edges": [
      {"id": "e1", "from": "start", "to": "arch_panel", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
      {"id": "e2", "from": "start", "to": "rev_panel", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
      {"id": "e3", "from": "arch_panel", "to": "panel_merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
      {"id": "e4", "from": "rev_panel", "to": "panel_merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
      {"id": "e5", "from": "panel_merge", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}}
    ],
    "meta": {}
  }
  writeFile(tmpDir / "panel_2.json", panelGraph.pretty() & "\n")

proc main() =
  let keysPath = resolveKeysFilePath()
  assertSmoke(keysPath.len > 0, "Missing .keys (or docs/.keys) for live Gemini smoke test", @[])

  let kRes = loadKeysFile(keysPath)
  assertSmoke(kRes.ok, "Failed to load keys file (" & keysPath & ")", @[])
  let secrets = collectSecretValues(kRes.keys)
  assertSmoke(not kRes.keys.geminiKey.isEmpty, "Missing geminikey in " & keysPath, secrets)

  const targetModel = "gemini-3.8-flash"
  const budgetCapEur = 0.20

  # Test 1: Direct GeminiLlmClient.generate
  let btRes = newBudgetTracker(budgetCapEur)
  assertSmoke(btRes.ok, "BudgetTracker initialization failed", secrets)

  let client = newGeminiLlmClient(GeminiConfig(
    apiKey: kRes.keys.geminiKey,
    model: targetModel,
    timeoutMs: 30000,
    budget: btRes.tracker,
    extraSecrets: secrets
  ))

  let req = LlmRequest(
    model: targetModel,
    systemPrompt: "Reply concisely in plain text.",
    messages: @[LlmMessage(role: lrUser, content: "Reply with exactly: NIMGRAPH_LIVE_OK")],
    temperature: some(0.0),
    maxTokens: some(256),
    timeoutMs: 30000
  )

  let res = client.generate(req)
  let errDetail = if res.error.isSome: res.error.get().code & ": " & res.error.get().message else: "unknown error"
  assertSmoke(res.ok, "Test 1 GeminiLlmClient.generate failed: " & errDetail, secrets)

  let contentClean = res.response.content.strip()
  assertSmoke(contentClean.len > 0, "Test 1 returned empty content", secrets)
  assertSmoke(res.response.usage.inputTokens > 0, "Test 1 expected inputTokens > 0", secrets)
  assertSmoke(res.response.usage.outputTokens > 0, "Test 1 expected outputTokens > 0", secrets)
  assertSmoke(res.response.usage.estimatedCostEur > 0.0, "Test 1 expected estimatedCostEur > 0.0", secrets)
  assertNoSecrets("Test 1 response.content", res.response.content, secrets)
  assertNoSecrets("Test 1 response.model", res.response.model, secrets)

  let snap1 = btRes.tracker.snapshot()
  assertSmoke(snap1.requestCount == 1, "Test 1 expected requestCount == 1", secrets)
  assertSmoke(snap1.spentEur > 0.0 and snap1.spentEur <= budgetCapEur,
    "Test 1 spentEur out of bounds: " & $snap1.spentEur, secrets)
  assertSmoke(snap1.spentEur < HardCeilingEur, "Test 1 exceeded HardCeilingEur", secrets)

  echo "[Test 1 PASS] Direct GeminiLlmClient.generate"
  echo "  model=" & res.response.model &
       " requestCount=" & $snap1.requestCount &
       " inputTokens=" & $snap1.inputTokens &
       " outputTokens=" & $snap1.outputTokens &
       " spentEur=" & formatFloat(snap1.spentEur, ffDecimal, 6) &
       " content=" & redactSecrets(contentClean, secrets)

  # Test 2: Multi-interlocutor CLI --mode gemini --layout juxtaposed --max-budget-eur 0.20
  let orchBin = getCurrentDir() / "bin" / "orch"
  assertSmoke(fileExists(orchBin), "Missing built CLI binary at " & orchBin & " (run nimble build first)", secrets)

  let tmpDir = getTempDir() / ("nimgraph_live_gemini_smoke_" & $getCurrentProcessId())
  if dirExists(tmpDir):
    removeDir(tmpDir)
  createDir(tmpDir)
  defer:
    if dirExists(tmpDir):
      removeDir(tmpDir)

  writeTest2Fixtures(tmpDir)
  let tracePath = tmpDir / "gemini_trace.json"
  let cliArgs = @[
    "run", tmpDir / "panel_2.json",
    "--roles", tmpDir / "roles",
    "--mode", "gemini",
    "--layout", "juxtaposed",
    "--width", "100",
    "--max-budget-eur", "0.20",
    "--keys", keysPath,
    "--trace", tracePath,
    "--prompt", "Give a concise architectural review tip for Nim."
  ]

  let cliRes = runOrchChild(orchBin, cliArgs)
  assertNoSecrets("Test 2 stdout", cliRes.stdoutText, secrets)
  assertNoSecrets("Test 2 stderr", cliRes.stderrText, secrets)
  assertSmoke(cliRes.exitCode == 0,
    "Test 2 CLI exited with code " & $cliRes.exitCode & "; stderr=" & cliRes.stderrText, secrets)
  assertSmoke(cliRes.stdoutText.contains("\e["),
    "Test 2 expected ANSI color escapes in juxtaposed stdout", secrets)
  assertSmoke(cliRes.stdoutText.contains(" | ") and cliRes.stdoutText.contains("-+-"),
    "Test 2 expected side-by-side juxtaposed columns (' | ' and '-+-')", secrets)
  assertSmoke(cliRes.stdoutText.contains("architect") and cliRes.stdoutText.contains("reviewer"),
    "Test 2 expected both interlocutors ('architect' and 'reviewer') in stdout", secrets)

  assertSmoke(fileExists(tracePath), "Test 2 missing trace file: " & tracePath, secrets)
  let traceRaw = readFile(tracePath)
  assertNoSecrets("Test 2 trace JSON", traceRaw, secrets)

  let traceDoc = parseJson(traceRaw)
  assertSmoke(traceDoc.kind == JObject, "Test 2 trace JSON root must be an object", secrets)
  assertSmoke(traceDoc.hasKey("schemaVersion") and traceDoc["schemaVersion"].getStr() == "1.0",
    "Test 2 trace schemaVersion must be '1.0'", secrets)
  assertSmoke(traceDoc.hasKey("status") and traceDoc["status"].getStr() == "ok",
    "Test 2 trace status must be 'ok'", secrets)
  assertSmoke(traceDoc.hasKey("mode") and traceDoc["mode"].getStr() == "gemini",
    "Test 2 trace mode must be 'gemini'", secrets)
  assertSmoke(traceDoc.hasKey("usage") and traceDoc["usage"].kind == JObject,
    "Test 2 trace missing usage object", secrets)

  let usageObj = traceDoc["usage"]
  let t2ReqCount = usageObj["requestCount"].getInt()
  let t2InTok = usageObj["inputTokens"].getBiggestInt()
  let t2OutTok = usageObj["outputTokens"].getBiggestInt()
  let t2SpentEur = usageObj["spentEur"].getFloat()

  assertSmoke(t2ReqCount == 2, "Test 2 expected usage.requestCount == 2, got " & $t2ReqCount, secrets)
  assertSmoke(t2InTok > 0, "Test 2 expected usage.inputTokens > 0", secrets)
  assertSmoke(t2OutTok > 0, "Test 2 expected usage.outputTokens > 0", secrets)
  assertSmoke(t2SpentEur > 0.0 and t2SpentEur <= budgetCapEur,
    "Test 2 spentEur out of bounds: " & $t2SpentEur, secrets)

  let totalReq = snap1.requestCount + t2ReqCount
  let totalIn = snap1.inputTokens + t2InTok
  let totalOut = snap1.outputTokens + t2OutTok
  let totalEur = snap1.spentEur + t2SpentEur
  assertSmoke(totalEur < HardCeilingEur, "Combined spend exceeded HardCeilingEur", secrets)

  echo "[Test 2 PASS] Multi-interlocutor CLI (--mode gemini --layout juxtaposed)"
  echo "  model=" & targetModel &
       " requestCount=" & $t2ReqCount &
       " inputTokens=" & $t2InTok &
       " outputTokens=" & $t2OutTok &
       " spentEur=" & formatFloat(t2SpentEur, ffDecimal, 6)
  echo "[CLI Juxtaposed Output Sample (redacted)]"
  echo redactSecrets(cliRes.stdoutText.strip(leading = false, trailing = true), secrets)
  echo "[Combined Gemini Smoke Summary]"
  echo "  model=" & targetModel &
       " totalRequests=" & $totalReq &
       " totalInputTokens=" & $totalIn &
       " totalOutputTokens=" & $totalOut &
       " totalSpentEur=" & formatFloat(totalEur, ffDecimal, 6) &
       " capEur=10.000000"

when isMainModule:
  main()
