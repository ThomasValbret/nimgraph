## Suite hors-ligne des échecs d'outil ncTool et de la récupération mkError (M5-R2 #5, M5-R3 #1, C11.4).
import std/[unittest, json, os, strutils]
import core/types
import cli/[runner, cli]
import cli_test_support

suite "CLI Tool failure & mkError recovery (M5, C11.4)":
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
