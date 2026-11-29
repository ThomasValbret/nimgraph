## Suite hors-ligne de la résolution récursive des rôles dans les ncSubgraph (M5-R4 #1, C11.4).
import std/[unittest, json, os, strutils]
import core/types
import cli/[runner, cli]
import cli_test_support

suite "CLI Subgraph role resolution (M5-R4, C11.4)":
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
