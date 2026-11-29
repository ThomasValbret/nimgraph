## Suite hors-ligne de meta["subgraph"] : validation statique, normalisation et exécution mock (M5-R5 #1, C11.4).
import std/[unittest, json, os, strutils]
import core/types
import cli/[runner, cli]
import cli_test_support

suite "CLI meta subgraph (M5-R5, C11.4)":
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
