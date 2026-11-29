## Suite d'intégration M9 : merge_policy, subgraph_iso, subgraph_norm, inspect --json, T3-12/14/15 (C7, C8, AC7.1-AC8.3).
import std/[unittest, json, options, os, strutils]
import ../src/core/[ids, types, state, graph, validate, checkpoint, accounting, events, builder, joins, runtime]
import ../src/channels/channels
import ../src/llm/mock
import ../src/tools/provider
import ../src/roles/[loader, accounting_bridge, merge_policy, subgraph_iso, factories]
import ../src/cli/[cli, control, subgraph_norm, m9_helpers, runner]

proc makeWs(tag: string): string =
  let d = getTempDir() / ("nimgraph_m9_int_" & tag & "_" & $getCurrentProcessId())
  if dirExists(d): removeDir(d)
  createDir(d)
  result = d

proc mkSlot(id: string, st: SlotType = stString, def: JsonNode = newJNull()): SlotDecl =
  result = SlotDecl(id: SlotId(id), slotType: st, defaultValue: def)

proc mkEnv(id, fn, tn, ch: string, k: MessageKind, p: JsonNode): Envelope =
  result = Envelope(
    schemaVersion: CurrentSchemaVersion, id: id, kind: k,
    channelId: ChannelId(ch), fromNode: NodeId(fn), toNode: some(NodeId(tn)),
    step: 1, payload: p, meta: newJNull()
  )

proc runDirectIsoFail(ws: string, roles: seq[RoleSpec], snap: State, failNode: NodeDef): NodeOutcome =
  let d = RoleRuntimeDeps(
    llmClient: newEchoMockClient("mock-model"),
    toolProvider: defaultToolProvider(ws),
    roles: roles,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
  )
  result = executeSubgraphNodeIso(
    SubgraphExecDeps(
      maxSubgraphDepth: 4, roles: roles, defaultModel: "mock-model",
      acquireRouter: proc(): Option[ChannelRouter] {.gcsafe.} = some(newChannelRouter()),
      buildChildRegistry: proc(depth: int, g: GraphDef): NodeRegistry {.gcsafe.} =
        buildNodeRegistry(d, g)
    ),
    0, @[], NodeContext(runId: RunId("iso-fail"), step: 1, node: failNode, stateSnapshot: snap)
  )

