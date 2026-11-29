# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Suite de tests de régression adversariaux Tier 5 (M6 Phase 2 : R12, R28, R32, R37, D2, D6, I2, I9).
import std/[unittest, json, options, os, strutils, math]
import core/[ids, types, delta, state, checkpoint, runtime]
import tools/[types as toolTypes, provider, web_tools]
import roles/factories
import cli/cli

proc makeTier5TempDir(tag: string): string =
  let base = getTempDir() / ("nimgraph_tier5_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

suite "Tier 5 Adversarial Hardening (Gaps 1-8)":
  test "Gap 1: docs/.keys and *.keys secrets are redacted in stdout, stderr, --trace, and --checkpoint":
    let ws = makeTier5TempDir("gap1")
    createDir(ws / "docs")
    defer: removeDir(ws)

    let secRoot = "AIzaSyntheticRootKey_1111"
    let secDocs = "AIzaSyntheticDocsKey_2222"
    let secNamed = "AIzaSyntheticNamedKey_3333"
    writeFile(ws / ".keys", "geminiKey: " & secRoot & "\n")
    writeFile(ws / "docs" / ".keys", "geminiKey: " & secDocs & "\n")
    writeFile(ws / "docs" / "extra.keys", "openaiKey: " & secNamed & "\n")

    let gPath = ws / "g.json"
    let tPath = ws / "trace.json"
    let cPath = ws / "ckpt.json"
    writeFile(gPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_docs_keys",
      "maxSteps": 16,
      "slots": {"o": {}, "o2": {}},
      "nodes": [
        {"id": "s", "category": "ncStart"},
        {"id": "r1", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "docs/.keys"}, "outputSlot": "o"},
        {"id": "r2", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "docs/extra.keys"}, "outputSlot": "o2"},
        {"id": "e", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "s", "to": "r1", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "r1", "to": "r2", "kind": "mkData", "semantics": "csDirect"},
        {"id": "e3", "from": "r2", "to": "e", "kind": "mkData", "semantics": "csDirect"}
      ]
    }, prettyMode = true))

    let res = cliExecute(@[
      "run", gPath, "--workspace", ws, "--prompt", "Audit " & secDocs,
      "--trace", tPath, "--checkpoint", cPath, "--json"
    ])
    check(res.exitCode == 0)
    check(secDocs notin res.stdoutText)
    check(secDocs notin res.stderrText)
    check(secNamed notin res.stdoutText)
    check(secNamed notin res.stderrText)
    check(secDocs notin readFile(tPath))
    check(secDocs notin readFile(cPath))
    check(secNamed notin readFile(tPath))
    check(secNamed notin readFile(cPath))
    check("[REDACTED]" in res.stdoutText)

  test "Gap 2: preScanWorkspaceAndKeys cannot be tricked by --prompt --keys or duplicate --keys":
    let origCwd = getCurrentDir()
    let cleanCwd = makeTier5TempDir("gap2_cwd")
    let ws = makeTier5TempDir("gap2_ws")
    defer:
      setCurrentDir(origCwd)
      removeDir(cleanCwd)
      removeDir(ws)

    let secRoot = "AIzaSyntheticPreScanKey_4444"
    let secWs = "AIzaSyntheticPreScanWs_5555"
    writeFile(ws / "real.keys", "geminiKey: " & secRoot & "\n")
    writeFile(ws / ".keys", "geminiKey: " & secWs & "\n")
    let gPath = ws / "g.json"
    writeFile(gPath, """{"schemaVersion":"1.0","id":"g","nodes":[{"id":"s","category":"ncStart"},{"id":"e","category":"ncEnd"}],"edges":[{"id":"e1","from":"s","to":"e","kind":"mkControl","semantics":"csDirect"}]}""")

    setCurrentDir(cleanCwd)
    let rPromptTrick = cliExecute(@[
      "run", "--keys", ws / "real.keys", "--prompt", "--keys", gPath, "--unknown-" & secRoot
    ])
    check(rPromptTrick.exitCode == 2)
    check(secRoot notin rPromptTrick.stderrText)
    check("[REDACTED]" in rPromptTrick.stderrText)

    let rDupKeys = cliExecute(@[
      "run", "--keys", ws / "real.keys", "--keys", ws / "nonexistent.keys", gPath, "--unknown-" & secRoot
    ])
    check(rDupKeys.exitCode == 2)
    check(secRoot notin rDupKeys.stderrText)
    check("[REDACTED]" in rDupKeys.stderrText)

    let rWsTrick = cliExecute(@[
      "run", "--workspace", ws, "--prompt", "--workspace", gPath, "--unknown-" & secWs
    ])
    check(rWsTrick.exitCode == 2)
    check(secWs notin rWsTrick.stderrText)
    check("[REDACTED]" in rWsTrick.stderrText)

  test "Gap 3: non-finite floats (Inf/NaN) fail closed in sql_tools, factories round-trip, and core/delta":
    let ws = makeTier5TempDir("gap3")
    defer: removeDir(ws)

    let prov = defaultToolProvider(ws)
    let qPosInf = prov.run("sql_query", %*{"db": ":memory:", "sql": "SELECT 1e999 AS x;"})
    check(not qPosInf.ok)
    check("non-finite" in qPosInf.error.toLowerAscii())

    let qNegInf = prov.run("sql_query", %*{"db": ":memory:", "sql": "SELECT -1e999 AS y;"})
    check(not qNegInf.ok)

    let chkInf = prov.run("sql_check", %*{
      "db": ":memory:",
      "assertions": ["SELECT 1e999;"]
    })
    check(not chkInf.ok)

    # Through ncTool via cliExecute: must exit 1 rather than exit 0 with {"ok":false,"error":""}
    let gPath = ws / "sql_inf.json"
    let tPath = ws / "sql_trace.json"
    writeFile(gPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_sql_inf",
      "maxSteps": 8,
      "slots": {"q_out": {}},
      "nodes": [
        {"id": "s", "category": "ncStart"},
        {"id": "q", "category": "ncTool", "toolName": "sql_query", "toolArgs": {"db": ":memory:", "sql": "SELECT 1e999 AS x;"}, "outputSlot": "q_out"},
        {"id": "e", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "s", "to": "q", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "q", "to": "e", "kind": "mkData", "semantics": "csDirect"}
      ]
    }, prettyMode = true))
    let cliInf = cliExecute(@["run", gPath, "--workspace", ws, "--trace", tPath])
    check(cliInf.exitCode == 1)
    check(cliInf.stderrText.len > 0)

    # Custom ToolProvider returning non-finite JFloat must fail closed in makeToolRunner round-trip
    var badTp = ToolProvider(
      listTools: proc(): seq[ToolSpec] {.gcsafe.} =
        result = @[ToolSpec(name: "bad_float_tool", description: "returns inf", category: "test")],
      run: proc(name: string, args: JsonNode): ToolResult {.gcsafe.} =
        result = toolOk(%*{"x": newJFloat(Inf)})
    )
    let deps = RoleRuntimeDeps(toolProvider: badTp)
    let runner = makeToolRunner(deps, @[])
    let stInit = newState(@[SlotDecl(id: SlotId("o"), slotType: stAny)]).state
    let outc = runner.run(NodeContext(
      runId: RunId("r"),
      step: 1,
      node: NodeDef(id: NodeId("t1"), category: ncTool, toolName: "bad_float_tool", writes: @[SlotId("o")]),
      stateSnapshot: stInit
    ))
    check(outc.err.isSome)
    check(outc.err.get().message.len > 0)
    check(outc.info.len == 1)
    check(not outc.info[0].meta["ok"].getBool())
    check(outc.info[0].meta["error"].getStr().len > 0)

    # core/delta.nim rejects top-level and nested NaN/Inf/-Inf across doSet, doMergeObject, doAppend, and restoreState
    let decls = @[
      SlotDecl(id: SlotId("f"), slotType: stFloat),
      SlotDecl(id: SlotId("obj"), slotType: stJsonObject),
      SlotDecl(id: SlotId("arr"), slotType: stJsonArray)
    ]
    var st = newState(decls).state
    for badVal in [newJFloat(Inf), newJFloat(NegInf), newJFloat(NaN)]:
      let rTop = applyDelta(st, Delta(sourceNode: NodeId("n1"), slotId: SlotId("f"), op: doSet, value: badVal))
      check(not rTop.ok)
      check(rTop.error.get().code == "errNonFiniteFloat")

      let rNestedObj = applyDelta(st, Delta(
        sourceNode: NodeId("n1"),
        slotId: SlotId("obj"),
        op: doSet,
        value: %*{"nested": {"arr": [1, badVal]}}
      ))
      check(not rNestedObj.ok)
      check(rNestedObj.error.get().code == "errNonFiniteFloat")

      let rMerge = applyDelta(st, Delta(
        sourceNode: NodeId("n1"),
        slotId: SlotId("obj"),
        op: doMergeObject,
        value: %*{"k": badVal}
      ))
      check(not rMerge.ok)

      let rAppend = applyDelta(st, Delta(
        sourceNode: NodeId("n1"),
        slotId: SlotId("arr"),
        op: doAppend,
        value: %*{"k": badVal}
      ))
      check(not rAppend.ok)

    var badSlots = newJObject()
    badSlots["obj"] = %*{"deep": [newJFloat(Inf)]}
    let restRes = restoreState(decls, badSlots, 1'i64)
    check(restRes.err.isSome)
    check(restRes.err.get().code == "errNonFiniteFloat")

  test "Gap 4: malformed cwd/roles fails closed when --roles is omitted":
    let origCwd = getCurrentDir()
    let ws = makeTier5TempDir("gap4")
    createDir(ws / "roles")
    defer:
      setCurrentDir(origCwd)
      removeDir(ws)

    let gPath = ws / "g.json"
    writeFile(gPath, """{"schemaVersion":"1.0","id":"g","nodes":[{"id":"s","category":"ncStart"},{"id":"a","category":"ncLlm","roleId":"architect","promptTemplate":"hi","outputSlot":"o"},{"id":"e","category":"ncEnd"}],"edges":[{"id":"e1","from":"s","to":"a","kind":"mkControl","semantics":"csDirect"},{"id":"e2","from":"a","to":"e","kind":"mkData","semantics":"csDirect"}]}""")

    # 1. Corrupt JSON in cwd/roles
    writeFile(ws / "roles" / "broken.json", "{bad json")
    setCurrentDir(ws)
    let rBroken = cliExecute(@["run", gPath, "--workspace", ws, "--mode", "mock"])
    check(rBroken.exitCode == 1)
    check(rBroken.stderrText.len > 0)
    let vBroken = cliExecute(@["validate", gPath])
    check(vBroken.exitCode == 1)
    check(vBroken.stderrText.len > 0)

    # 2. Bad schemaVersion in cwd/roles
    writeFile(ws / "roles" / "broken.json", """{"schemaVersion":"9.9","id":"architect","name":"Arch","interlocutorId":"architect","color":"cyan","systemPrompt":"hi","model":"m"}""")
    let rBadVer = cliExecute(@["run", gPath, "--workspace", ws, "--mode", "mock"])
    check(rBadVer.exitCode == 1)
    check("schemaVersion" in rBadVer.stderrText)

    # 3. Duplicate role IDs in cwd/roles
    writeFile(ws / "roles" / "broken.json", """{"schemaVersion":"1.0","id":"architect","name":"Arch1","interlocutorId":"architect","color":"cyan","systemPrompt":"hi","model":"m"}""")
    writeFile(ws / "roles" / "dup.json", """{"schemaVersion":"1.0","id":"architect","name":"Arch2","interlocutorId":"architect","color":"green","systemPrompt":"hi","model":"m"}""")
    let rDup = cliExecute(@["run", gPath, "--workspace", ws, "--mode", "mock"])
    check(rDup.exitCode == 1)
    check("duplicate" in rDup.stderrText.toLowerAscii())

  test "Gap 5: duplicate readyNodes in Checkpoint fails closed":
    let g = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "dup",
      entryNode: NodeId("s"),
      maxSteps: 4,
      slots: @[SlotDecl(id: SlotId("arr"), slotType: stJsonArray)],
      channels: @[ChannelDef(id: ChannelId("c"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("s"), category: ncStart),
        NodeDef(id: NodeId("n1"), category: ncLlm, factoryId: "f"),
        NodeDef(id: NodeId("e"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("s"), toNode: NodeId("n1"), kind: mkControl, channelId: ChannelId("c")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("n1"), toNode: NodeId("e"), kind: mkControl, channelId: ChannelId("c"))
      ]
    )
    let reg: NodeRegistry = @[("f", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      result = NodeOutcome(deltas: @[Delta(sourceNode: ctx.node.id, seqInNode: 0, slotId: SlotId("arr"), op: doAppend, value: %"x", step: ctx.step)])
    ))]
    let badCp = Checkpoint(
      schemaVersion: CurrentSchemaVersion,
      runId: RunId("r"),
      graphId: "dup",
      step: 1,
      nextSeq: 2,
      state: %*{"schemaVersion": "1.0", "slots": {}, "version": 0},
      readyNodes: @[NodeId("n1"), NodeId("n1")],
      channelStates: %*{"schemaVersion": "1.0", "router": {"schemaVersion": "1.0", "pending": []}},
      status: rsRunning
    )
    let res = runGraph(g, reg, RunConfig(resumeFrom: some(badCp)))
    check(res.status == rsFailed)
    check(res.error.isSome)
    check(res.error.get().code == "errDuplicateReadyNode")

  test "Gap 6: executeReplayCommand validates TraceFile required fields and status strictly":
    let ws = makeTier5TempDir("gap6")
    defer: removeDir(ws)

    let badCases = [
      """{"schemaVersion":"1.0","events":[]}""",
      """{"schemaVersion":"1.0","graphId":"","events":[],"finalState":{},"status":"ok"}""",
      """{"schemaVersion":"1.0","graphId":"g","events":[],"finalState":{},"status":"bogus_status"}""",
      """{"schemaVersion":"1.0","graphId":"g","events":[],"finalState":{},"status":"running"}""",
      """{"schemaVersion":"1.0","graphId":"g","events":[],"status":"ok"}""",
      """{"schemaVersion":"1.0","graphId":"g","events":[],"finalState":"not_obj","status":"ok"}"""
    ]
    for idx, body in badCases:
      let p = ws / ("bad_trace_" & $idx & ".json")
      writeFile(p, body)
      let r = cliExecute(@["replay", p])
      check(r.exitCode == 1)
      check(r.stderrText.len > 0)

    let validTrace = ws / "ok_trace.json"
    writeFile(validTrace, """{"schemaVersion":"1.0","graphId":"g","events":[{"seq":1,"timestampMs":1,"nodeId":"n1","interlocutorId":"architect","kind":"utterance","text":"hello","meta":{}}],"finalState":{"version":1,"slots":{}},"status":"ok"}""")
    let rOk = cliExecute(@["replay", validTrace, "--no-color"])
    check(rOk.exitCode == 0)
    check("hello" in rOk.stdoutText)

  test "Gap 7: dev_shell scrubs sensitive env vars and checkShellAllowlist blocks $ expansion and find -exec":
    let ws = makeTier5TempDir("gap7")
    defer: removeDir(ws)

    let envKeys = [
      ("GEMINI_API_KEY", "SYNTH_GEMINI_SECRET"),
      ("OPENAI_API_KEY", "SYNTH_OPENAI_SECRET"),
      ("GITHUB_TOKEN", "SYNTH_GH_TOKEN"),
      ("CUSTOM_SECRET", "SYNTH_CUSTOM_SECRET")
    ]
    var prevVals: seq[tuple[had: bool, val: string]] = @[]
    for item in envKeys:
      prevVals.add((existsEnv(item[0]), getEnv(item[0], "")))
      putEnv(item[0], item[1])
    defer:
      for i, item in envKeys:
        if prevVals[i].had:
          putEnv(item[0], prevVals[i].val)
        else:
          delEnv(item[0])

    let shFree = defaultToolProvider(ws, allowShell = true)
    let shEnv = shFree.run("dev_shell", %*{"command": "echo $GEMINI_API_KEY:$OPENAI_API_KEY:$GITHUB_TOKEN:$CUSTOM_SECRET"})
    check(shEnv.ok)
    let stdoutText = shEnv.output["stdout"].getStr()
    for item in envKeys:
      check(item[1] notin stdoutText)

    let shAllow = defaultToolProvider(ws, allowShell = true, shellAllowlist = @["echo", "find"])
    check(not shAllow.run("dev_shell", %*{"command": "echo ${IFS}hi"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "echo $HOME"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . -exec id \\;"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . -execdir id +"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . -ok id \\;"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . -okdir id \\;"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . \"-exec\" id \\;"}).ok)
    check(shAllow.run("dev_shell", %*{"command": "find . -maxdepth 1"}).ok)

  test "Gap 8: web_tools blocks RFC 3879 fec0::/10 and rejects inet_aton hex/octal overflow":
    check(checkUrlSsrfStatic("http://[fec0::1]/").isSome)
    check(checkUrlSsrfStatic("http://[feff::1]/").isSome)
    check(isBlockedIp("fec0::1"))
    check(isBlockedIp("feff:ffff::1"))

    check(tryParseInetAtonIpv4("0x10000000008080808").isNone)
    check(tryParseInetAtonIpv4("0x1000000007f000001").isNone)
    check(tryParseInetAtonIpv4("020000000000010040201010").isNone)
    check(tryParseInetAtonIpv4("99999999999999999999").isNone)

    # Zero-padded valid 32-bit hex/octal forms remain accurately parsed & checked
    check(tryParseInetAtonIpv4("0x000000007f000001").isSome)
    check(isBlockedIp("0x000000007f000001"))
    check(tryParseInetAtonIpv4("0x0000000008080808").isSome)
    check(not isBlockedIp("0x0000000008080808"))

suite "Tier 5 Adversarial Hardening (Round 2 Regressions)":
  test "R2 Gap 1: dev_shell allowlist blocks backslash and internal-quote find bypasses while allowing valid quotes":
    let ws = makeTier5TempDir("r2_gap1")
    defer: removeDir(ws)
    writeFile(ws / "note.txt", "ok\n")

    let shAllow = defaultToolProvider(ws, allowShell = true, shellAllowlist = @["echo", "find"])
    let pwnBs = ws / "PWN_BS"
    let pwnSq = ws / "PWN_SQ"
    let pwnDq = ws / "PWN_DQ"
    let pwnDir = ws / "PWN_DIR"
    let pwnOk = ws / "PWN_OK"

    check(not shAllow.run("dev_shell", %*{"command": "find . \\-exec touch " & pwnBs & " {} +"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . -e''xec touch " & pwnSq & " {} +"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . -e\"\"xec touch " & pwnDq & " {} +"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . \\-execdir touch PWN_DIR {} +"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . -o''k touch " & pwnOk & " {} +"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . \\-okdir touch PWN_OKDIR {} +"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . \"-e\"'xec' touch " & pwnSq & " {} +"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "find . -delete"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "\"find\" . -maxdepth 1"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "echo 'unclosed"}).ok)
    check(not shAllow.run("dev_shell", %*{"command": "echo a\0b"}).ok)

    check(not fileExists(pwnBs))
    check(not fileExists(pwnSq))
    check(not fileExists(pwnDq))
    check(not fileExists(pwnDir))
    check(not fileExists(pwnOk))

    let validQuoted = shAllow.run("dev_shell", %*{"command": "echo \"hello world\""})
    check(validQuoted.ok)
    check(validQuoted.output["stdout"].getStr() == "hello world")

    let validSingle = shAllow.run("dev_shell", %*{"command": "echo 'single quoted'"})
    check(validSingle.ok)
    check(validSingle.output["stdout"].getStr() == "single quoted")

    let validFind = shAllow.run("dev_shell", %*{"command": "find . -name \"*.txt\""})
    check(validFind.ok)
    check("note.txt" in validFind.output["stdout"].getStr())

  test "R2 Gap 2: multi-keys and multi-workspace secrets are redacted from persisted --trace and --checkpoint":
    let ws1 = makeTier5TempDir("r2_gap2_ws1")
    let ws2 = makeTier5TempDir("r2_gap2_ws2")
    let extDir = makeTier5TempDir("r2_gap2_ext")
    defer:
      removeDir(ws1)
      removeDir(ws2)
      removeDir(extDir)

    let secWs1 = "AIzaSynthWs1Secret_7001"
    let secWs2 = "AIzaSynthWs2Secret_7002"
    let secExt1 = "AIzaSynthExt1Secret_7003"
    let secExt2 = "AIzaSynthExt2Secret_7004"
    writeFile(ws1 / ".keys", "geminiKey: " & secWs1 & "\n")
    writeFile(ws2 / ".keys", "geminiKey: " & secWs2 & "\n")
    let extKeys1 = extDir / "first.keys"
    let extKeys2 = extDir / "second.keys"
    writeFile(extKeys1, "geminiKey: " & secExt1 & "\n")
    writeFile(extKeys2, "geminiKey: " & secExt2 & "\n")

    let gPath = ws2 / "g.json"
    let tPath = extDir / "trace_multi.json"
    let cPath = extDir / "ckpt_multi.json"
    writeFile(gPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "id": "g_multi_keys",
      "maxSteps": 8,
      "slots": {"o": {}},
      "nodes": [
        {"id": "s", "category": "ncStart"},
        {"id": "r", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": ".keys"}, "outputSlot": "o"},
        {"id": "e", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "s", "to": "r", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "r", "to": "e", "kind": "mkData", "semantics": "csDirect"}
      ]
    }, prettyMode = true))

    let res = cliExecute(@[
      "run", gPath,
      "--workspace", ws1, "--workspace", ws2,
      "--keys", extKeys1, "--keys", extKeys2,
      "--prompt", "Check " & secExt1 & " and " & secWs1,
      "--trace", tPath, "--checkpoint", cPath, "--json"
    ])
    check(res.exitCode == 0)
    let traceOnDisk = readFile(tPath)
    let ckptOnDisk = readFile(cPath)
    for sec in [secWs1, secWs2, secExt1, secExt2]:
      check(sec notin res.stdoutText)
      check(sec notin res.stderrText)
      check(sec notin traceOnDisk)
      check(sec notin ckptOnDisk)
    check("[REDACTED]" in traceOnDisk)
    check("[REDACTED]" in ckptOnDisk)

    let dTrace = extDir / "demo_trace_multi.json"
    let dCkpt = extDir / "demo_ckpt_multi.json"
    let demoRes = cliExecute(@[
      "demo", "--motif", "panel",
      "--workspace", ws1, "--workspace", ws2,
      "--keys", extKeys1, "--keys", extKeys2,
      "--prompt", "Demo " & secExt1 & " " & secWs1,
      "--trace", dTrace, "--checkpoint", dCkpt, "--no-color"
    ])
    check(demoRes.exitCode == 0)
    let dTraceDisk = readFile(dTrace)
    let dCkptDisk = readFile(dCkpt)
    for sec in [secWs1, secWs2, secExt1, secExt2]:
      check(sec notin demoRes.stdoutText)
      check(sec notin dTraceDisk)
      check(sec notin dCkptDisk)

  test "R2 Gap 3: sql_check rejects programmatic non-finite JFloat in expected fail-closed":
    let ws = makeTier5TempDir("r2_gap3")
    defer: removeDir(ws)

    let prov = defaultToolProvider(ws)
    for badExpected in [
      newJFloat(Inf),
      newJFloat(NegInf),
      newJFloat(NaN),
      %*{"nested": [1, newJFloat(Inf)]}
    ]:
      let resEq = prov.run("sql_check", %*{
        "db": ":memory:",
        "assertions": [%*{"query": "SELECT 1;", "expectOp": "eq", "expected": badExpected}]
      })
      check(not resEq.ok)
      check("non-finite" in resEq.error.toLowerAscii())
      let rawEq = $toolResultToJson(resEq)
      check(":inf" notin rawEq.toLowerAscii())
      check(":-inf" notin rawEq.toLowerAscii())
      check(":nan" notin rawEq.toLowerAscii())
      let parsedEq = parseJson(rawEq)
      check(not parsedEq["ok"].getBool())
      check(not parsedEq["data"].hasKey("failures"))

      let resTruthy = prov.run("sql_check", %*{
        "db": ":memory:",
        "assertions": [%*{"query": "SELECT 0;", "expectOp": "truthy", "expected": badExpected}]
      })
      check(not resTruthy.ok)
      check("non-finite" in resTruthy.error.toLowerAscii())
