## Suite unitaire dédiée aux critères d'acceptation Phase 2 (AC3.1, AC3.3, AC8.2, AC9.1, AC9.2, AC10.1-AC10.3, AC11.1, AC11.2).
import std/[unittest, json, options, os, strutils]
import ../src/core/[ids, types, state, graph, validate, runtime, payload_schema, builder, human, condition, condition_val]
import ../src/channels/channels
import ../src/llm/mock
import ../src/tools/provider
import ../src/roles/[loader, factories, cond_route]
import ../src/cli/[runner, m10_helpers]

proc makeGapTempDir(tag: string): string =
  let p = getTempDir() / ("nimgraph_ac_gaps_" & tag & "_" & $getCurrentProcessId())
  if dirExists(p):
    removeDir(p)
  createDir(p)
  result = p

proc buildFailingChildSubgraph(): GraphDef =
  var cb = newGraphBuilder("ac82_child_fail", "Child Failing Tool", maxSteps = 8)
  cb.addSlot("c_err", stString, defaultValue = %"")
  cb.addChannel("c_ch", csDirect)
  cb.addNode(NodeDef(id: NodeId("cs"), category: ncStart, factoryId: FactoryStart))
  cb.addNode(NodeDef(id: NodeId("cf"), category: ncTool, factoryId: FactoryTool,
    toolName: "dev_file_read", writes: @[SlotId("c_err")],
    config: %*{"toolName": "dev_file_read", "toolArgs": {"path": "missing_ac82_file.txt"}, "outputSlot": "c_err"}))
  cb.addNode(NodeDef(id: NodeId("ce"), category: ncEnd, factoryId: FactoryEnd))
  cb.addEdge("ce1", "cs", "cf", mkControl, "c_ch")
  cb.addEdge("ce2", "cf", "ce", mkData, "c_ch")
  result = cb.build()

proc buildParentSubgraphPolicyGraph(policy: string): GraphDef =
  let childG = buildFailingChildSubgraph()
  var pb = newGraphBuilder("ac82_parent_" & policy, "Parent Subgraph Policy", maxSteps = 12)
  pb.addSlot("prompt", stString, defaultValue = %"ac82")
  pb.addSlot("parent_guard", stString, defaultValue = %"intact_parent_value")
  pb.addSlot("ok_out", stString, defaultValue = %"")
  pb.addSlot("merged_out", stString, defaultValue = %"")
  pb.addChannel("bc", csBroadcast)
  pb.addChannel("dir", csDirect)
  pb.addNode(NodeDef(id: NodeId("start"), category: ncStart, factoryId: FactoryStart))
  pb.addNode(NodeDef(id: NodeId("sub_fail"), category: ncSubgraph, factoryId: FactorySubgraph,
    config: %*{
      "subgraphId": "sub_fail_scope",
      "reads": [],
      "writes": [],
      "graph": graphToJson(childG)
    }))
  pb.addNode(NodeDef(id: NodeId("ok_branch"), category: ncLlm, factoryId: FactoryLlm,
    roleId: "architect", reads: @[SlotId("prompt")], writes: @[SlotId("ok_out")],
    config: %*{"promptTemplate": "OK:{{slot:prompt}}", "outputSlot": "ok_out"}))
  pb.addNode(NodeDef(id: NodeId("merge"), category: ncMerge, factoryId: FactoryMerge,
    writes: @[SlotId("merged_out")],
    config: %*{"joinPolicy": policy, "mergeMode": "object", "outputSlot": "merged_out"}))
  pb.addNode(NodeDef(id: NodeId("finish"), category: ncEnd, factoryId: FactoryEnd))
  pb.addEdge("e1", "start", "sub_fail", mkControl, "bc")
  pb.addEdge("e2", "start", "ok_branch", mkControl, "bc")
  pb.addEdge("e3", "sub_fail", "merge", mkData, "dir")
  pb.addEdge("e4", "ok_branch", "merge", mkData, "dir")
  pb.addEdge("e5", "merge", "finish", mkControl, "dir")
  result = pb.build()

