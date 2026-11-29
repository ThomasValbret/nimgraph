## Suite de tests hors-ligne des fabriques ncRouter, ncMerge et ncSubgraph (D6, R12, SPEC 5.4, SPEC 9).
import std/[unittest, json, options]
import core/[ids, types, graph, runtime]
import channels/channels
import llm/mock
import tools/provider
import roles/roles
import roles_test_support

suite "Roles Factories Router, Merge & Subgraph (D6, SPEC 5.4, SPEC 9)":
  test "ncRouter & ncMerge: predicates, silent InfoEvent policy, and deterministic canonical merge":
    let deps = RoleRuntimeDeps(llmClient: newEchoMockClient(), toolProvider: newToolProvider())
    let g = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_router_merge",
      entryNode: NodeId("start"),
      maxSteps: 10,
      slots: @[
        SlotDecl(id: SlotId("score"), slotType: stInt, defaultValue: %85),
        SlotDecl(id: SlotId("b1"), slotType: stString, defaultValue: %"alpha"),
        SlotDecl(id: SlotId("b2"), slotType: stString, defaultValue: %"beta"),
        SlotDecl(id: SlotId("merged_str"), slotType: stString),
        SlotDecl(id: SlotId("merged_obj"), slotType: stJsonObject)
      ],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("gate"),
          category: ncRouter,
          factoryId: FactoryRouter,
          reads: @[SlotId("score")],
          config: %*{
            "routes": [
              {"whenSlot": "score", "gte": 90, "target": "merge_obj_node"},
              {"whenSlot": "score", "gte": 80, "lt": 90, "target": "merge_str_node"}
            ]
          }
        ),
        NodeDef(
          id: NodeId("merge_str_node"),
          category: ncMerge,
          factoryId: FactoryMerge,
          reads: @[SlotId("b2"), SlotId("b1")],
          writes: @[SlotId("merged_str")],
          config: %*{"outputSlot": "merged_str", "mergeMode": "object"}
        ),
        NodeDef(
          id: NodeId("merge_obj_node"),
          category: ncMerge,
          factoryId: FactoryMerge,
          reads: @[SlotId("b1"), SlotId("b2")],
          writes: @[SlotId("merged_obj")],
          config: %*{"outputSlot": "merged_obj", "mergeMode": "object"}
        ),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("gate"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("gate"), toNode: NodeId("merge_str_node"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e3"), fromNode: NodeId("gate"), toNode: NodeId("merge_obj_node"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e4"), fromNode: NodeId("merge_str_node"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e5"), fromNode: NodeId("merge_obj_node"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch"))
      ]
    )
    let reg = buildNodeRegistry(deps, g)
    let res = runGraph(g, reg, RunConfig(channelRouter: some(newChannelRouter())))
    check(res.status == rsCompleted)
    check(res.trace.infoEvents.len == 0)
    check(res.finalState.getSlot(SlotId("merged_str")).get().getStr() == """{"b1":"alpha","b2":"beta"}""")

    let resHigh = runGraph(g, reg, RunConfig(
      channelRouter: some(newChannelRouter()),
      initialValues: @[(slotId: SlotId("score"), value: %95)]
    ))
    check(resHigh.status == rsCompleted)
    check(resHigh.finalState.getSlot(SlotId("merged_obj")).get() == %*{"b1": "alpha", "b2": "beta"})

    # Unmatched router fails closed
    let noMatch = runGraph(g, reg, RunConfig(
      channelRouter: some(newChannelRouter()),
      initialValues: @[(slotId: SlotId("score"), value: %10)]
    ))
    check(noMatch.status == rsFailed)
    check(noMatch.error.get().code == "errNoMatchingRoute")

    # Malformed route rule (e.g. non-string whenInboxKind) fails closed (D6)
    var badRuleG = g
    badRuleG.nodes[1].config = %*{
      "routes": [
        {"whenInboxKind": 123, "target": "merge_str_node"}
      ],
      "defaultTarget": "merge_obj_node"
    }
    let badRuleRes = runGraph(badRuleG, buildNodeRegistry(deps, badRuleG), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(badRuleRes.status == rsFailed)
    check(badRuleRes.error.isSome)
    check(badRuleRes.error.get().kind == ekValidation)
    check(badRuleRes.error.get().code == "errInvalidRouteRule")

    var noCondRuleG = g
    noCondRuleG.nodes[1].config = %*{
      "routes": [{"target": "merge_str_node"}]
    }
    let noCondRes = runGraph(noCondRuleG, buildNodeRegistry(deps, noCondRuleG), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(noCondRes.status == rsFailed)
    check(noCondRes.error.get().code == "errInvalidRouteRule")

    # Unknown or non-string mergeMode fails closed (D6), while "" defaults to object
    var badMergeG = g
    badMergeG.nodes[2].config = %*{"outputSlot": "merged_str", "mergeMode": "invalid_typo_mode"}
    let badMergeRes = runGraph(badMergeG, buildNodeRegistry(deps, badMergeG), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(badMergeRes.status == rsFailed)
    check(badMergeRes.error.isSome)
    check(badMergeRes.error.get().kind == ekValidation)
    check(badMergeRes.error.get().code == "errInvalidMergeMode")

    var nonStrMergeG = g
    nonStrMergeG.nodes[2].config = %*{"outputSlot": "merged_str", "mergeMode": 42}
    let nonStrMergeRes = runGraph(nonStrMergeG, buildNodeRegistry(deps, nonStrMergeG), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(nonStrMergeRes.status == rsFailed)
    check(nonStrMergeRes.error.get().code == "errInvalidMergeMode")

    var emptyMergeG = g
    emptyMergeG.nodes[2].config = %*{"outputSlot": "merged_str", "mergeMode": ""}
    let emptyMergeRes = runGraph(emptyMergeG, buildNodeRegistry(deps, emptyMergeG), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(emptyMergeRes.status == rsCompleted)
    check(emptyMergeRes.finalState.getSlot(SlotId("merged_str")).get().getStr() == """{"b1":"alpha","b2":"beta"}""")

    # iterationSlot + approvedSlot without maxIterations > 0 fails closed
    var badLoopG = makeSimpleLlmGraph("g_bad_loop", "", "{{prompt}}")
    badLoopG.slots.add(SlotDecl(id: SlotId("iter"), slotType: stInt, defaultValue: %0))
    badLoopG.slots.add(SlotDecl(id: SlotId("ok_flag"), slotType: stBool, defaultValue: %false))
    badLoopG.nodes[1].writes.add(SlotId("iter"))
    badLoopG.nodes[1].writes.add(SlotId("ok_flag"))
    badLoopG.nodes[1].config = %*{
      "promptTemplate": "{{prompt}}",
      "outputSlot": "answer",
      "iterationSlot": "iter",
      "approvedSlot": "ok_flag"
    }
    let badLoopRes = runGraph(badLoopG, buildNodeRegistry(deps, badLoopG))
    check(badLoopRes.status == rsFailed)
    check(badLoopRes.error.get().code == "errInvalidLoopConfig")

  test "D6: ncRouter validates all rules upfront even when earlier rule matches":
    let deps = RoleRuntimeDeps(llmClient: newEchoMockClient(), toolProvider: newToolProvider())
    let g = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_router_shadowed_bad",
      entryNode: NodeId("start"),
      maxSteps: 6,
      slots: @[SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"hello")],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("gate"),
          category: ncRouter,
          factoryId: FactoryRouter,
          reads: @[SlotId("prompt")],
          config: %*{
            "routes": [
              {"whenSlot": "prompt", "equals": "hello", "target": "end"},
              {"whenInboxKind": 123, "target": "end"}
            ]
          }
        ),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("gate"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("gate"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch"))
      ]
    )
    let res = runGraph(g, buildNodeRegistry(deps, g), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(res.status == rsFailed)
    check(res.error.isSome)
    check(res.error.get().kind == ekValidation)
    check(res.error.get().code == "errInvalidRouteRule")

  test "ncSubgraph: slot isolation, InfoEvent forwarding, error bubbling, bad schema & depth limit":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let childGraph = makeSimpleLlmGraph("child_g", "architect", "sub:{{prompt}}")
    let deps = RoleRuntimeDeps(
      llmClient: newEchoMockClient("mock-model"),
      toolProvider: newToolProvider(),
      roles: catRes.catalog.roles,
      channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter(),
      subgraphs: @[("child_ok", childGraph)],
      maxSubgraphDepth: 2
    )

    let parentGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "parent_g",
      entryNode: NodeId("start"),
      maxSteps: 10,
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"world"),
        SlotDecl(id: SlotId("sub_out"), slotType: stString)
      ],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("sub_node"),
          category: ncSubgraph,
          factoryId: FactorySubgraph,
          reads: @[SlotId("prompt")],
          writes: @[SlotId("sub_out")],
          config: %*{
            "subgraphId": "child_ok",
            "outputMap": {"sub_out": "answer"}
          }
        ),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("sub_node"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("sub_node"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch"))
      ]
    )
    let run1 = runGraph(parentGraph, buildNodeRegistry(deps, parentGraph), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(run1.status == rsCompleted)
    check(run1.finalState.getSlot(SlotId("sub_out")).get().getStr() == "sub:world")
    check(run1.trace.infoEvents.len == 2)
    check(run1.trace.infoEvents[0].seq < run1.trace.infoEvents[1].seq)

    # Child failure propagates to parent mkError edge (D6, SPEC 9)
    let failingChild = makeSimpleLlmGraph("child_fail", "missing_role_id", "{{prompt}}")
    let errParent = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "parent_err",
      entryNode: NodeId("start"),
      maxSteps: 10,
      slots: @[SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"x")],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("sub_node"),
          category: ncSubgraph,
          factoryId: FactorySubgraph,
          config: %*{"subgraph": graphToJson(failingChild)}
        ),
        NodeDef(id: NodeId("end"), category: ncEnd),
        NodeDef(id: NodeId("err_end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("sub_node"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("sub_node"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e3"), fromNode: NodeId("sub_node"), toNode: NodeId("err_end"), kind: mkError, channelId: ChannelId("ch"), isErrorEdge: true)
      ]
    )
    let errRun = runGraph(errParent, buildNodeRegistry(deps, errParent), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(errRun.status == rsCompleted)
    var routedSubErr = false
    for ev in errRun.trace.infoEvents:
      if ev.kind == "error" and ev.meta["code"].getStr() == "errUnknownRole":
        routedSubErr = true
    check(routedSubErr)

    # Bad schemaVersion in inline subgraph fails closed
    var badVerParent = parentGraph
    badVerParent.nodes[1].config = %*{
      "subgraph": {"schemaVersion": "9.9", "id": "bad", "nodes": [], "edges": [], "channels": []}
    }
    let badVerRun = runGraph(badVerParent, buildNodeRegistry(deps, badVerParent))
    check(badVerRun.status == rsFailed)
    check(badVerRun.error.get().kind == ekVersion)

    # Recursion depth limit fails closed
    var deepDeps = deps
    deepDeps.subgraphDepth = 2
    let deepRun = runGraph(parentGraph, buildNodeRegistry(deepDeps, parentGraph))
    check(deepRun.status == rsFailed)
    check(deepRun.error.get().code == "errSubgraphDepthExceeded")
