## Suite hors-ligne de normalizeGraphJson et de la garde de boucle SCC (I2, V1-V8, SPEC 5.4, C11.4).
import std/[unittest, json, options, os, strutils]
import core/[ids, types, graph]
import cli/[runner, cli]
import cli_test_support

suite "CLI normalizeGraphJson (I2, V1-V8, C11.4)":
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

  test "C10.3/C-VER-1.2: normalizeGraphJson upgrades 1.0 legacy string conditions to 1.1 and round-trips inspect->validate":
    let ws = makeTempWs("bug1_legacy_cond")
    defer: removeDir(ws)

    let legacyDoc = %*{
      "schemaVersion": "1.0",
      "id": "g_legacy_cond",
      "maxSteps": 8,
      "slots": {"score": 85},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {"id": "r", "category": "ncRouter", "reads": ["score"],
         "routes": [{"whenSlot": "score", "gte": 80, "target": "end"}]},
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "r", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "r", "to": "end", "kind": "mkControl", "semantics": "csDirect", "condition": "score >= 80"}
      ]
    }
    let normRes = normalizeGraphJson(legacyDoc)
    check(normRes.ok)
    check(normRes.graph.schemaVersion == CurrentSchemaVersion)
    check(normRes.graph.edges[1].condition.isSome)
    let reDec = graphFromJson(graphToJson(normRes.graph))
    check(reDec.issue.isNone)

    let gPath = ws / "legacy_cond.json"
    writeFile(gPath, toCanonicalJsonString(legacyDoc, prettyMode = true))
    let insRes = cliExecute(@["inspect", gPath, "--json"])
    check(insRes.exitCode == 0)
    let normPath = ws / "normalized_from_inspect.json"
    writeFile(normPath, toCanonicalJsonString(parseJson(insRes.stdoutText)["graph"], prettyMode = true))
    let valNorm = cliExecute(@["validate", normPath])
    check(valNorm.exitCode == 0)
    check("VALID schemaVersion=" & CurrentSchemaVersion in valNorm.stdoutText)

    let subLegacyDoc = %*{
      "schemaVersion": "1.0",
      "id": "g_parent_sub_legacy",
      "maxSteps": 10,
      "slots": {"prompt": "hi", "sub_out": ""},
      "nodes": [
        {"id": "start", "category": "ncStart"},
        {
          "id": "sub_n",
          "category": "ncSubgraph",
          "writes": ["sub_out"],
          "outputMap": {"sub_out": "c_out"},
          "config": {
            "subgraph": {
              "schemaVersion": "1.0",
              "id": "child_legacy_cond",
              "maxSteps": 8,
              "slots": {"score": 90, "c_out": ""},
              "nodes": [
                {"id": "cs", "category": "ncStart"},
                {"id": "cr", "category": "ncRouter", "reads": ["score"],
                 "routes": [{"whenSlot": "score", "gte": 80, "target": "ca"}]},
                {"id": "ca", "category": "ncLlm", "promptTemplate": "C", "outputSlot": "c_out"},
                {"id": "ce", "category": "ncEnd"}
              ],
              "edges": [
                {"id": "ce1", "from": "cs", "to": "cr", "kind": "mkControl", "semantics": "csDirect"},
                {"id": "ce2", "from": "cr", "to": "ca", "kind": "mkControl", "semantics": "csDirect", "condition": "score >= 80"},
                {"id": "ce3", "from": "ca", "to": "ce", "kind": "mkData", "semantics": "csDirect"}
              ]
            }
          }
        },
        {"id": "end", "category": "ncEnd"}
      ],
      "edges": [
        {"id": "e1", "from": "start", "to": "sub_n", "kind": "mkControl", "semantics": "csDirect"},
        {"id": "e2", "from": "sub_n", "to": "end", "kind": "mkData", "semantics": "csDirect"}
      ]
    }
    let subNorm = normalizeGraphJson(subLegacyDoc)
    check(subNorm.ok)
    check(subNorm.graph.nodes[1].config["subgraph"]["schemaVersion"].getStr() == CurrentSchemaVersion)
    let subPath = ws / "sub_legacy.json"
    writeFile(subPath, toCanonicalJsonString(subLegacyDoc, prettyMode = true))
    check(cliExecute(@["validate", subPath, "--roles", "roles"]).exitCode == 0)
    check(cliExecute(@["run", subPath, "--roles", "roles", "--mode", "mock", "--no-color"]).exitCode == 0)
