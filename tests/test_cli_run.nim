## Suite hors-ligne de l'exécution CLI : run, replay, démos, déterminisme et rédaction des secrets (R28, R35-R37, SPEC 10, C11.4).
import std/[unittest, json, options, os, strutils]
import core/types
import llm/[types as llmTypes, replay]
import cli/[runner, cli]
import cli_test_support

suite "CLI Run & Replay (R28, R35-R37, C11.4)":
  test "R28/R35/R36/R37: CLI run, replay parity, replay-mode LLM, zero budget, gemini fail-closed, secret redaction":
    let ws = makeTempWs("exec")
    defer: removeDir(ws)

    let dummySentinel = "DUMMY_TEST_CLI_SECRET_424242"
    writeFile(ws / ".keys", "geminiKey: " & dummySentinel & "\n")

    let gPath = ws / "g_sec.json"
    writeFile(gPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "sec_test",
      "maxSteps": 16,
      "slots": {},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "rd", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": ".keys"}, "outputSlot": "k_out"},
        {"id": "llm", "category": "ncLlm", "roleId": "architect", "interlocutorId": "architect", "promptTemplate": "Check {{prompt}}", "outputSlot": "ans"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "rd", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "rd", "to": "llm", "kind": "mkData", "semantics": "csDirect"},
        {"id": "e3", "from": "llm", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))

    let tPath = ws / "trace.json"
    let cPath = ws / "ckpt.json"
    let runRes = cliExecute(@[
      "run", gPath, "--workspace", ws, "--mode", "mock",
      "--prompt", "Audit " & dummySentinel, "--no-color",
      "--trace", tPath, "--checkpoint", cPath
    ])
    check(runRes.exitCode == 0)
    check(dummySentinel notin runRes.stdoutText)
    check(dummySentinel notin runRes.stderrText)
    check(dummySentinel notin readFile(tPath))
    check(dummySentinel notin readFile(cPath))

    # Replay parity
    let repRes = cliExecute(@["replay", tPath, "--no-color"])
    check(repRes.exitCode == 0)
    check(repRes.stdoutText == runRes.stdoutText)

    # Inspect TraceFile and Checkpoint
    check("TraceFile" in cliExecute(@["inspect", tPath]).stdoutText)
    check("Checkpoint" in cliExecute(@["inspect", cPath]).stdoutText)

    # Zero budget fails closed with "budget"
    let budRes = cliExecute(@["run", gPath, "--workspace", ws, "--mode", "mock", "--max-budget-eur", "0.0"])
    check(budRes.exitCode == 1)
    check("budget" in budRes.stderrText.toLowerAscii())

    # --mode replay using ReplayTrace
    let rtPath = ws / "llm_replay.json"
    let rt = ReplayTrace(
      schemaVersion: CurrentLlmSchemaVersion,
      entries: @[
        ReplayEntry(
          model: "replay-1.0",
          response: LlmResponse(model: "replay-1.0", content: "replayed offline answer", finishReason: "stop")
        )
      ]
    )
    check(saveReplayTrace(rtPath, rt).isNone)
    let rModeRes = cliExecute(@[
      "run", gPath, "--workspace", ws, "--mode", "replay", "--replay-file", rtPath, "--no-color"
    ])
    check(rModeRes.exitCode == 0)
    check("replayed offline answer" in rModeRes.stdoutText)

    # Missing keys in gemini mode fails closed even inside empty temp workspace
    let emptyWs = makeTempWs("nokeys")
    defer: removeDir(emptyWs)
    let gemRes = cliExecute(@["run", gPath, "--workspace", emptyWs, "--mode", "gemini"])
    check(gemRes.exitCode == 1)
    check(gemRes.stderrText.len > 0)

  test "SPEC 10 & examples/*.json: validate and run demo motifs and all 3 repository examples":
    for motifName in ["panel", "debate", "devteam"]:
      let dRes = cliExecute(@["demo", "--motif", motifName, "--mode", "mock", "--layout", "juxtaposed", "--width", "100"])
      check(dRes.exitCode == 0)
      check("\e[" in dRes.stdoutText)
      check("|" in stripAnsiStr(dRes.stdoutText))

    for exPath in [
      "examples/dev_team_panel.json",
      "examples/doc_sql_audit.json",
      "examples/debate_demo.json"
    ]:
      let vRes = cliExecute(@["validate", exPath, "--roles", "roles"])
      check(vRes.exitCode == 0)
      check("VALID schemaVersion=1.0" in vRes.stdoutText)

      let r1 = cliExecute(@["run", exPath, "--roles", "roles", "--mode", "mock", "--concurrency", "1", "--no-color"])
      let r4 = cliExecute(@["run", exPath, "--roles", "roles", "--mode", "mock", "--concurrency", "4", "--no-color"])
      check(r1.exitCode == 0)
      check(r4.exitCode == 0)
      check(r1.stdoutText == r4.stdoutText)

  test "M5-R2 #1: deterministic TraceFile.usage.spentEur across concurrency 1 vs 4 (20x debate demo)":
    let baseSeq = cliExecute(@["demo", "--motif", "debate", "--mode", "mock", "--json", "--concurrency", "1"])
    check(baseSeq.exitCode == 0)
    check(baseSeq.traceJson["usage"]["requestCount"].getInt() > 0)
    for iter in 0 ..< 20:
      let concRun = cliExecute(@["demo", "--motif", "debate", "--mode", "mock", "--json", "--concurrency", "4"])
      check(concRun.exitCode == 0)
      check(concRun.stdoutText == baseSeq.stdoutText)
      check(concRun.traceJson["usage"]["spentEur"].getFloat() == baseSeq.traceJson["usage"]["spentEur"].getFloat())

  test "M5-R2 #3: early CLI parse and validation stderr redaction with --workspace and --keys":
    let origCwd = getCurrentDir()
    let cleanCwd = makeTempWs("clean_cwd")
    let secWs = makeTempWs("sec_ws")
    defer:
      setCurrentDir(origCwd)
      removeDir(cleanCwd)
      removeDir(secWs)

    let secGem = "AIzaSyntheticTestSecret_12345"
    let secGit = "ghp_SyntheticGitSecret#Hash_99"
    let keysPath = secWs / ".keys"
    writeFile(keysPath, "geminiKey: " & secGem & "\ngithubKey: " & secGit & "\n")

    let badGraph = secWs / "bad_node_sec.json"
    writeFile(badGraph, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "bad_sec_graph",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "node_" & secGem, "category": "ncAlien"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": []
    }, prettyMode = true))

    setCurrentDir(cleanCwd)
    let badFlagRes = cliExecute(@[
      "run", badGraph, "--workspace", secWs, "--keys", keysPath,
      "--prompt", secGem, "--unknown-flag-" & secGit
    ])
    check(badFlagRes.exitCode == 2)
    check(secGem notin badFlagRes.stderrText)
    check(secGit notin badFlagRes.stderrText)
    check("[REDACTED]" in badFlagRes.stderrText)

    let badFlagEqRes = cliExecute(@[
      "run", badGraph, "--workspace=" & secWs, "--keys=" & keysPath,
      "--unknown-flag-" & secGit
    ])
    check(badFlagEqRes.exitCode == 2)
    check(secGit notin badFlagEqRes.stderrText)

    let badNodeRes = cliExecute(@[
      "run", badGraph, "--workspace", secWs, "--keys", keysPath
    ])
    check(badNodeRes.exitCode == 1)
    check(secGem notin badNodeRes.stderrText)
    check("[REDACTED]" in badNodeRes.stderrText)
