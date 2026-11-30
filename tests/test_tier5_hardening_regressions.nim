## Suite de tests de régression adversariaux Tier 5 Round 2 (M6 Phase 2 : R12, R28, R37, D6).
import std/[unittest, json, os, strutils]
import core/types
import tools/[types as toolTypes, provider]
import cli/cli
import tier5_test_support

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