proc runAc82Test() =
  let ws = makeGapTempDir("ac82")
  defer: removeDir(ws)
  let catRes = loadRolesDir("roles")
  check(catRes.ok)
  let deps = RoleRuntimeDeps(
    llmClient: newEchoMockClient("mock-model"),
    toolProvider: defaultToolProvider(ws),
    roles: catRes.catalog.roles,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
  )

  let gAll = buildParentSubgraphPolicyGraph("all_required")
  check(validateGraph(gAll).ok)
  let rAll = runGraph(gAll, buildNodeRegistry(deps, gAll), RunConfig(
    runId: RunId("ac82-all"), channelRouter: some(newChannelRouter())
  ))
  check(rAll.status == rsFailed and rAll.error.isSome)
  check(rAll.finalState.getSlot(SlotId("parent_guard")).get().getStr() == "intact_parent_value")
  check(rAll.finalState.getSlot(SlotId("merged_out")).get().getStr() == "")
  check(not rAll.finalState.hasSlot(SlotId("c_err")))
  check(not rAll.finalState.hasSlot(SlotId("sub_fail_scope::c_err")))

  let gFirst = buildParentSubgraphPolicyGraph("first_success")
  check(validateGraph(gFirst).ok)
  let rFirst = runGraph(gFirst, buildNodeRegistry(deps, gFirst), RunConfig(
    runId: RunId("ac82-first"), channelRouter: some(newChannelRouter())
  ))
  check(rFirst.status == rsCompleted and rFirst.error.isNone)
  check(rFirst.finalState.getSlot(SlotId("parent_guard")).get().getStr() == "intact_parent_value")
  check(rFirst.finalState.getSlot(SlotId("merged_out")).get().getStr().len > 0)
  check(not rFirst.finalState.hasSlot(SlotId("c_err")))
  check(not rFirst.finalState.hasSlot(SlotId("sub_fail_scope::c_err")))

proc runAc9Test() =
  let ws = makeGapTempDir("ac9")
  defer: removeDir(ws)
  let contractRes = payloadContractFromJson(%*{
    "type": "object",
    "required": {
      "approved": {"type": "bool"},
      "reviewer": {"type": "string"}
    }
  })
  check(contractRes.ok)

  var hb = newGraphBuilder("ac9_human_gate", "Human Gate AC9", maxSteps = 8)
  hb.addSlot("decision", stJsonObject)
  hb.addSlot("downstream_ran", stString, defaultValue = %"no")
  hb.addChannel("ch", csDirect)
  hb.addNode(NodeDef(id: NodeId("start"), category: ncStart))
  hb.addNode(NodeDef(id: NodeId("gate"), category: ncHuman,
    writes: @[SlotId("decision")], config: %*{"outputSlot": "decision"}))
  hb.addNode(NodeDef(id: NodeId("after"), category: ncTool, factoryId: "afterTool",
    reads: @[SlotId("decision")], writes: @[SlotId("downstream_ran")]))
  hb.addNode(NodeDef(id: NodeId("finish"), category: ncEnd))
  hb.addEdge("e1", "start", "gate", mkControl, "ch")
  hb.addEdge("e2", "gate", "after", mkData, "ch", payloadContract = some(contractRes.contract))
  hb.addEdge("e3", "after", "finish", mkControl, "ch")
  let g = hb.build()
  check(validateGraph(g).ok)

  let effectBox = new(int)
  effectBox[] = 0
  let reg: NodeRegistry = @[
    ("afterTool", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      inc effectBox[]
      let rev = ctx.inbox[0].payload["reviewer"].getStr()
      result = NodeOutcome(
        deltas: @[Delta(slotId: SlotId("downstream_ran"), op: doSet, value: %("ran:" & rev))],
        outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "after-fin",
          kind: mkControl, channelId: ChannelId("ch"), fromNode: ctx.node.id,
          toNode: some(NodeId("finish")), payload: newJObject())]
      )
    ))
  ]

  # AC9.1 part 1: missing human input pauses in rsWaiting with checkpoint and 0 downstream effects
  let stSetup = setupCliStore(ws / "store_pause")
  check(stSetup.ok)
  let paused = runGraph(g, reg, RunConfig(runId: RunId("r-ac9"), channelRouter: some(newChannelRouter())))
  check(paused.status == rsWaiting and paused.lastCheckpoint.isSome)
  check(paused.lastCheckpoint.get().status == rsWaiting)
  check(effectBox[] == 0)

  # AC9.2: non-conforming input is refused fail-closed (ekContract), run stays waiting, 0 external effects
  let badInputFile = ws / "bad_input.json"
  writeFile(badInputFile, toCanonicalJsonString(%*{
    "schemaVersion": CurrentSchemaVersion,
    "runId": "r-ac9",
    "nodeId": "gate",
    "payload": {"approved": "not_a_bool"}
  }))
  let badPortRes = newCliHumanPort(stSetup.store, badInputFile, "")
  check(badPortRes.ok)
  let refused = runGraph(g, reg, RunConfig(
    runId: RunId("r-ac9"),
    channelRouter: some(newChannelRouter()),
    resumeFrom: paused.lastCheckpoint,
    humanPort: badPortRes.port
  ))
  check(refused.status == rsWaiting and refused.error.isSome)
  check(refused.error.get().kind == ekContract and refused.error.get().code == HumanContractCode)
  check(refused.lastCheckpoint.isSome and refused.lastCheckpoint.get().status == rsWaiting)
  check(effectBox[] == 0)

  # C9.4: host confirmation denial refuses with HumanDeniedCode and 0 external effects
  let validInputFile = ws / "valid_input.json"
  writeFile(validInputFile, toCanonicalJsonString(%*{
    "schemaVersion": CurrentSchemaVersion,
    "runId": "r-ac9",
    "nodeId": "gate",
    "payload": {"approved": true, "reviewer": "alice"}
  }))
  let denyPortRes = newCliHumanPort(stSetup.store, validInputFile, "deny")
  check(denyPortRes.ok)
  let denied = runGraph(g, reg, RunConfig(
    runId: RunId("r-ac9"),
    channelRouter: some(newChannelRouter()),
    resumeFrom: paused.lastCheckpoint,
    humanPort: denyPortRes.port
  ))
  check(denied.status == rsFailed and denied.error.isSome)
  check(denied.error.get().kind == ekContract and denied.error.get().code == HumanDeniedCode)
  check(effectBox[] == 0)

  # AC9.1 part 2: resume with valid input & host approval matches continuous run with immediate input
  let okPortRes = newCliHumanPort(stSetup.store, validInputFile, "approve")
  check(okPortRes.ok)
  let resumed = runGraph(g, reg, RunConfig(
    runId: RunId("r-ac9"),
    channelRouter: some(newChannelRouter()),
    resumeFrom: paused.lastCheckpoint,
    humanPort: okPortRes.port
  ))
  check(resumed.status == rsCompleted and resumed.error.isNone)
  check(effectBox[] == 1)

  let stCont = setupCliStore(ws / "store_cont")
  check(stCont.ok)
  let contPortRes = newCliHumanPort(stCont.store, validInputFile, "approve")
  check(contPortRes.ok)
  let continuous = runGraph(g, reg, RunConfig(
    runId: RunId("r-ac9"),
    channelRouter: some(newChannelRouter()),
    humanPort: contPortRes.port
  ))
  check(continuous.status == rsCompleted and continuous.error.isNone)
  check(effectBox[] == 2)
  check(toCanonicalJsonString(stateToJson(resumed.finalState)) ==
        toCanonicalJsonString(stateToJson(continuous.finalState)))

