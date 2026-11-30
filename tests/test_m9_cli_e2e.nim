## Suite d'intégration M9 : normalisation CLI, inspect --json et scénarios T3-12/14/15 (C7, C8).
import std/[unittest, json, options, os, strutils]
import ../src/core/[ids, types]
import ../src/cli/[cli, control, subgraph_norm, m9_helpers, runner]
import m9_test_support

suite "M9 Wave 2b Integration: CLI & T3 Scenarios (C7, C8)":
  test "C7/C8 CLI norm, inspect --json graph, --inject-fault point:nodeId, T3-12, T3-14, T3-15":
    let ws = makeWs("cli_m9")
    defer: removeDir(ws)

    # 1. control.nim accepts point:nodeId and rejects bogus
    let spec = buildControlSpec()
    check(parseCliArgs(spec, @["run", "g.json", "--inject-fault", "post_barrier:rs_a"]).ok)
    check(parseCliArgs(spec, @["run", "g.json", "--fault-inject", "post_barrier:rs_a"]).ok)
    check(parseCliArgs(spec, @["run", "g.json", "--inject-fault", "bogus"]).exitCode == 2)

    # 2. parseCliChannelDef rejects negative queueWaitMs & getInlineSubgraphJson detects config.graph
    let badCh = parseCliChannelDef(
      %*{"id": "ch_q", "semantics": "queue", "capacity": 1, "queueWaitMs": -5},
      proc(s: string): Option[ChannelSemantics] = parseChannelSemanticsFlex(s),
      proc(s: string): Option[MessageKind] = parseMessageKindFlex(s)
    )
    check(not badCh.ok)
    let gNode = NodeDef(id: NodeId("sg"), category: ncSubgraph, config: %*{"graph": {"id": "cg"}})
    check(getInlineSubgraphJson(gNode).present)

    # 3. normalizeGraphJson handles queueWaitMs + isSubgraph undeclared child read fail
    let subBad = %*{
      "schemaVersion": "1.1", "id": "p_bad", "slots": {"parent_sec": "x", "p_out": ""},
      "nodes": [
        {"id": "s", "category": "ncStart"},
        {"id": "sub", "category": "ncSubgraph", "config": {
          "subgraphId": "sub_x", "reads": [], "writes": [],
          "graph": {
            "schemaVersion": "1.1", "id": "c_bad", "slots": {"c_out": ""},
            "nodes": [
              {"id": "cs", "category": "ncStart"},
              {"id": "cl", "category": "ncLlm", "roleId": "architect", "reads": ["parent_sec"], "outputSlot": "c_out"},
              {"id": "ce", "category": "ncEnd"}
            ],
            "edges": [
              {"id": "ce1", "from": "cs", "to": "cl", "kind": "mkControl", "semantics": "csDirect"},
              {"id": "ce2", "from": "cl", "to": "ce", "kind": "mkData", "semantics": "csDirect"}
            ]
          }
        }},
        {"id": "e", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "s", "to": "sub", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub", "to": "e", "kind": "mkData", "semantics": "csDirect"}
      ]
    }
    check(not normalizeGraphJson(subBad).ok)
    var subOmit = cloneJson(subBad)
    subOmit["nodes"][1]["config"]["graph"].delete("slots")
    check(not normalizeGraphJson(subOmit).ok)
    subOmit["schemaVersion"] = %"1.0"
    subOmit["nodes"][1]["config"]["graph"]["schemaVersion"] = %"1.0"
    check(not normalizeGraphJson(subOmit).ok)

    # 3. inspect --json includes canonical graph with queueWaitMs when > 0 and omits when 0
    let gPath = ws / "ins_q.json"
    writeFile(gPath, toCanonicalJsonString(%*{
      "schemaVersion": "1.1", "id": "ins_q", "maxSteps": 10,
      "channels": [
        {"id": "ch_d", "semantics": "direct", "capacity": 0, "allowedKinds": ["control", "data"]},
        {"id": "ch_q", "semantics": "queue", "capacity": 1, "queueWaitMs": 250, "allowedKinds": ["data"]}
      ],
      "nodes": [
        {"id": "s", "category": "ncStart"},
        {"id": "m", "category": "ncMerge", "config": {"joinPolicy": "quorum", "quorum": 1}},
        {"id": "e", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "s", "to": "m", "kind": "data", "channelId": "ch_q"},
        {"id": "e2", "from": "m", "to": "e", "kind": "control", "channelId": "ch_d"}
      ]
    }, prettyMode = true))
    let ins = cliExecute(@["inspect", gPath, "--json"])
    check(ins.exitCode == 0)
    let insDoc = parseJson(ins.stdoutText)
    check(insDoc.hasKey("graph"))
    check(insDoc["graph"]["channels"][0].hasKey("queueWaitMs") == false)
    check(insDoc["graph"]["channels"][1]["queueWaitMs"].getInt() == 250)
    check(insDoc["graph"]["nodes"][1]["config"]["joinPolicy"].getStr() == "quorum")

    # 4. T3-12, T3-14, T3-15 end-to-end via cliExecute on real T3 fixtures
    let t3b = parseJson(readFile("tests/e2e/fixtures/phase2/t3_t4_scenarios/graphs_t3_b.json"))
    let gp12 = ws / "t3_12.json"
    writeFile(gp12, toCanonicalJsonString(t3b["g_c5_c8_subgraph"], prettyMode = true))
    let ev12 = ws / "ev12.ndjson"
    let r12Fail = cliExecute(@["run", gp12, "--mode", "mock", "--workspace", ws,
      "--max-budget-eur", "0.00002", "--events", ev12, "--no-color"])
    check(r12Fail.exitCode == 1 and "budget" in readFile(ev12).toLowerAscii())

    let gp14 = ws / "t3_14.json"
    writeFile(gp14, toCanonicalJsonString(t3b["g_c7_c8_sub_merge"], prettyMode = true))
    let tr14 = ws / "tr14.json"
    let r14 = cliExecute(@["run", gp14, "--mode", "mock", "--workspace", ws,
      "--concurrency", "2", "--trace", tr14, "--no-color"])
    check(r14.exitCode == 0)
    let sl14 = parseJson(readFile(tr14))["finalState"]["slots"]
    check(sl14["parent_guard"].getStr() == "untouched" and sl14["merged_sub"].getStr().len > 0)

    let gp15 = ws / "t3_15.json"
    writeFile(gp15, toCanonicalJsonString(t3b["g_c8_c4_sub_resume"], prettyMode = true))
    let tr15Ref = ws / "tr15_ref.json"
    check(cliExecute(@["run", gp15, "--mode", "mock", "--workspace", ws, "--trace", tr15Ref, "--no-color"]).exitCode == 0)
    let ck15 = ws / "ck15.json"
    let r15Int = cliExecute(@["run", gp15, "--mode", "mock", "--workspace", ws,
      "--fault-inject", "post_barrier:rs_a", "--checkpoint", ck15, "--no-color"])
    check(r15Int.exitCode == 0 and "resumable_sub" in readFile(ck15))
    let tr15Res = ws / "tr15_res.json"
    check(cliExecute(@["run", gp15, "--mode", "mock", "--workspace", ws,
      "--resume", ck15, "--trace", tr15Res, "--no-color"]).exitCode == 0)
    check(parseJson(readFile(tr15Res))["finalState"]["slots"] == parseJson(readFile(tr15Ref))["finalState"]["slots"])