suite "M9 Wave 2b Integration (C7 Joins & C8 Subgraphs)":
  test "C7 joins.nim encNids empty seq serializes to [] and round-trips":
    var b = newGraphBuilder("m9_enc_nids", "EncNids", maxSteps = 8)
    b.addSlot("prompt", stString, defaultValue = %"go")
    b.addSlot("out_a"); b.addSlot("out_b"); b.addSlot("merged")
    b.addChannel("bc", csBroadcast); b.addChannel("bar", csBarrier); b.addChannel("dir", csDirect)
    b.addNode(NodeDef(id: NodeId("start"), category: ncStart))
    b.addNode(NodeDef(id: NodeId("a"), category: ncLlm, factoryId: FactoryLlm))
    b.addNode(NodeDef(id: NodeId("b"), category: ncLlm, factoryId: FactoryLlm))
    b.addNode(NodeDef(id: NodeId("m"), category: ncMerge, factoryId: FactoryMerge,
      config: %*{"joinPolicy": "quorum", "quorum": 1, "outputSlot": "merged"}))
    b.addNode(NodeDef(id: NodeId("end"), category: ncEnd))
    b.addEdge("e1", "start", "a", mkControl, "bc")
    b.addEdge("e2", "start", "b", mkControl, "bc")
    b.addEdge("e3", "a", "m", mkData, "bar")
    b.addEdge("e4", "b", "m", mkData, "bar")
    b.addEdge("e5", "m", "end", mkControl, "dir")
    let g = b.build()
    let coord = initJoinCoordinator(g)
    let j = joinCoordinatorToJson(coord)
    check(j["cancelledNodes"].kind == JArray and j["cancelledNodes"].len == 0)
    check(j["trackers"][0]["winnerBranches"].kind == JArray)
    let dec = joinCoordinatorFromJson(g, j)
    check(dec.err.isNone)

  test "C7 merge_policy: all_required abort, quorum/first_success ignore mkError, empty reads, all-error fail, modes":
    let stRes = newState(@[
      mkSlot("prompt", stString, %"hi"), mkSlot("leaked", stString, %"do_not_leak"),
      mkSlot("a_out", stString, %"val_a"), mkSlot("merged", stString)
    ])
    check(stRes.err.isNone)
    let snap = stRes.state
    let outEdge = @[EdgeDef(id: EdgeId("eo"), fromNode: NodeId("m"), toNode: NodeId("end"),
      kind: mkControl, channelId: ChannelId("dir"))]
    let okEnv = mkEnv("ok1", "b1", "m", "bar", mkData, %*{"content": "ok-1"})
    let errEnv = mkEnv("er1", "b2", "m", "dir", mkError, %*{"code": "errToolFailed", "message": "boom"})

    # 1. jpAllRequired fails closed on mkError without writing outputSlot
    let nAll = NodeDef(id: NodeId("m"), category: ncMerge,
      config: %*{"joinPolicy": "all_required", "mergeMode": "object", "outputSlot": "merged"})
    let rAll = executeMergeNodeWithPolicy(outEdge, @[], NodeContext(node: nAll, stateSnapshot: snap, inbox: @[okEnv, errEnv]))
    check(rAll.err.isSome and rAll.deltas.len == 0 and rAll.outbound.len == 0)

    # 2. jpFirstSuccess ignores mkError when satisfied and merges winning inbox only when reads is empty
    let nFs = NodeDef(id: NodeId("m"), category: ncMerge,
      config: %*{"joinPolicy": "first_success", "mergeMode": "object", "outputSlot": "merged"})
    let rFs = executeMergeNodeWithPolicy(outEdge, @[], NodeContext(node: nFs, stateSnapshot: snap, inbox: @[errEnv, okEnv]))
    check(rFs.err.isNone and rFs.deltas.len == 1)
    let mVal = rFs.deltas[0].value.getStr()
    check("ok-1" in mVal and "do_not_leak" notin mVal and "boom" notin mVal)

    # 3. jpQuorum(2) unreachable when only 1 ok + 1 error -> errJoinQuorumUnreachable
    let nQuo = NodeDef(id: NodeId("m"), category: ncMerge,
      config: %*{"joinPolicy": "quorum", "quorum": 2, "mergeMode": "array", "outputSlot": "merged"})
    let rQuoFail = executeMergeNodeWithPolicy(outEdge, @[], NodeContext(node: nQuo, stateSnapshot: snap, inbox: @[okEnv, errEnv]))
    check(rQuoFail.err.isSome and rQuoFail.err.get().code == "errJoinQuorumUnreachable")

    # 4. jpFirstSuccess all mkError -> errJoinAllBranchesFailed
    let rFsFail = executeMergeNodeWithPolicy(outEdge, @[], NodeContext(node: nFs, stateSnapshot: snap, inbox: @[errEnv]))
    check(rFsFail.err.isSome and rFsFail.err.get().code == "errJoinAllBranchesFailed")

    # 5. array, concat, and passthrough modes under quorum(2)
    let ok2 = mkEnv("ok2", "b3", "m", "bar", mkData, %*{"content": "ok-2"})
    let rArr = executeMergeNodeWithPolicy(outEdge, @[], NodeContext(node: nQuo, stateSnapshot: snap, inbox: @[okEnv, ok2]))
    check(rArr.err.isNone and rArr.deltas[0].value.getStr().startsWith("["))
    let nCat = NodeDef(id: NodeId("m"), category: ncMerge,
      config: %*{"joinPolicy": "first_success", "mergeMode": "concat", "outputSlot": "merged"})
    let rCat = executeMergeNodeWithPolicy(outEdge, @[], NodeContext(node: nCat, stateSnapshot: snap, inbox: @[okEnv, ok2]))
    check(rCat.err.isNone and "\n" in rCat.deltas[0].value.getStr())
    let nPass = NodeDef(id: NodeId("m"), category: ncMerge,
      config: %*{"joinPolicy": "first_success", "mergeMode": "passthrough"})
    let rPass = executeMergeNodeWithPolicy(outEdge, @[], NodeContext(node: nPass, stateSnapshot: snap, inbox: @[errEnv, okEnv]))
    check(rPass.err.isNone and rPass.outbound.len == 1 and rPass.outbound[0].payload["content"].getStr() == "ok-1")

  test "C8 subgraph_iso: config.graph, strict slot boundary, AccountingScope, monotonic seq, and embedded checkpoint":
    let ws = makeWs("sub_iso")
    defer: removeDir(ws)
    let catRes = loadRolesDir("roles")
    check(catRes.ok)

    var cb = newGraphBuilder("child_iso", "Child Iso", maxSteps = 12)
    cb.addSlot("p_in", stString, defaultValue = %"")
    cb.addSlot("secret_child", stString, defaultValue = %"child_secret")
    cb.addSlot("c_mid", stString, defaultValue = %"")
    cb.addSlot("c_out", stString, defaultValue = %"")
    cb.addChannel("ch_c", csDirect)
    cb.addNode(NodeDef(id: NodeId("cs"), category: ncStart, factoryId: FactoryStart))
    cb.addNode(NodeDef(id: NodeId("c_a"), category: ncLlm, factoryId: FactoryLlm, roleId: "architect",
      reads: @[SlotId("p_in"), SlotId("secret_child")], writes: @[SlotId("c_mid")],
      config: %*{"promptTemplate": "A:{{slot:p_in}}|{{slot:secret_child}}", "outputSlot": "c_mid"}))
    cb.addNode(NodeDef(id: NodeId("c_b"), category: ncLlm, factoryId: FactoryLlm, roleId: "reviewer",
      reads: @[SlotId("c_mid")], writes: @[SlotId("c_out")],
      config: %*{"promptTemplate": "B:{{slot:c_mid}}", "outputSlot": "c_out"}))
    cb.addNode(NodeDef(id: NodeId("ce"), category: ncEnd, factoryId: FactoryEnd))
    cb.addEdge("ce1", "cs", "c_a", mkControl, "ch_c")
    cb.addEdge("ce2", "c_a", "c_b", mkData, "ch_c")
    cb.addEdge("ce3", "c_b", "ce", mkData, "ch_c")
    let childG = cb.build()

    var pb = newGraphBuilder("parent_iso", "Parent Iso", maxSteps = 16)
    pb.addSlot("prompt", stString, defaultValue = %"hi")
    pb.addSlot("p_in", stString, defaultValue = %"from_parent")
    pb.addSlot("parent_secret", stString, defaultValue = %"must_stay_in_parent")
    pb.addSlot("p_out", stString, defaultValue = %"")
    pb.addChannel("ch_p", csDirect)
    pb.addNode(NodeDef(id: NodeId("start"), category: ncStart, factoryId: FactoryStart))
    pb.addNode(NodeDef(id: NodeId("sub_n"), category: ncSubgraph, factoryId: FactorySubgraph,
      reads: @[SlotId("p_in")], writes: @[SlotId("p_out")],
      config: %*{
        "subgraphId": "iso_scope_1",
        "reads": ["p_in"], "writes": ["p_out"],
        "inputMap": {"p_in": "p_in"}, "outputMap": {"p_out": "c_out"},
        "allowBudgetOverrun": true, "maxBudgetEur": 0.5,
        "graph": graphToJson(childG)
      }))
    pb.addNode(NodeDef(id: NodeId("end"), category: ncEnd, factoryId: FactoryEnd))
    pb.addEdge("pe1", "start", "sub_n", mkControl, "ch_p")
    pb.addEdge("pe2", "sub_n", "end", mkData, "ch_p")
    let parentG = pb.build()
    check(validateGraph(parentG).ok)
    let builtStr = toCanonicalJsonString(graphToJson(parentG), false)
    let normP = normalizeGraphJson(parseJson(builtStr))
    check(normP.ok and toCanonicalJsonString(graphToJson(normP.graph), false) == builtStr)
    let insp = inspectGraphJsonPayload("GraphDef", CurrentSchemaVersion, "ok", parseJson(builtStr),
      proc(d: JsonNode): tuple[ok: bool, graph: GraphDef, error: string] =
        let r = normalizeGraphJson(d); result = (r.ok, r.graph, r.error))
    check(toCanonicalJsonString(insp["graph"], false) == builtStr)

    let deps = RoleRuntimeDeps(
      llmClient: newEchoMockClient("mock-model"),
      toolProvider: defaultToolProvider(ws),
      roles: catRes.catalog.roles,
      channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
    )
    let reg = buildNodeRegistry(deps, parentG)
    let evs = new(seq[StreamEvent])
    let estFn = makeRoleEstimateMicroUsd(catRes.catalog.roles, "mock-model")
    let parentLedger = newMemoryAccountingLedger(some(100_000'i64))
    let fullRes = runGraph(parentG, reg, RunConfig(
      runId: RunId("m9-iso"), channelRouter: some(newChannelRouter()),
      accountingSink: some(parentLedger.asSink()), estimateMicroUsd: estFn, eventSink: newMemoryEventSink(evs)
    ))
    check(fullRes.status == rsCompleted)
    check(not fullRes.finalState.hasSlot(SlotId("secret_child")))
    check(not fullRes.finalState.hasSlot(SlotId("c_mid")))
    check(fullRes.finalState.getSlot(SlotId("parent_secret")).get().getStr() == "must_stay_in_parent")
    check("child_secret" in fullRes.finalState.getSlot(SlotId("p_out")).get().getStr())
    check(reconstructTimeline(evs[]).ok)
    var sawScope = false
    for e in evs[]:
      if "iso_scope_1" in toCanonicalJsonString(e.payload): sawScope = true
    check(sawScope)

    var pRoll = parentG
    pRoll.nodes[2].config = cloneJson(parentG.nodes[2].config)
    pRoll.nodes[2].config["allowBudgetOverrun"] = %false; pRoll.nodes[2].config.delete("maxBudgetEur")
    let rollL = newMemoryAccountingLedger(some(100_000'i64))
    check(runGraph(pRoll, buildNodeRegistry(deps, pRoll), RunConfig(runId: RunId("m9-roll"), channelRouter: some(newChannelRouter()),
      accountingSink: some(rollL.asSink()), estimateMicroUsd: estFn)).status == rsCompleted)
    let recs = allRecords(rollL)
    check(recs.len == 2 and recs[0].scope.runId == recs[0].attemptId.runId and recs[0].scope.subgraphId == some("iso_scope_1"))
    check(settleLedger(rollL, recs[0].attemptId, recs[0].scope, recs[0].settledMicroUsd.get(), recs[0].usage).isNone)

    var pOver = parentG
    pOver.nodes[2].config = cloneJson(parentG.nodes[2].config)
    pOver.nodes[2].config.delete("maxBudgetEur")
    let tightL = newMemoryAccountingLedger(some(1'i64))
    check(runGraph(pOver, buildNodeRegistry(deps, pOver), RunConfig(runId: RunId("m9-over"), channelRouter: some(newChannelRouter()),
      accountingSink: some(tightL.asSink()), estimateMicroUsd: estFn)).status == rsCompleted)

    # Direct subgraph_iso real error propagation (never errUnknownSubgraph)
    let failToolNode = NodeDef(
      id: NodeId("sub_fail"), category: ncSubgraph,
      config: %*{
        "subgraphId": "sub_f",
        "graph": {
          "schemaVersion": "1.1", "id": "sub_f_g", "maxSteps": 8,
          "slots": [{"id": "c_err", "slotType": "string", "defaultValue": ""}],
          "channels": [{"id": "c_ch", "semantics": "direct"}],
          "nodes": [
            {"id": "cs", "category": "start", "factoryId": "start"},
            {"id": "cf", "category": "tool", "factoryId": "tool", "toolName": "dev_file_read", "writes": ["c_err"],
             "config": {"toolName": "dev_file_read", "toolArgs": {"path": "missing_subgraph_file.txt"}, "outputSlot": "c_err"}},
            {"id": "ce", "category": "end", "factoryId": "end"}
          ],
          "edges": [
            {"id": "e1", "fromNode": "cs", "toNode": "cf", "kind": "control", "channelId": "c_ch"},
            {"id": "e2", "fromNode": "cf", "toNode": "ce", "kind": "data", "channelId": "c_ch"}
          ]
        }
      }
    )
    let isoRes = runDirectIsoFail(ws, catRes.catalog.roles, fullRes.finalState, failToolNode)
    check(isoRes.err.isSome and "missing_subgraph_file.txt" in isoRes.err.get().message)
    check(isoRes.deltas.len == 0)

    # Interrupted mid-subgraph at post_barrier:c_a and resumed
    let intRes = runGraph(parentG, reg, RunConfig(
      runId: RunId("m9-iso-res"), channelRouter: some(newChannelRouter()),
      injectFault: "post_barrier:c_a"
    ))
    check(intRes.status == rsRunning and intRes.lastCheckpoint.isSome)
    let cpJson = checkpointToJson(intRes.lastCheckpoint.get())
    check("iso_scope_1" in toCanonicalJsonString(cpJson))
    let resRun = runGraph(parentG, reg, RunConfig(
      runId: RunId("m9-iso-res"), channelRouter: some(newChannelRouter()),
      resumeFrom: intRes.lastCheckpoint
    ))
    check(resRun.status == rsCompleted)
    check(resRun.finalState.getSlot(SlotId("p_out")) == fullRes.finalState.getSlot(SlotId("p_out")))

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