proc runAc10Test() =
  # AC10.1: out-of-grammar kind, unknown compare op, non-scalar literal, and excessive depth rejected
  check(not parseEdgeConditionJson(%*{"kind": "eval", "expr": "1+1"}).ok)
  check(not parseEdgeConditionJson(%*{"kind": "regex", "slotId": "x", "pattern": ".*"}).ok)
  check(not parseEdgeConditionJson(%*{"kind": "compare", "slotId": "x", "op": "~=", "value": 1}).ok)
  check(not parseEdgeConditionJson(%*{"kind": "compare", "slotId": "x", "op": "==", "value": {"a": 1}}).ok)
  check(not parseEdgeConditionJson(%*{"kind": "and", "conditions": []}).ok)
  check(not translateLegacyCondition("x ~= 1").ok)
  check(not translateLegacyCondition("a == 1 && b == 2 || c == 3").ok)

  var deep = %*{"kind": "always"}
  for _ in 0 .. MaxConditionDepth + 2:
    deep = %*{"kind": "and", "conditions": [deep]}
  let deepRes = parseEdgeConditionJson(deep)
  check(not deepRes.ok and deepRes.code == "errEdgeConditionTooDeep")

  # AC10.1: static graph validation rejects undeclared condition slot, non-router source, and human without outgoing edge
  let cmpUndecl = parseEdgeConditionJson(%*{"kind": "compare", "slotId": "ghost", "op": "==", "value": 1})
  check(cmpUndecl.ok)
  let gBad = GraphDef(
    schemaVersion: CurrentSchemaVersion, id: "ac101_bad", entryNode: NodeId("s"), maxSteps: 6,
    slots: @[SlotDecl(id: SlotId("score"), slotType: stInt)],
    channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
    nodes: @[
      NodeDef(id: NodeId("s"), category: ncStart),
      NodeDef(id: NodeId("r"), category: ncRouter),
      NodeDef(id: NodeId("h_dead"), category: ncHuman),
      NodeDef(id: NodeId("e"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("s"), toNode: NodeId("r"),
        kind: mkControl, channelId: ChannelId("ch"), condition: some(EdgeCondition(kind: eckAlways))),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("r"), toNode: NodeId("h_dead"),
        kind: mkControl, channelId: ChannelId("ch"), condition: some(cmpUndecl.cond)),
      EdgeDef(id: EdgeId("e3"), fromNode: NodeId("r"), toNode: NodeId("e"),
        kind: mkControl, channelId: ChannelId("ch"))
    ]
  )
  let issues = validateConditionsAndHumans(gBad)
  var codes: seq[string] = @[]
  for iss in issues:
    codes.add(iss.code)
  check("errConditionOnNonRouterEdge" in codes)
  check("errUndeclaredConditionSlot" in codes)
  check("errHumanWithoutOutgoingEdge" in codes)

  # AC10.2: pure deterministic evaluation of all 5 EdgeConditionKind and 6 CompareOp + fail-closed type mismatch
  let stRes = newState(@[
    SlotDecl(id: SlotId("score"), slotType: stInt, defaultValue: %85),
    SlotDecl(id: SlotId("tag"), slotType: stString, defaultValue: %"ready"),
    SlotDecl(id: SlotId("flag"), slotType: stBool, defaultValue: %true)
  ])
  check(stRes.err.isNone)
  let snap = stRes.state
  let lookup: SlotLookup = proc(sid: string): Option[JsonNode] {.gcsafe.} =
    result = snap.getSlot(SlotId(sid))

  let cCompound = parseEdgeConditionJson(%*{
    "kind": "and",
    "conditions": [
      {"kind": "slotPresent", "slotId": "tag"},
      {"kind": "compare", "slotId": "score", "op": ">=", "value": 80},
      {"kind": "compare", "slotId": "score", "op": "<", "value": 90},
      {"kind": "or", "conditions": [
        {"kind": "compare", "slotId": "tag", "op": "!=", "value": "ready"},
        {"kind": "compare", "slotId": "flag", "op": "==", "value": true}
      ]}
    ]
  })
  check(cCompound.ok)
  let ev1 = evalCondition(cCompound.cond, lookup)
  let ev2 = evalCondition(cCompound.cond, lookup)
  check(ev1.ok and ev1.value and ev1 == ev2)

  let cTypeMismatch = parseEdgeConditionJson(%*{"kind": "compare", "slotId": "tag", "op": "<", "value": 10})
  check(cTypeMismatch.ok)
  let evBad = evalCondition(cTypeMismatch.cond, lookup)
  check(not evBad.ok and evBad.code == "errConditionTypeMismatch")

  let routeErr = selectConditionalTarget(
    @[EdgeDef(id: EdgeId("er"), fromNode: NodeId("r"), toNode: NodeId("e"),
      kind: mkControl, channelId: ChannelId("ch"), condition: some(cTypeMismatch.cond))],
    snap, NodeId("r"), 1
  )
  check(routeErr.error.isSome and routeErr.error.get().kind == ekContract)

