## Suite de tests hors-ligne de la CLI déclarative et du rendu coloré juxtaposé (T1, T2, T4, T5, T8, T12, P1-P6, R3, R28, R37, R38).
import std/[unittest, json, options, os, strutils, tables, unicode]
import core/[ids, types]
import llm/[types as llmTypes, replay]
import tools/provider
import cli/[control, renderer, runner, cli]

proc makeTempWs(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_cli_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

proc stripAnsiStr(s: string): string =
  result = stripAnsi(s)

suite "CLI ControlSpec, Renderer & Runner (M5, T12, P1-P6, R3, R37, R38)":
  test "T1/D7/I1: static audit of src/cli/*.nim for zero inheritance, zero std/threadpool, and valid doc-comments":
    const files = [
      ("src/cli/control.nim", staticRead("../src/cli/control.nim")),
      ("src/cli/renderer.nim", staticRead("../src/cli/renderer.nim")),
      ("src/cli/runner.nim", staticRead("../src/cli/runner.nim")),
      ("src/cli/cli.nim", staticRead("../src/cli/cli.nim")),
      ("src/cli/orch.nim", staticRead("../src/cli/orch.nim")),
      ("src/cli/nimgraph.nim", staticRead("../src/cli/nimgraph.nim"))
    ]
    for item in files:
      let src = item[1]
      for pat in ["of RootObj", "of CatchableError", "of Exception", "threadpool"]:
        check(not src.contains(pat))

    let tp = defaultToolProvider(getCurrentDir())
    let chkCli = tp.run("doc_check", %*{"path": "src/cli"})
    check(chkCli.ok)
    check(chkCli.output["passed"].getBool())
    let chkReadme = tp.run("doc_check", %*{"path": "README.md"})
    check(chkReadme.ok)
    check(chkReadme.output["passed"].getBool())

  test "P1-P5: ControlSpec declarative help, --flag=val, bounds, and policy exit 2":
    let spec = buildControlSpec()
    let helpGlobal = renderHelp(spec)
    check("Usage:" in helpGlobal)
    for cmd in ["run", "replay", "validate", "inspect", "nodes", "motifs", "demo", "help"]:
      check(cmd in helpGlobal)
    let helpRun = renderHelp(spec, "run")
    check("Usage: orch run" in helpRun)
    check("--max-budget-eur" in helpRun)

    # Valid --flag=val and --flag val forms
    let p1 = parseCliArgs(spec, @[
      "run", "g.json", "--mode=mock", "--layout=stream",
      "--width=80", "--no-color=false", "--max-budget-eur=0.25",
      "--concurrency=3", "--prompt=hello"
    ])
    check(p1.ok)
    check(getFlagStr(p1, "--mode") == "mock")
    check(getFlagStr(p1, "--layout") == "stream")
    check(getFlagInt(p1, "--width") == 80)
    check(not getFlagBool(p1, "--no-color"))
    check(getFlagFloat(p1, "--max-budget-eur") == 0.25)
    check(getFlagInt(p1, "--concurrency") == 3)
    check(getFlagStr(p1, "--prompt") == "hello")

    # --max-budget-eur 0.0 allowed at parse time (blocked at runtime with exit 1)
    let pZero = parseCliArgs(spec, @["run", "g.json", "--max-budget-eur", "0.0"])
    check(pZero.ok)

    # Exit 2 usage errors
    let badCases = @[
      @["unknowncmd"],
      @["run", "g.json", "--unknown-flag"],
      @["run"],
      @["nodes", "extra"],
      @["help", "nonexistent"],
      @["help", "a", "b"],
      @["run", "g.json", "--mode", "bogus"],
      @["demo", "--layout", "grid"],
      @["demo", "--motif", "unknown"],
      @["demo", "--width", "0"],
      @["demo", "--width", "-5"],
      @["demo", "--width", "abc"],
      @["demo", "--width="],
      @["demo", "--concurrency", "0"],
      @["run", "g.json", "--no-color=maybe"],
      @["run", "g.json", "--max-budget-eur", "-0.1"],
      @["run", "g.json", "--max-budget-eur", "10.0"],
      @["run", "g.json", "--max-budget-eur", "nan"]
    ]
    for argv in badCases:
      let res = parseCliArgs(spec, argv)
      check(not res.ok)
      check(res.exitCode == 2)
      check(res.error.len > 0)

    # Least-privilege ControlPolicy rejection (P3)
    var restricted = defaultControlPolicy()
    restricted.allowedCommands = @["nodes", "motifs", "help"]
    restricted.allowWrite = false
    restricted.allowShell = false
    restricted.allowLiveLlm = false
    let rSpec = buildControlSpec(restricted)
    check(parseCliArgs(rSpec, @["demo"]).exitCode == 2)

    var noLivePolicy = defaultControlPolicy()
    noLivePolicy.allowWrite = false
    noLivePolicy.allowShell = false
    noLivePolicy.allowLiveLlm = false
    let nlSpec = buildControlSpec(noLivePolicy)
    check(parseCliArgs(nlSpec, @["run", "g.json", "--mode", "gemini"]).exitCode == 2)
    check(parseCliArgs(nlSpec, @["run", "g.json", "--allow-write"]).exitCode == 2)
    check(parseCliArgs(nlSpec, @["run", "g.json", "--allow-shell"]).exitCode == 2)

  test "P6/R3/R38: renderer UTF-8 display width, juxtaposed columns, fallback, and --no-color":
    check(runeDisplayWidth(Rune('A')) == 1)
    check(runeDisplayWidth(Rune(0x0301)) == 0) # combining acute
    check(runeDisplayWidth(Rune(0x65E5)) == 2) # 日
    check(runeDisplayWidth(Rune(0x1F680)) == 2) # 🚀
    check(runeDisplayWidth(Rune(0x2705)) == 2) # ✅
    check(visibleWidth("\e[36marchitect\e[0m") == 9)

    let events = @[
      InfoEvent(seq: 1, timestampMs: 1, nodeId: NodeId("n1"), interlocutorId: InterlocutorId("architect"),
        kind: "utterance", text: "éàü日本語テスト — 🚀✨ verification " & repeat("x", 80)),
      InfoEvent(seq: 2, timestampMs: 2, nodeId: NodeId("n2"), interlocutorId: InterlocutorId("reviewer"),
        kind: "utterance", text: "line1\n\nline3 ✅"),
      InfoEvent(seq: 3, timestampMs: 3, nodeId: NodeId("n3"), interlocutorId: InterlocutorId("sql_auditor"),
        kind: "tool", text: "sql_check: ok")
    ]

    # Juxtaposed at width 60 and boundary width 40
    for w in [60, 40]:
      let rendered = renderEvents(events, layout = "juxtaposed", width = w, noColor = false)
      check("\e[36m" in rendered)
      check("\e[33m" in rendered or "\e[32m" in rendered)
      check("\e[0m" in rendered)
      check("-+-" in rendered)
      for ln in rendered.splitLines():
        check(visibleWidth(ln) <= w)

    # Narrow width 39 falls back to stream
    let narrow = renderEvents(events, layout = "juxtaposed", width = 39, noColor = false)
    check("-+-" notin narrow)
    check("[architect]" in stripAnsiStr(narrow))
    for ln in narrow.splitLines():
      check(visibleWidth(ln) <= 39)

    # Single interlocutor falls back to stream
    let single = renderEvents(@[events[0]], layout = "juxtaposed", width = 80, noColor = false)
    check("-+-" notin single)
    check("[architect]" in stripAnsiStr(single))

    # --no-color and NO_COLOR strip all ANSI escapes
    let noCol1 = renderEvents(events, layout = "juxtaposed", width = 80, noColor = true)
    let noCol2 = renderEvents(events, layout = "juxtaposed", width = 80, noColor = false, noColorEnv = "1")
    check("\e[" notin noCol1)
    check("\e[" notin noCol2)

    # Duplicate RoleSpec colors are deduplicated cleanly
    let dupRoles = @[
      RoleSpec(schemaVersion: "1.0", id: "architect", interlocutorId: InterlocutorId("architect"), color: "cyan"),
      RoleSpec(schemaVersion: "1.0", id: "reviewer", interlocutorId: InterlocutorId("reviewer"), color: "cyan")
    ]
    let cmap = assignInterlocutorColors(@[events[0], events[1]], dupRoles)
    check(cmap["architect"] != cmap["reviewer"])

  test "I2/V1-V8/SPEC 5.4: normalizeGraphJson handles dual dialects and rejects invalid graphs":
    let badVer = normalizeGraphJson(%*{"schemaVersion": "2.0", "id": "g", "nodes": [], "edges": []})
    check(not badVer.ok)
    check("schemaVersion" in badVer.error)

    let badInfo = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "bad_info",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "r", "category": "ncRouter", "routes": [{"whenSlot": "x", "equals": 1, "target": "end"}]},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "r", "kind": "mkInfo", "semantics": "csDirect"},
        {"id": "e2", "from": "r", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    })
    check(not badInfo.ok)
    check("mkInfo" in badInfo.error)

    let badCycle = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "cyc",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "a", "category": "ncLlm", "promptTemplate": "A"},
        {"id": "b", "category": "ncLlm", "promptTemplate": "B"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "a", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "a", "to": "b", "kind": "mkData", "semantics": "csDirect"},
        {"id": "e3", "from": "b", "to": "a", "kind": "mkControl", "semantics": "csDirect"}
      ]
    })
    check(not badCycle.ok)
    check("cycle" in badCycle.error.toLowerAscii())

    # Multi-barrier synthesis creates distinct ch_barrier_<toNode> channels
    let multiBarrier = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "mb",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "a", "category": "ncLlm", "promptTemplate": "A", "outputSlot": "sa"},
        {"id": "b", "category": "ncLlm", "promptTemplate": "B", "outputSlot": "sb"},
        {"id": "m1", "category": "ncMerge", "outputSlot": "s_m1"},
        {"id": "m2", "category": "ncMerge", "outputSlot": "s_m2"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "a", "kind": "mkControl", "semantics": "csBroadcast"},
        {"id": "e2", "from": "start", "to": "b", "kind": "mkControl", "semantics": "csBroadcast"},
        {"id": "e3", "from": "a", "to": "m1", "kind": "mkData", "semantics": "csBarrier"},
        {"id": "e4", "from": "b", "to": "m2", "kind": "mkData", "semantics": "csBarrier"},
        {"id": "e5", "from": "m1", "to": "end", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e6", "from": "m2", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    })
    check(multiBarrier.ok)
    var chNames: seq[string] = @[]
    for ch in multiBarrier.graph.channels:
      chNames.add($ch.id)
    check("ch_barrier_m1" in chNames)
    check("ch_barrier_m2" in chNames)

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

  test "M5-R2 #2 & #6: stream --no-color, unclosed ANSI stripping, CJK width fallback, and C0/DEL/C1 control stripping":
    let unclosedEvents = @[
      InfoEvent(seq: 1, timestampMs: 1, nodeId: NodeId("n1"), interlocutorId: InterlocutorId("alice"),
        kind: "utterance", text: "\e[31mUNCLOSED_RED", meta: newJObject()),
      InfoEvent(seq: 2, timestampMs: 2, nodeId: NodeId("n2"), interlocutorId: InterlocutorId("bob"),
        kind: "utterance", text: "ok\x07\x08\x7f\u0085\tline1\nline2", meta: newJObject())
    ]

    for layoutMode in ["stream", "juxtaposed"]:
      for w in [39, 40, 60]:
        let outNoCol = renderEvents(unclosedEvents, layout = layoutMode, width = w, noColor = true)
        check("\e" notin outNoCol)
        check("UNCLOSED_RED" in outNoCol)
        check("\x07" notin outNoCol)
        check("\x08" notin outNoCol)
        check("\x7f" notin outNoCol)
        check("\u0085" notin outNoCol)
        check("\t" notin outNoCol)

        let outEnvNoCol = renderEvents(unclosedEvents, layout = layoutMode, width = w, noColor = false, noColorEnv = "1")
        check("\e" notin outEnvNoCol)

    let outStreamCol = renderEvents(@[unclosedEvents[0]], layout = "stream", width = 80, noColor = false)
    check("\e[31m" notin outStreamCol)
    check(outStreamCol == "\e[36m[alice]\e[0m UNCLOSED_RED")

    let outJuxCol = renderEvents(unclosedEvents, layout = "juxtaposed", width = 50, noColor = false)
    check("\e[31m" notin outJuxCol)
    check("ok line1" in stripAnsiStr(outJuxCol))

    # 11 interlocutors at width=41 requires >= 52 for 2-cell columns, so falls back to stream preserving CJK '日'
    var elevenEvents: seq[InfoEvent] = @[]
    for i in 0 ..< 11:
      let txt = if i == 0: "日" else: "A"
      elevenEvents.add(InfoEvent(
        seq: int64(i + 1),
        timestampMs: int64(i + 1),
        nodeId: NodeId("n" & $i),
        interlocutorId: InterlocutorId("u" & $i),
        kind: "utterance",
        text: txt,
        meta: newJObject()
      ))
    let cjkFallback = renderEvents(elevenEvents, layout = "juxtaposed", width = 41, noColor = true)
    check("-+-" notin cjkFallback)
    check("日" in cjkFallback)
    for ln in cjkFallback.splitLines():
      check(visibleWidth(ln) <= 41)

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

  test "M5-R2 #4: SCC-level hasLoopGuard rejects unrelated maxIterations, bare loopBack, self-loops, and mixed cycles":
    let sneakyUnrelated = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "sneaky1",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "unrelated", "category": "ncLlm", "promptTemplate": "U", "maxIterations": 1},
        {"id": "a", "category": "ncLlm", "promptTemplate": "A"},
        {"id": "b", "category": "ncLlm", "promptTemplate": "B"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "a", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "a", "to": "b", "kind": "mkData", "semantics": "csDirect"},
        {"id": "e3", "from": "b", "to": "a", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e4", "from": "unrelated", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    })
    check(not sneakyUnrelated.ok)

    let sneakyLoopBack = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "sneaky2",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "a", "category": "ncLlm", "promptTemplate": "A"},
        {"id": "b", "category": "ncLlm", "promptTemplate": "B"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "a", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "a", "to": "b", "kind": "mkData", "semantics": "csDirect"},
        {"id": "e3", "from": "b", "to": "a", "kind": "mkControl", "semantics": "csDirect", "meta": {"loopBack": true}},
        {"id": "e4", "from": "b", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    })
    check(not sneakyLoopBack.ok)

    let selfLoopUnguarded = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "self_loop",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "a", "category": "ncLlm", "promptTemplate": "A"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "a", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "a", "to": "a", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e3", "from": "a", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    })
    check(not selfLoopUnguarded.ok)

    let validGuarded = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "valid_scc",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "a", "category": "ncLlm", "promptTemplate": "A"},
        {"id": "b", "category": "ncLlm", "promptTemplate": "B", "maxIterations": 2},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "a", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "a", "to": "b", "kind": "mkData", "semantics": "csDirect"},
        {"id": "e3", "from": "b", "to": "a", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e4", "from": "b", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    })
    check(validGuarded.ok)

  test "M5-R2 #5: ncTool failure payload captured even when outputSlot has non-null default":
    let ws = makeTempWs("tool_fail_default")
    defer: removeDir(ws)
    let gPath = ws / "par_fail_b.json"
    let tPath = ws / "trace.json"
    let cPath = ws / "ckpt.json"
    writeFile(gPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "par_fail_b",
      "maxSteps": 8,
      "slots": {"f1": ""},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "bad_read", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing_nonexistent.txt"}, "outputSlot": "f1"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "bad_read", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "bad_read", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))

    let res = cliExecute(@["run", gPath, "--workspace", ws, "--trace", tPath, "--checkpoint", cPath])
    check(res.exitCode == 1)
    let tDoc = parseJson(readFile(tPath))
    let cDoc = parseJson(readFile(cPath))
    check(tDoc["finalState"]["slots"]["f1"].kind == JObject)
    check(not tDoc["finalState"]["slots"]["f1"]["ok"].getBool())
    check(cDoc["state"]["slots"]["f1"].kind == JObject)
    check(not cDoc["state"]["slots"]["f1"]["ok"].getBool())

  test "M5-R2 #7: control.nim --help=true, --help=false, --help=bogus, --help <subcommand>, and --prompt=":
    let spec = buildControlSpec()
    let hRunEq = cliExecute(@["run", "--help=true"])
    check(hRunEq.exitCode == 0)
    check("Usage: orch run" in hRunEq.stdoutText)

    let hRunMissingFile = cliExecute(@["run", "nonexistent_graph_never_opened.json", "--help=true"])
    check(hRunMissingFile.exitCode == 0)
    check("Usage: orch run" in hRunMissingFile.stdoutText)

    let hRunShortEq = cliExecute(@["run", "-h=true"])
    check(hRunShortEq.exitCode == 0)
    check("Usage: orch run" in hRunShortEq.stdoutText)

    let hTopSub = parseCliArgs(spec, @["--help", "run"])
    check(hTopSub.ok)
    check(hTopSub.showHelp)
    check(hTopSub.helpTarget == "run")

    let hTopSubEq = parseCliArgs(spec, @["--help=true", "demo"])
    check(hTopSubEq.ok)
    check(hTopSubEq.showHelp)
    check(hTopSubEq.helpTarget == "demo")

    let hRunFalse = parseCliArgs(spec, @["run", "--help=false"])
    check(not hRunFalse.ok)
    check(hRunFalse.exitCode == 2)

    let hRunBogus = parseCliArgs(spec, @["run", "--help=bogus"])
    check(not hRunBogus.ok)
    check(hRunBogus.exitCode == 2)

    let hTopBogus = parseCliArgs(spec, @["--help", "bogus"])
    check(not hTopBogus.ok)
    check(hTopBogus.exitCode == 2)

    let pEmptyPrompt = parseCliArgs(spec, @["run", "g.json", "--prompt="])
    check(not pEmptyPrompt.ok)
    check(pEmptyPrompt.exitCode == 2)

  test "M5-R3 #1: all 5 tool failure & same-slot mkError recovery scenarios with chronological deltas and Checkpoint parity":
    # Case 1: Single failing ncTool (both undeclared {} and pre-initialized {"f1": ""})
    for item in [("empty", %*{}), ("preinit", %*{"f1": ""})]:
      let tag = item[0]
      let initSlots = item[1]
      let ws1 = makeTempWs("case1_" & tag)
      defer: removeDir(ws1)
      let g1 = ws1 / "g.json"
      let t1 = ws1 / "trace.json"
      let c1 = ws1 / "ckpt.json"
      writeFile(g1, toCanonicalJsonString(%*{
        "schemaVersion": "1.0",
        "id": "case1_" & tag,
        "maxSteps": 8,
        "slots": initSlots,
        "nodes": [
          {"id": "start", "category": "ncStart"},
          {"id": "bad_read", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing.txt"}, "outputSlot": "f1"},
          {"id": "end", "category": "ncEnd"}
        ],
        "edges": [
          {"id": "e1", "from": "start", "to": "bad_read", "kind": "mkControl", "semantics": "csDirect"},
          {"id": "e2", "from": "bad_read", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
        ]
      }, prettyMode = true))
      let res1 = cliExecute(@["run", g1, "--workspace", ws1, "--trace", t1, "--checkpoint", c1, "--json"])
      check(res1.exitCode == 1)
      let tDoc1 = parseJson(readFile(t1))
      let cDoc1 = parseJson(readFile(c1))
      check(tDoc1["status"].getStr() == "error")
      check(not tDoc1["finalState"]["slots"]["f1"]["ok"].getBool())
      check(cDoc1["state"] == tDoc1["finalState"])
      check(tDoc1["deltas"].len == 1)
      check(tDoc1["deltas"][0]["slot"].getStr() == "f1")

    # Case 2: 3 parallel failing ncTools (--concurrency 4, pre-initialized non-null defaults)
    let ws2 = makeTempWs("case2_par")
    defer: removeDir(ws2)
    let g2 = ws2 / "g.json"
    let t2 = ws2 / "trace.json"
    let c2 = ws2 / "ckpt.json"
    writeFile(g2, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "case2_par",
      "maxSteps": 8,
      "slots": {"f1": "", "f2": 0, "f3": {}},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "z_read", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing_z.txt"}, "outputSlot": "f3"},
        {"id": "a_read", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing_a.txt"}, "outputSlot": "f1"},
        {"id": "m_sql", "category": "ncTool", "toolName": "sql_check", "toolArgs": {"db": "missing.db"}, "outputSlot": "f2"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "z_read", "kind": "mkControl", "semantics": "csBroadcast"},
        {"id": "e2", "from": "start", "to": "a_read", "kind": "mkControl", "semantics": "csBroadcast"},
        {"id": "e3", "from": "start", "to": "m_sql", "kind": "mkControl", "semantics": "csBroadcast"},
        {"id": "e4", "from": "a_read", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let res2 = cliExecute(@["run", g2, "--workspace", ws2, "--concurrency", "4", "--trace", t2, "--checkpoint", c2, "--json"])
    check(res2.exitCode == 1)
    let tDoc2 = parseJson(readFile(t2))
    let cDoc2 = parseJson(readFile(c2))
    check(not tDoc2["finalState"]["slots"]["f1"]["ok"].getBool())
    check(not tDoc2["finalState"]["slots"]["f2"]["ok"].getBool())
    check(not tDoc2["finalState"]["slots"]["f3"]["ok"].getBool())
    check(cDoc2["state"] == tDoc2["finalState"])
    check(tDoc2["deltas"].len == 3)
    check(tDoc2["deltas"][0]["nodeId"].getStr() == "a_read")
    check(tDoc2["deltas"][1]["nodeId"].getStr() == "m_sql")
    check(tDoc2["deltas"][2]["nodeId"].getStr() == "z_read")

    # Case 3: mkError recovery to a different outputSlot (t1 -> f1 fails at step 1, t2 -> f2 recovers at step 2)
    let ws3 = makeTempWs("case3_diff_slot")
    defer: removeDir(ws3)
    writeFile(ws3 / "ok.txt", "recovered-different-slot")
    let g3 = ws3 / "g.json"
    let t3 = ws3 / "trace.json"
    let c3 = ws3 / "ckpt.json"
    writeFile(g3, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "case3_diff_slot",
      "maxSteps": 8,
      "slots": {"f1": "", "f2": ""},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "t1", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing.txt"}, "outputSlot": "f1"},
        {"id": "t2", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "ok.txt"}, "outputSlot": "f2"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "t1", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "t1", "to": "t2", "kind": "mkError", "semantics": "csDirect"},
        {"id": "e3", "from": "t1", "to": "end", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e4", "from": "t2", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let res3 = cliExecute(@["run", g3, "--workspace", ws3, "--trace", t3, "--checkpoint", c3, "--json"])
    check(res3.exitCode == 0)
    let tDoc3 = parseJson(readFile(t3))
    let cDoc3 = parseJson(readFile(c3))
    check(not tDoc3["finalState"]["slots"]["f1"]["ok"].getBool())
    check(tDoc3["finalState"]["slots"]["f2"]["ok"].getBool())
    check(cDoc3["state"] == tDoc3["finalState"])
    check(tDoc3["deltas"].len == 2)
    check(tDoc3["deltas"][0]["step"].getInt() < tDoc3["deltas"][1]["step"].getInt())
    check(tDoc3["deltas"][0]["nodeId"].getStr() == "t1")
    check(tDoc3["deltas"][1]["nodeId"].getStr() == "t2")

    # Case 4a: Same-slot mkError recovery where t2 is ncTool writing same slot f1 at step 2
    let ws4a = makeTempWs("case4_same_slot_tool")
    defer: removeDir(ws4a)
    writeFile(ws4a / "ok.txt", "recovered-same-slot")
    let g4a = ws4a / "g.json"
    let t4a = ws4a / "trace.json"
    let c4a = ws4a / "ckpt.json"
    writeFile(g4a, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "case4_same_slot_tool",
      "maxSteps": 8,
      "slots": {"f1": ""},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "t1", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing.txt"}, "outputSlot": "f1"},
        {"id": "t2", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "ok.txt"}, "outputSlot": "f1"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "t1", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "t1", "to": "t2", "kind": "mkError", "semantics": "csDirect"},
        {"id": "e3", "from": "t1", "to": "end", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e4", "from": "t2", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let res4a = cliExecute(@["run", g4a, "--workspace", ws4a, "--trace", t4a, "--checkpoint", c4a, "--json"])
    check(res4a.exitCode == 0)
    let tDoc4a = parseJson(readFile(t4a))
    let cDoc4a = parseJson(readFile(c4a))
    check(tDoc4a["finalState"]["slots"]["f1"]["ok"].getBool())
    check("recovered-same-slot" in tDoc4a["finalState"]["slots"]["f1"]["data"]["content"].getStr())
    check(cDoc4a["state"]["slots"]["f1"] == tDoc4a["finalState"]["slots"]["f1"])
    check(cDoc4a["state"] == tDoc4a["finalState"])
    check(tDoc4a["deltas"].len == 2)
    check(tDoc4a["deltas"][0]["nodeId"].getStr() == "t1")
    check(tDoc4a["deltas"][1]["nodeId"].getStr() == "t2")
    check(tDoc4a["deltas"][0]["step"].getInt() < tDoc4a["deltas"][1]["step"].getInt())

    # Case 4b: Same-slot mkError recovery where t2 is ncLlm writing same slot f1 at step 2
    let ws4b = makeTempWs("case4_same_slot_llm")
    defer: removeDir(ws4b)
    let g4b = ws4b / "g.json"
    let t4b = ws4b / "trace.json"
    let c4b = ws4b / "ckpt.json"
    writeFile(g4b, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "case4_same_slot_llm",
      "maxSteps": 8,
      "slots": {"f1": ""},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "t1", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing.txt"}, "outputSlot": "f1"},
        {"id": "t2", "category": "ncLlm", "roleId": "architect", "interlocutorId": "architect", "promptTemplate": "Fallback reply {{prompt}}", "outputSlot": "f1"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "t1", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "t1", "to": "t2", "kind": "mkError", "semantics": "csDirect"},
        {"id": "e3", "from": "t1", "to": "end", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e4", "from": "t2", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let res4b = cliExecute(@["run", g4b, "--workspace", ws4b, "--mode", "mock", "--trace", t4b, "--checkpoint", c4b, "--json"])
    check(res4b.exitCode == 0)
    let tDoc4b = parseJson(readFile(t4b))
    let cDoc4b = parseJson(readFile(c4b))
    check(tDoc4b["finalState"]["slots"]["f1"].kind == JString)
    check(tDoc4b["finalState"]["slots"]["f1"].getStr().len > 0)
    check(cDoc4b["state"] == tDoc4b["finalState"])
    check(tDoc4b["deltas"].len == 2)
    check(tDoc4b["deltas"][0]["nodeId"].getStr() == "t1")
    check(tDoc4b["deltas"][1]["nodeId"].getStr() == "t2")
    check(tDoc4b["deltas"][0]["step"].getInt() < tDoc4b["deltas"][1]["step"].getInt())

    # Case 5: captureToolError: true on t1 -> ncRouter -> t2 recovers same slot f1
    let ws5 = makeTempWs("case5_capture_err")
    defer: removeDir(ws5)
    writeFile(ws5 / "ok.txt", "router-recovered")
    let g5 = ws5 / "g.json"
    let t5 = ws5 / "trace.json"
    let c5 = ws5 / "ckpt.json"
    writeFile(g5, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "case5_capture_err",
      "maxSteps": 8,
      "slots": {"f1": ""},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "t1", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing.txt"}, "outputSlot": "f1", "captureToolError": true},
        {"id": "r1", "category": "ncRouter", "routes": [{"whenSlot": "f1", "path": "ok", "equals": false, "target": "t2"}], "defaultTarget": "end"},
        {"id": "t2", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "ok.txt"}, "outputSlot": "f1"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "t1", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "t1", "to": "r1", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e3", "from": "r1", "to": "t2", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e4", "from": "r1", "to": "end", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e5", "from": "t2", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let res5 = cliExecute(@["run", g5, "--workspace", ws5, "--trace", t5, "--checkpoint", c5, "--json"])
    check(res5.exitCode == 0)
    let tDoc5 = parseJson(readFile(t5))
    let cDoc5 = parseJson(readFile(c5))
    check(tDoc5["finalState"]["slots"]["f1"]["ok"].getBool())
    check("router-recovered" in tDoc5["finalState"]["slots"]["f1"]["data"]["content"].getStr())
    check(cDoc5["state"] == tDoc5["finalState"])
    check(tDoc5["deltas"].len == 2)
    check(tDoc5["deltas"][0]["nodeId"].getStr() == "t1")
    check(tDoc5["deltas"][1]["nodeId"].getStr() == "t2")
    check(tDoc5["deltas"][0]["step"].getInt() < tDoc5["deltas"][1]["step"].getInt())

  test "M5-R3 #2: inline/nested ncSubgraph with channels validation, duplicate ChannelId rejection, and NIMGRAPH_KEYS redaction":
    # 1. Inline ncSubgraph with "channels" + unguarded cycle fails normalizeGraphJson and validate
    let wsSub = makeTempWs("subgraph_norm")
    defer: removeDir(wsSub)

    let badSubPath = wsSub / "bad_inline_sub.json"
    writeFile(badSubPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "outer_bad_sub",
      "maxSteps": 16,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub",
          "category": "ncSubgraph",
          "subgraph": {
            "schemaVersion": "1.0",
            "id": "inner_unguarded",
            "maxSteps": 16,
            "slots": [{"id": "prompt", "slotType": "string", "defaultValue": ""}],
            "channels": [{"id": "ch_d", "semantics": "direct"}],
            "nodes": [
              {"id": "s_start", "category": "start"},
              {"id": "s_a", "category": "llm", "roleId": "architect", "config": {"promptTemplate": "A"}},
              {"id": "s_b", "category": "llm", "roleId": "reviewer", "config": {"promptTemplate": "B"}},
              {"id": "s_end", "category": "end"}
            ],
            "edges": [
              {"id": "se1", "fromNode": "s_start", "toNode": "s_a", "kind": "control", "channelId": "ch_d"},
              {"id": "se2", "fromNode": "s_a", "toNode": "s_b", "kind": "control", "channelId": "ch_d"},
              {"id": "se3", "fromNode": "s_b", "toNode": "s_a", "kind": "control", "channelId": "ch_d"},
              {"id": "se4", "fromNode": "s_b", "toNode": "s_end", "kind": "control", "channelId": "ch_d"}
            ]
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let badValRes = cliExecute(@["validate", badSubPath])
    check(badValRes.exitCode == 1)
    check("cycle" in badValRes.stderrText.toLowerAscii())

    # 2. Non-object inline subgraph fails closed
    let nonObjSub = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "non_obj_sub",
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "sub", "category": "ncSubgraph", "subgraph": "not_an_object"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    })
    check(not nonObjSub.ok)
    check("object" in nonObjSub.error.toLowerAscii())

    # 3. Duplicate ChannelId and malformed channel capacity/allowedKinds fail closed
    let dupChan = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "dup_chan",
      "channels": [
        {"id": "ch1", "semantics": "direct"},
        {"id": "ch1", "semantics": "broadcast"}
      ],
      "nodes": [
        {"id": "start", "category": "start"},
        {"id": "end", "category": "end"}
      ],
      "edges": [
        {"id": "e1", "fromNode": "start", "toNode": "end", "kind": "control", "channelId": "ch1"}
      ]
    })
    check(not dupChan.ok)
    check("duplicate channelid" in dupChan.error.toLowerAscii())

    let badCap = normalizeGraphJson(%*{
      "schemaVersion": "1.0",
      "id": "bad_cap",
      "channels": [{"id": "ch1", "semantics": "queue", "capacity": "ten"}],
      "nodes": [
        {"id": "start", "category": "start"},
        {"id": "end", "category": "end"}
      ],
      "edges": [
        {"id": "e1", "fromNode": "start", "toNode": "end", "kind": "control", "channelId": "ch1"}
      ]
    })
    check(not badCap.ok)
    check("capacity" in badCap.error.toLowerAscii())

    # 4. Valid native inline ncSubgraph (with channels, slots array, edges, guarded cycle maxIterations: 2)
    let validSubPath = wsSub / "valid_native_sub.json"
    writeFile(validSubPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "outer_valid_sub",
      "maxSteps": 16,
      "slots": [{"id": "prompt", "slotType": "string", "defaultValue": ""}, {"id": "sub_out", "slotType": "any", "defaultValue": ""}],
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub",
          "category": "ncSubgraph",
          "writes": ["sub_out"],
          "outputMap": {"sub_out": "ans"},
          "subgraph": {
            "schemaVersion": "1.0",
            "id": "inner_guarded",
            "entryNode": "s_start",
            "maxSteps": 16,
            "slots": [
              {"id": "prompt", "slotType": "string", "defaultValue": ""},
              {"id": "ans", "slotType": "string", "defaultValue": ""},
              {"id": "iteration", "slotType": "int", "defaultValue": 0},
              {"id": "approved", "slotType": "bool", "defaultValue": false}
            ],
            "channels": [{"id": "ch_d", "semantics": "direct"}],
            "nodes": [
              {"id": "s_start", "category": "start"},
              {"id": "s_a", "category": "llm", "roleId": "architect", "interlocutorId": "architect", "config": {"promptTemplate": "A {{prompt}}", "outputSlot": "ans", "maxIterations": 2, "approveOnIteration": 2}},
              {"id": "s_r", "category": "router", "config": {"routes": [{"whenSlot": "approved", "equals": true, "target": "s_end"}], "defaultTarget": "s_a"}},
              {"id": "s_end", "category": "end"}
            ],
            "edges": [
              {"id": "se1", "fromNode": "s_start", "toNode": "s_a", "kind": "control", "channelId": "ch_d"},
              {"id": "se2", "fromNode": "s_a", "toNode": "s_r", "kind": "control", "channelId": "ch_d"},
              {"id": "se3", "fromNode": "s_r", "toNode": "s_a", "kind": "control", "channelId": "ch_d"},
              {"id": "se4", "fromNode": "s_r", "toNode": "s_end", "kind": "control", "channelId": "ch_d"}
            ]
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let valOk = cliExecute(@["validate", validSubPath, "--roles", "roles"])
    check(valOk.exitCode == 0)
    let runOk = cliExecute(@["run", validSubPath, "--roles", "roles", "--workspace", wsSub, "--mode", "mock", "--no-color"])
    check(runOk.exitCode == 0)

    # 5. 2-level nested inline ncSubgraph (outer -> mid -> leaf): valid passes, unguarded leaf fails validate
    let validNestedPath = wsSub / "valid_nested_sub.json"
    writeFile(validNestedPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "outer_nested",
      "maxSteps": 16,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "mid",
          "category": "ncSubgraph",
          "subgraph": {
            "schemaVersion": "1.0",
            "id": "mid_graph",
            "entryNode": "m_start",
            "maxSteps": 16,
            "slots": [{"id": "prompt", "slotType": "string", "defaultValue": ""}],
            "channels": [{"id": "ch_m", "semantics": "direct"}],
            "nodes": [
              {"id": "m_start", "category": "start"},
              {
                "id": "leaf",
                "category": "subgraph",
                "config": {
                  "subgraph": {
                    "schemaVersion": "1.0",
                    "id": "leaf_graph",
                    "entryNode": "l_start",
                    "maxSteps": 16,
                    "slots": [{"id": "prompt", "slotType": "string", "defaultValue": ""}, {"id": "leaf_ans", "slotType": "string", "defaultValue": ""}],
                    "channels": [{"id": "ch_l", "semantics": "direct"}],
                    "nodes": [
                      {"id": "l_start", "category": "start"},
                      {"id": "l_llm", "category": "llm", "roleId": "architect", "interlocutorId": "architect", "config": {"promptTemplate": "Leaf {{prompt}}", "outputSlot": "leaf_ans"}},
                      {"id": "l_end", "category": "end"}
                    ],
                    "edges": [
                      {"id": "le1", "fromNode": "l_start", "toNode": "l_llm", "kind": "control", "channelId": "ch_l"},
                      {"id": "le2", "fromNode": "l_llm", "toNode": "l_end", "kind": "control", "channelId": "ch_l"}
                    ]
                  }
                }
              },
              {"id": "m_end", "category": "end"}
            ],
            "edges": [
              {"id": "me1", "fromNode": "m_start", "toNode": "leaf", "kind": "control", "channelId": "ch_m"},
              {"id": "me2", "fromNode": "leaf", "toNode": "m_end", "kind": "control", "channelId": "ch_m"}
            ]
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "mid", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "mid", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    check(cliExecute(@["validate", validNestedPath, "--roles", "roles"]).exitCode == 0)
    check(cliExecute(@["run", validNestedPath, "--roles", "roles", "--workspace", wsSub, "--mode", "mock", "--no-color"]).exitCode == 0)

    let badNestedPath = wsSub / "bad_nested_sub.json"
    writeFile(badNestedPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "outer_bad_nested",
      "maxSteps": 16,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "mid",
          "category": "ncSubgraph",
          "subgraph": {
            "schemaVersion": "1.0",
            "id": "mid_graph",
            "maxSteps": 16,
            "channels": [{"id": "ch_m", "semantics": "direct"}],
            "nodes": [
              {"id": "m_start", "category": "start"},
              {
                "id": "leaf",
                "category": "subgraph",
                "config": {
                  "subgraph": {
                    "schemaVersion": "1.0",
                    "id": "leaf_bad_cycle",
                    "maxSteps": 16,
                    "channels": [{"id": "ch_l", "semantics": "direct"}],
                    "nodes": [
                      {"id": "l_start", "category": "start"},
                      {"id": "l_a", "category": "llm", "roleId": "architect", "config": {"promptTemplate": "A"}},
                      {"id": "l_b", "category": "llm", "roleId": "reviewer", "config": {"promptTemplate": "B"}},
                      {"id": "l_end", "category": "end"}
                    ],
                    "edges": [
                      {"id": "le1", "fromNode": "l_start", "toNode": "l_a", "kind": "control", "channelId": "ch_l"},
                      {"id": "le2", "fromNode": "l_a", "toNode": "l_b", "kind": "control", "channelId": "ch_l"},
                      {"id": "le3", "fromNode": "l_b", "toNode": "l_a", "kind": "control", "channelId": "ch_l"},
                      {"id": "le4", "fromNode": "l_b", "toNode": "l_end", "kind": "control", "channelId": "ch_l"}
                    ]
                  }
                }
              },
              {"id": "m_end", "category": "end"}
            ],
            "edges": [
              {"id": "me1", "fromNode": "m_start", "toNode": "leaf", "kind": "control", "channelId": "ch_m"},
              {"id": "me2", "fromNode": "leaf", "toNode": "m_end", "kind": "control", "channelId": "ch_m"}
            ]
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "mid", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "mid", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let badNestedVal = cliExecute(@["validate", badNestedPath])
    check(badNestedVal.exitCode == 1)
    check("cycle" in badNestedVal.stderrText.toLowerAscii())

    # 6. NIMGRAPH_KEYS redaction in validate / inspect / replay from isolated cwd
    let origCwd = getCurrentDir()
    let isoCwd = makeTempWs("iso_cwd_nimkeys")
    let hadNimKeys = existsEnv("NIMGRAPH_KEYS")
    let prevNimKeys = getEnv("NIMGRAPH_KEYS", "")
    defer:
      setCurrentDir(origCwd)
      if hadNimKeys:
        putEnv("NIMGRAPH_KEYS", prevNimKeys)
      else:
        delEnv("NIMGRAPH_KEYS")
      removeDir(isoCwd)

    let envSecret = "AIzaSyntheticNimgraphKeysEnv_98765"
    let extKeysPath = wsSub / "external.keys"
    writeFile(extKeysPath, "geminiKey: " & envSecret & "\n")
    putEnv("NIMGRAPH_KEYS", extKeysPath)

    let secGraphPath = wsSub / "sec_validate.json"
    writeFile(secGraphPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_" & envSecret,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "bad_" & envSecret, "category": "ncAlien"},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": []
    }, prettyMode = true))

    let secTracePath = wsSub / "sec_trace.json"
    writeFile(secTracePath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "graphId": "sec_trace",
      "status": "ok",
      "finalState": {"version": 1, "slots": {"out": envSecret}},
      "events": [
        {"seq": 1, "timestampMs": 1, "nodeId": "n1", "interlocutorId": "architect", "kind": "utterance", "text": "Leak " & envSecret, "meta": {}}
      ]
    }, prettyMode = true))

    let badJsonInspectPath = wsSub / "sec_inspect_bad.json"
    writeFile(badJsonInspectPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "unexpected_" & envSecret: true
    }, prettyMode = true))

    setCurrentDir(isoCwd)
    let vSec = cliExecute(@["validate", secGraphPath])
    check(vSec.exitCode == 1)
    check(envSecret notin vSec.stderrText)
    check("[REDACTED]" in vSec.stderrText)

    let iSec = cliExecute(@["inspect", secTracePath, "--json"])
    check(iSec.exitCode == 0)
    check(envSecret notin iSec.stdoutText)

    let rSec = cliExecute(@["replay", secTracePath, "--no-color"])
    check(rSec.exitCode == 0)
    check(envSecret notin rSec.stdoutText)
    check("[REDACTED]" in rSec.stdoutText)

    let rSecJson = cliExecute(@["replay", secTracePath, "--json"])
    check(rSecJson.exitCode == 0)
    check(envSecret notin rSecJson.stdoutText)
    check("[REDACTED]" in rSecJson.stdoutText)

    let iBad = cliExecute(@["inspect", wsSub / ("missing_" & envSecret & ".json")])
    check(iBad.exitCode == 1)
    check(envSecret notin iBad.stderrText)
    check("[REDACTED]" in iBad.stderrText)

  test "M5-R4 #1: recursive resolveRoles across inline and nested ncSubgraph (Scenario A fallback & Scenario B fail-closed)":
    let origCwd = getCurrentDir()
    let absRoles = origCwd / "roles"
    let emptyWs = makeTempWs("r4_sub_roles")
    defer:
      setCurrentDir(origCwd)
      removeDir(emptyWs)

    # Scenario A: inline and 2-level nested ncSubgraph with inner roleId ("architect", "reviewer")
    # succeeds without --roles from an isolated empty workspace via fallback role synthesis,
    # deduplicating repeated roleIds and preserving sorted id order.
    let subRolePath = emptyWs / "sub_role.json"
    writeFile(subRolePath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "outer_sub_role",
      "maxSteps": 16,
      "slots": {"prompt": "", "out": ""},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "top_rev", "category": "ncLlm", "roleId": "reviewer", "interlocutorId": "reviewer", "promptTemplate": "Top {{prompt}}", "outputSlot": "out"},
        {
          "id": "sub",
          "category": "ncSubgraph",
          "subgraph": {
            "schemaVersion": "1.0",
            "id": "mid_sub",
            "entryNode": "m_start",
            "maxSteps": 16,
            "slots": [{"id": "prompt", "slotType": "string", "defaultValue": ""}, {"id": "m_out", "slotType": "string", "defaultValue": ""}],
            "channels": [{"id": "ch_m", "semantics": "direct"}],
            "nodes": [
              {"id": "m_start", "category": "start"},
              {"id": "m_rev", "category": "llm", "roleId": "reviewer", "interlocutorId": "reviewer", "config": {"promptTemplate": "Mid {{prompt}}", "outputSlot": "m_out"}},
              {
                "id": "leaf",
                "category": "subgraph",
                "config": {
                  "subgraph": {
                    "schemaVersion": "1.0",
                    "id": "leaf_sub",
                    "entryNode": "l_start",
                    "maxSteps": 16,
                    "slots": [{"id": "prompt", "slotType": "string", "defaultValue": ""}, {"id": "l_out", "slotType": "string", "defaultValue": ""}],
                    "channels": [{"id": "ch_l", "semantics": "direct"}],
                    "nodes": [
                      {"id": "l_start", "category": "start"},
                      {"id": "s_arch", "category": "llm", "roleId": "architect", "interlocutorId": "architect", "config": {"promptTemplate": "Leaf {{prompt}}", "outputSlot": "l_out"}},
                      {"id": "l_end", "category": "end"}
                    ],
                    "edges": [
                      {"id": "le1", "fromNode": "l_start", "toNode": "s_arch", "kind": "control", "channelId": "ch_l"},
                      {"id": "le2", "fromNode": "s_arch", "toNode": "l_end", "kind": "control", "channelId": "ch_l"}
                    ]
                  }
                }
              },
              {"id": "m_end", "category": "end"}
            ],
            "edges": [
              {"id": "me1", "fromNode": "m_start", "toNode": "m_rev", "kind": "control", "channelId": "ch_m"},
              {"id": "me2", "fromNode": "m_rev", "toNode": "leaf", "kind": "control", "channelId": "ch_m"},
              {"id": "me3", "fromNode": "leaf", "toNode": "m_end", "kind": "control", "channelId": "ch_m"}
            ]
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "top_rev", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "top_rev", "to": "sub", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e3", "from": "sub", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))

    # Scenario B: inline and nested ncSubgraph with unknown roleId fails closed at validate and run time
    let subBadRolePath = emptyWs / "sub_bad_role.json"
    writeFile(subBadRolePath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "p_sub_bad_role",
      "maxSteps": 16,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub",
          "category": "ncSubgraph",
          "subgraph": {
            "schemaVersion": "1.0",
            "id": "inner_bad_role",
            "entryNode": "s_start",
            "maxSteps": 16,
            "slots": [{"id": "prompt", "slotType": "string", "defaultValue": ""}],
            "channels": [{"id": "ch_d", "semantics": "direct"}],
            "nodes": [
              {"id": "s_start", "category": "start"},
              {"id": "s_bad", "category": "llm", "roleId": "nonexistent_role_xyz", "config": {"promptTemplate": "Bad"}},
              {"id": "s_end", "category": "end"}
            ],
            "edges": [
              {"id": "se1", "fromNode": "s_start", "toNode": "s_bad", "kind": "control", "channelId": "ch_d"},
              {"id": "se2", "fromNode": "s_bad", "toNode": "s_end", "kind": "control", "channelId": "ch_d"}
            ]
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))

    setCurrentDir(emptyWs)

    let normA = normalizeGraphJson(parseJson(readFile(subRolePath)))
    check(normA.ok)
    let resolvedA = resolveRoles(normA.graph, "", requireExplicit = false, "")
    check(resolvedA.ok)
    check(resolvedA.roles.len == 2)
    check(resolvedA.roles[0].id == "architect")
    check(resolvedA.roles[1].id == "reviewer")

    let runA = cliExecute(@["run", subRolePath, "--workspace", emptyWs, "--mode", "mock", "--no-color"])
    check(runA.exitCode == 0)
    check("architect" in runA.stdoutText)
    check("reviewer" in runA.stdoutText)
    check("Leaf Evaluate nimgraph workflow" in runA.stdoutText)

    let valB = cliExecute(@["validate", subBadRolePath, "--roles", absRoles])
    check(valB.exitCode == 1)
    check("nonexistent_role_xyz" in valB.stderrText)

    let runB = cliExecute(@["run", subBadRolePath, "--roles", absRoles, "--workspace", emptyWs, "--mode", "mock"])
    check(runB.exitCode == 1)
    check("nonexistent_role_xyz" in runB.stderrText)

    # 2-level nested unknown roleId also fails closed at validate time
    let nestedBadRolePath = emptyWs / "nested_bad_role.json"
    writeFile(nestedBadRolePath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "p_nested_bad_role",
      "maxSteps": 16,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "mid",
          "category": "ncSubgraph",
          "subgraph": {
            "schemaVersion": "1.0",
            "id": "mid_ok",
            "entryNode": "m_start",
            "maxSteps": 16,
            "channels": [{"id": "ch_m", "semantics": "direct"}],
            "nodes": [
              {"id": "m_start", "category": "start"},
              {
                "id": "leaf",
                "category": "subgraph",
                "config": {
                  "subgraph": {
                    "schemaVersion": "1.0",
                    "id": "leaf_bad_role",
                    "entryNode": "l_start",
                    "maxSteps": 16,
                    "channels": [{"id": "ch_l", "semantics": "direct"}],
                    "nodes": [
                      {"id": "l_start", "category": "start"},
                      {"id": "l_bad", "category": "llm", "roleId": "missing_nested_role_99", "config": {"promptTemplate": "Bad"}},
                      {"id": "l_end", "category": "end"}
                    ],
                    "edges": [
                      {"id": "le1", "fromNode": "l_start", "toNode": "l_bad", "kind": "control", "channelId": "ch_l"},
                      {"id": "le2", "fromNode": "l_bad", "toNode": "l_end", "kind": "control", "channelId": "ch_l"}
                    ]
                  }
                }
              },
              {"id": "m_end", "category": "end"}
            ],
            "edges": [
              {"id": "me1", "fromNode": "m_start", "toNode": "leaf", "kind": "control", "channelId": "ch_m"},
              {"id": "me2", "fromNode": "leaf", "toNode": "m_end", "kind": "control", "channelId": "ch_m"}
            ]
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "mid", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "mid", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))

    let valNestedB = cliExecute(@["validate", nestedBadRolePath, "--roles", absRoles])
    check(valNestedB.exitCode == 1)
    check("missing_nested_role_99" in valNestedB.stderrText)

  test "M5-R5 #1: meta[\"subgraph\"] static validation, normalization, and mock execution":
    let ws = makeTempWs("r5_meta_subgraph")
    defer: removeDir(ws)
    let absRoles = getCurrentDir() / "roles"

    # 1. Unguarded cycle (c_a <-> c_b) in meta["subgraph"] fails validate
    let metaCyclePath = ws / "meta_cycle.json"
    writeFile(metaCyclePath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_meta_cycle",
      "maxSteps": 16,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub_meta",
          "category": "ncSubgraph",
          "meta": {
            "subgraph": {
              "schemaVersion": "1.0",
              "id": "inner_meta_cycle",
              "maxSteps": 16,
              "channels": [{"id": "ch_d", "semantics": "direct"}],
              "nodes": [
                {"id": "c_start", "category": "start"},
                {"id": "c_a", "category": "llm", "roleId": "architect", "config": {"promptTemplate": "A"}},
                {"id": "c_b", "category": "llm", "roleId": "reviewer", "config": {"promptTemplate": "B"}},
                {"id": "c_end", "category": "end"}
              ],
              "edges": [
                {"id": "ce1", "fromNode": "c_start", "toNode": "c_a", "kind": "control", "channelId": "ch_d"},
                {"id": "ce2", "fromNode": "c_a", "toNode": "c_b", "kind": "control", "channelId": "ch_d"},
                {"id": "ce3", "fromNode": "c_b", "toNode": "c_a", "kind": "control", "channelId": "ch_d"},
                {"id": "ce4", "fromNode": "c_b", "toNode": "c_end", "kind": "control", "channelId": "ch_d"}
              ]
            }
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub_meta", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub_meta", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let resCycle = cliExecute(@["validate", metaCyclePath, "--roles", absRoles])
    check(resCycle.exitCode == 1)
    check("cycle" in resCycle.stderrText.toLowerAscii())

    # 2. Unknown toolName in meta["subgraph"] fails validate
    let metaBadToolPath = ws / "meta_bad_tool.json"
    writeFile(metaBadToolPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_meta_bad_tool",
      "maxSteps": 16,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub_meta",
          "category": "ncSubgraph",
          "meta": {
            "subgraph": {
              "schemaVersion": "1.0",
              "id": "inner_meta_bad_tool",
              "maxSteps": 16,
              "channels": [{"id": "ch_d", "semantics": "direct"}],
              "nodes": [
                {"id": "t_start", "category": "start"},
                {"id": "t_bad", "category": "tool", "toolName": "bogus_nonexistent_tool"},
                {"id": "t_end", "category": "end"}
              ],
              "edges": [
                {"id": "te1", "fromNode": "t_start", "toNode": "t_bad", "kind": "control", "channelId": "ch_d"},
                {"id": "te2", "fromNode": "t_bad", "toNode": "t_end", "kind": "control", "channelId": "ch_d"}
              ]
            }
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub_meta", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub_meta", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let resBadTool = cliExecute(@["validate", metaBadToolPath, "--roles", absRoles])
    check(resBadTool.exitCode == 1)
    check("bogus_nonexistent_tool" in resBadTool.stderrText)

    # 3. Dangling edge in meta["subgraph"] fails validate
    let metaDanglingPath = ws / "meta_dangling.json"
    writeFile(metaDanglingPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_meta_dangling",
      "maxSteps": 16,
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub_meta",
          "category": "ncSubgraph",
          "meta": {
            "subgraph": {
              "schemaVersion": "1.0",
              "id": "inner_meta_dangling",
              "maxSteps": 16,
              "channels": [{"id": "ch_d", "semantics": "direct"}],
              "nodes": [
                {"id": "d_start", "category": "start"},
                {"id": "d_end", "category": "end"}
              ],
              "edges": [
                {"id": "de1", "fromNode": "d_start", "toNode": "no_such_node", "kind": "control", "channelId": "ch_d"}
              ]
            }
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub_meta", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub_meta", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let resDangling = cliExecute(@["validate", metaDanglingPath, "--roles", absRoles])
    check(resDangling.exitCode == 1)
    check("no_such_node" in resDangling.stderrText)

    # 4. Non-object meta["subgraph"] fails validate
    for badVal in [%"not_an_object", %42, %["a"]]:
      let metaNonObjPath = ws / "meta_non_obj.json"
      writeFile(metaNonObjPath, toCanonicalJsonString(%*{
        "schemaVersion": "1.0",
        "id": "g_meta_non_obj",
        "maxSteps": 16,
        "nodes": [
          {"id": "start", "category": "ncStart"},
          {"id": "sub_meta", "category": "ncSubgraph", "meta": {"subgraph": badVal}},
          {"id": "end", "category": "ncEnd"}
        ],
        "edges": [
          {"id": "e1", "from": "start", "to": "sub_meta", "kind": "mkControl", "semantics": "csDirect"},
          {"id": "e2", "from": "sub_meta", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
        ]
      }, prettyMode = true))
      let resNonObj = cliExecute(@["validate", metaNonObjPath, "--roles", absRoles])
      check(resNonObj.exitCode == 1)
      check("object" in resNonObj.stderrText.toLowerAscii())

    # 5. Native meta["subgraph"] omitting factoryId passes validate and executes cleanly
    let metaNativePath = ws / "meta_native_no_fid.json"
    writeFile(metaNativePath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_meta_native_no_fid",
      "maxSteps": 16,
      "slots": [
        {"id": "prompt", "slotType": "string", "defaultValue": ""},
        {"id": "out", "slotType": "string", "defaultValue": ""}
      ],
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub_meta_native",
          "category": "ncSubgraph",
          "writes": ["out"],
          "outputMap": {"out": "inner_ans"},
          "meta": {
            "subgraph": {
              "schemaVersion": "1.0",
              "id": "inner_native_no_fid",
              "entryNode": "n_start",
              "maxSteps": 16,
              "slots": [
                {"id": "prompt", "slotType": "string", "defaultValue": ""},
                {"id": "inner_ans", "slotType": "string", "defaultValue": ""}
              ],
              "channels": [{"id": "ch_d", "semantics": "direct"}],
              "nodes": [
                {"id": "n_start", "category": "start"},
                {"id": "f_arch", "category": "llm", "roleId": "architect", "interlocutorId": "architect", "config": {"promptTemplate": "MetaNative {{prompt}}", "outputSlot": "inner_ans"}},
                {"id": "n_end", "category": "end"}
              ],
              "edges": [
                {"id": "ne1", "fromNode": "n_start", "toNode": "f_arch", "kind": "control", "channelId": "ch_d"},
                {"id": "ne2", "fromNode": "f_arch", "toNode": "n_end", "kind": "control", "channelId": "ch_d"}
              ]
            }
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub_meta_native", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub_meta_native", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let valNative = cliExecute(@["validate", metaNativePath, "--roles", absRoles])
    check(valNative.exitCode == 0)
    check("VALID schemaVersion=1.0" in valNative.stdoutText)
    let runNative = cliExecute(@["run", metaNativePath, "--roles", absRoles, "--workspace", ws, "--mode", "mock", "--no-color"])
    check(runNative.exitCode == 0)
    check("MetaNative" in runNative.stdoutText)

    # 6. Simplified E2E-dialect meta["subgraph"] passes validate and executes cleanly
    let metaSimplePath = ws / "meta_simple_e2e.json"
    writeFile(metaSimplePath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_meta_simple_e2e",
      "maxSteps": 16,
      "slots": {"prompt": "", "out": ""},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub_meta_simple",
          "category": "ncSubgraph",
          "writes": ["out"],
          "outputMap": {"out": "simple_ans"},
          "meta": {
            "subgraph": {
              "schemaVersion": "1.0",
              "id": "inner_simple_e2e",
              "maxSteps": 16,
              "nodes": [
                {"id": "s_start", "category": "ncStart"},
                {"id": "s_rev", "category": "ncLlm", "roleId": "reviewer", "interlocutorId": "reviewer", "promptTemplate": "MetaSimple {{prompt}}", "outputSlot": "simple_ans"},
                {"id": "s_end", "category": "ncEnd"}
              ],
              "edges": [
                {"id": "se1", "from": "s_start", "to": "s_rev", "kind": "mkControl", "semantics": "csDirect"},
                {"id": "se2", "from": "s_rev", "to": "s_end", "kind": "mkControl", "semantics": "csDirect"}
              ]
            }
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub_meta_simple", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub_meta_simple", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let valSimple = cliExecute(@["validate", metaSimplePath, "--roles", absRoles])
    check(valSimple.exitCode == 0)
    check("VALID schemaVersion=1.0" in valSimple.stdoutText)
    let runSimple = cliExecute(@["run", metaSimplePath, "--roles", absRoles, "--workspace", ws, "--mode", "mock", "--no-color"])
    check(runSimple.exitCode == 0)
    check("MetaSimple" in runSimple.stdoutText)
