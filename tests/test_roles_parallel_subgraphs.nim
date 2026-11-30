## Suite de tests hors-ligne d'équivalence séquentielle/concurrente et sous-graphes parallèles (T8, D3, R11, R28, R35).
import std/[unittest, json, options]
import core/[ids, types, runtime]
import channels/channels
import llm/mock
import tools/provider
import roles/roles
import roles_test_support

suite "Roles Parallel Subgraphs & Equivalence (T8, D3, R11, R28, R35)":
  test "T8/R28/R35: concurrent vs sequential equivalence and replayTrace":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let g = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_conc_roles",
      entryNode: NodeId("start"),
      maxSteps: 10,
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"audit"),
        SlotDecl(id: SlotId("out_a"), slotType: stString),
        SlotDecl(id: SlotId("out_b"), slotType: stString),
        SlotDecl(id: SlotId("merged"), slotType: stString)
      ],
      channels: @[
        ChannelDef(id: ChannelId("ch_bcast"), semantics: csBroadcast),
        ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier),
        ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect)
      ],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("a"), category: ncLlm, factoryId: FactoryLlm, roleId: "architect",
                writes: @[SlotId("out_a")], config: %*{"promptTemplate": "A:{{prompt}}", "outputSlot": "out_a"}),
        NodeDef(id: NodeId("b"), category: ncLlm, factoryId: FactoryLlm, roleId: "reviewer",
                writes: @[SlotId("out_b")], config: %*{"promptTemplate": "B:{{prompt}}", "outputSlot": "out_b"}),
        NodeDef(id: NodeId("m"), category: ncMerge, factoryId: FactoryMerge,
                reads: @[SlotId("out_a"), SlotId("out_b")], writes: @[SlotId("merged")],
                config: %*{"outputSlot": "merged"}),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("a"), kind: mkControl, channelId: ChannelId("ch_bcast")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("b"), kind: mkControl, channelId: ChannelId("ch_bcast")),
        EdgeDef(id: EdgeId("e3"), fromNode: NodeId("a"), toNode: NodeId("m"), kind: mkData, channelId: ChannelId("ch_bar")),
        EdgeDef(id: EdgeId("e4"), fromNode: NodeId("b"), toNode: NodeId("m"), kind: mkData, channelId: ChannelId("ch_bar")),
        EdgeDef(id: EdgeId("e5"), fromNode: NodeId("m"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_dir"))
      ]
    )
    let deps = RoleRuntimeDeps(
      llmClient: newEchoMockClient("mock-model"),
      toolProvider: newToolProvider(),
      roles: catRes.catalog.roles
    )
    let reg = buildNodeRegistry(deps, g)
    let seqRes = runGraph(g, reg, RunConfig(
      runId: RunId("det-1"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    let concRes = runGraph(g, reg, RunConfig(
      runId: RunId("det-1"),
      executor: concurrentExecutor(4),
      channelRouter: some(newChannelRouter())
    ))
    check(seqRes.status == rsCompleted)
    check(concRes.status == rsCompleted)
    check(toCanonicalJsonString(traceToJson(seqRes.trace)) == toCanonicalJsonString(traceToJson(concRes.trace)))

    let rep = replayTrace(seqRes.trace, g.slots)
    check(rep.ok)
    check(rep.finalState.getSlot(SlotId("merged")).get().getStr() == """{"out_a":"A:audit","out_b":"B:audit"}""")

  test "T8/D3/R11: parallel ncSubgraph via subgraphId stress & deterministic TraceFile equivalence":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let childG = makeSimpleLlmGraph("par_child", "architect", "sub:{{prompt}}")
    let parGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_par_subgraphs",
      entryNode: NodeId("start"),
      maxSteps: 12,
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"parallel"),
        SlotDecl(id: SlotId("sub_out_a"), slotType: stString),
        SlotDecl(id: SlotId("sub_out_b"), slotType: stString),
        SlotDecl(id: SlotId("merged"), slotType: stString)
      ],
      channels: @[
        ChannelDef(id: ChannelId("ch_bcast"), semantics: csBroadcast),
        ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier),
        ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect)
      ],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("sub_a"),
          category: ncSubgraph,
          factoryId: FactorySubgraph,
          reads: @[SlotId("prompt")],
          writes: @[SlotId("sub_out_a")],
          config: %*{
            "subgraphId": "par_child",
            "outputMap": {"sub_out_a": "answer"}
          }
        ),
        NodeDef(
          id: NodeId("sub_b"),
          category: ncSubgraph,
          factoryId: FactorySubgraph,
          reads: @[SlotId("prompt")],
          writes: @[SlotId("sub_out_b")],
          config: %*{
            "subgraphId": "par_child",
            "outputMap": {"sub_out_b": "answer"}
          }
        ),
        NodeDef(
          id: NodeId("m"),
          category: ncMerge,
          factoryId: FactoryMerge,
          reads: @[SlotId("sub_out_a"), SlotId("sub_out_b")],
          writes: @[SlotId("merged")],
          config: %*{"outputSlot": "merged"}
        ),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("sub_a"), kind: mkControl, channelId: ChannelId("ch_bcast")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("sub_b"), kind: mkControl, channelId: ChannelId("ch_bcast")),
        EdgeDef(id: EdgeId("e3"), fromNode: NodeId("sub_a"), toNode: NodeId("m"), kind: mkData, channelId: ChannelId("ch_bar")),
        EdgeDef(id: EdgeId("e4"), fromNode: NodeId("sub_b"), toNode: NodeId("m"), kind: mkData, channelId: ChannelId("ch_bar")),
        EdgeDef(id: EdgeId("e5"), fromNode: NodeId("m"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_dir"))
      ]
    )
    let deps = RoleRuntimeDeps(
      llmClient: newEchoMockClient("mock-model"),
      toolProvider: newToolProvider(),
      roles: catRes.catalog.roles,
      executor: concurrentExecutor(4),
      channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter(),
      subgraphs: @[("par_child", childG)]
    )
    let reg = buildNodeRegistry(deps, parGraph)
    let seqRes = runGraph(parGraph, reg, RunConfig(
      runId: RunId("par-sub-1"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(seqRes.status == rsCompleted)
    check(seqRes.finalState.getSlot(SlotId("merged")).get().getStr() == """{"sub_out_a":"sub:parallel","sub_out_b":"sub:parallel"}""")
    let seqTraceStr = toCanonicalJsonString(traceToJson(seqRes.trace))

    for attempt in 1 .. 50:
      let concRes = runGraph(parGraph, reg, RunConfig(
        runId: RunId("par-sub-1"),
        executor: concurrentExecutor(4),
        channelRouter: some(newChannelRouter())
      ))
      check(concRes.status == rsCompleted)
      check(toCanonicalJsonString(traceToJson(concRes.trace)) == seqTraceStr)
