## Suite hors-ligne des ncSubgraph inline/imbriqués avec canaux et rédaction NIMGRAPH_KEYS (M5-R3 #2, C11.4).
import std/[unittest, json, os, strutils]
import core/types
import cli/[runner, cli]
import cli_test_support

suite "CLI Inline subgraph & channels (M5-R3, C11.4)":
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