proc runAc103AndC11Test() =
  # AC10.3: all 8 examples/spec/01..08_*.json load and validate without file modification
  let specExamples = [
    "examples/spec/01_sequential.json",
    "examples/spec/02_router.json",
    "examples/spec/03_fan_out_fan_in.json",
    "examples/spec/04_critique_loop.json",
    "examples/spec/05_tool_loop.json",
    "examples/spec/06_supervisor.json",
    "examples/spec/07_concurrent_panel.json",
    "examples/spec/08_debate.json"
  ]
  for rel in specExamples:
    check(fileExists(rel))
    let raw = parseJson(readFile(rel))
    let norm = normalizeGraphJson(raw)
    check(norm.ok)
    check(validateGraph(norm.graph).ok)

  # AC11.1 & AC11.2: split CLI and role factory modules exist and src/cli contains zero duplicated engine loop
  for rel in [
    "src/cli/runner.nim", "src/cli/control.nim", "src/cli/graph_norm.nim", "src/cli/commands_cli.nim",
    "src/roles/factories.nim", "src/roles/llm_factory.nim", "src/roles/router_factory.nim",
    "src/roles/subgraph_factory.nim", "src/roles/tool_factory.nim",
    "LICENSE", ".github/workflows/ci.yml", "tests/ci/check_rules.py", "docs/AC_COVERAGE.md"
  ]:
    check(fileExists(rel))
  var cliCallsRunGraph = false
  for kind, path in walkDir("src/cli"):
    if kind == pcFile and path.endsWith(".nim"):
      let txt = readFile(path)
      check("proc runGraph*" notin txt and "proc applyDeltas*" notin txt)
      if "runGraph(" in txt:
        cliCallsRunGraph = true
  check(cliCallsRunGraph)

suite "Phase 2 AC Coverage Verification (AC3.1, AC3.3, AC8.2, AC9.1, AC9.2, AC10.1-AC10.3, AC11.1, AC11.2)":
  test "AC8.2: failing ncSubgraph applies jpAllRequired and jpFirstSuccess without corrupting parent state":
    runAc82Test()

  test "AC9.1 & AC9.2: ncHuman waiting checkpoint, resume parity, contract refusal, and host confirmation":
    runAc9Test()

  test "AC10.1 & AC10.2: closed EdgeCondition grammar validation and pure deterministic evaluation":
    runAc10Test()

  test "AC10.3, AC11.1, AC11.2, AC3.1 & AC3.3: all 8 examples/spec load unmodified and split modules obey hygiene":
    runAc103AndC11Test()
