## Suite de tests hors-ligne des sous-graphes parallèles imbriqués à 2 et 3 niveaux (T8, D3, R11).
import std/[unittest, json, options, os, strutils]
import core/[ids, types, runtime]
import channels/channels
import llm/[types, mock]
import tools/provider
import roles/roles
import roles_test_support

suite "Roles Nested Parallel Subgraphs (T8, D3, R11)":
  test "T8/D3/R11: 2-level and 3-level nested parallel ncSubgraph with MockLlmClient mmPattern, ncTool, EdgeDef.meta & GC_fullCollect":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let ws = makeTempWorkspace("nested_par_sub")
    defer: removeDir(ws)
    writeFile(ws / "leaf_note.txt", "nested-ok")
    let tools = defaultToolProvider(ws)

    let patternClient = newMockLlmClient(MockLlmConfig(
      model: "mock-model",
      mode: mmPattern,
      rules: @[
        MockRule(
          containsText: "TAG=ALPHA",
          response: LlmResponse(
            model: "mock-model",
            content: "alpha-reply",
            finishReason: "stop",
            toolCalls: @[LlmToolCall(
              id: "tc_alpha",
              name: "dev_file_read",
              arguments: %*{"path": "leaf_note.txt", "nested": {"arr": [1, 2], "flag": true}}
            )],
            usage: LlmUsage(inputTokens: 12, outputTokens: 6, totalTokens: 18, estimatedCostEur: 0.001),
            rawMeta: %*{"trace": {"tag": "alpha", "items": ["x", "y"]}}
          )
        )
      ],
      defaultResponse: LlmResponse(
        model: "mock-model",
        content: "default-reply",
        finishReason: "stop",
        toolCalls: @[LlmToolCall(
          id: "tc_def",
          name: "dev_file_read",
          arguments: %*{"path": "leaf_note.txt", "nested": {"arr": [3], "flag": false}}
        )],
        usage: LlmUsage(inputTokens: 8, outputTokens: 4, totalTokens: 12, estimatedCostEur: 0.001),
        rawMeta: %*{"trace": {"tag": "default"}}
      )
    ))

    let leafGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "leaf_g",
      entryNode: NodeId("start"),
      maxSteps: 12,
      meta: %*{"level": 2, "tags": ["leaf", "parallel"]},
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"TAG=ALPHA"),
        SlotDecl(id: SlotId("nested_cfg"), slotType: stJsonObject, defaultValue: %*{"k": [1, 2], "v": {"inner": "ok"}}),
        SlotDecl(id: SlotId("llm_out"), slotType: stString),
        SlotDecl(id: SlotId("tool_out"), slotType: stJsonObject),
        SlotDecl(id: SlotId("leaf_ans"), slotType: stString)
      ],
      channels: @[
        ChannelDef(id: ChannelId("ch"), semantics: csDirect, meta: %*{"qos": {"ordered": true}})
      ],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("leaf_llm"),
          category: ncLlm,
          factoryId: FactoryLlm,
          roleId: "developer",
          reads: @[SlotId("prompt"), SlotId("nested_cfg")],
          writes: @[SlotId("llm_out")],
          config: %*{"promptTemplate": "{{prompt}}|{{slot:nested_cfg}}", "outputSlot": "llm_out"}
        ),
        NodeDef(
          id: NodeId("leaf_tool"),
          category: ncTool,
          factoryId: FactoryTool,
          roleId: "developer",
          toolName: "dev_file_read",
          writes: @[SlotId("tool_out")],
          config: %*{"toolArgs": {"path": "leaf_note.txt"}, "outputSlot": "tool_out"}
        ),
        NodeDef(
          id: NodeId("leaf_merge"),
          category: ncMerge,
          factoryId: FactoryMerge,
          reads: @[SlotId("llm_out"), SlotId("tool_out")],
          writes: @[SlotId("leaf_ans")],
          config: %*{"outputSlot": "leaf_ans", "mergeMode": "object"}
        ),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("le1"), fromNode: NodeId("start"), toNode: NodeId("leaf_llm"),
                kind: mkControl, channelId: ChannelId("ch"), meta: %*{"stage": "llm", "arr": [1, 2]}),
        EdgeDef(id: EdgeId("le2"), fromNode: NodeId("leaf_llm"), toNode: NodeId("leaf_tool"),
                kind: mkData, channelId: ChannelId("ch"), meta: %*{"stage": "tool", "nested": {"x": 1}}),
        EdgeDef(id: EdgeId("le3"), fromNode: NodeId("leaf_tool"), toNode: NodeId("leaf_merge"),
                kind: mkData, channelId: ChannelId("ch"), meta: %*{"stage": "merge"}),
        EdgeDef(id: EdgeId("le4"), fromNode: NodeId("leaf_merge"), toNode: NodeId("end"),
                kind: mkControl, channelId: ChannelId("ch"), meta: %*{"stage": "end"})
      ]
    )

    proc makeBranchParent(id: string, childSubId: string, maxSteps: int): GraphDef =
      result = GraphDef(
        schemaVersion: CurrentSchemaVersion,
        id: id,
        entryNode: NodeId("start"),
        maxSteps: maxSteps,
        slots: @[
          SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"TAG=ALPHA"),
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
          NodeDef(
            id: NodeId("sub_a"),
            category: ncSubgraph,
            factoryId: FactorySubgraph,
            reads: @[SlotId("prompt")],
            writes: @[SlotId("out_a")],
            config: %*{"subgraphId": childSubId, "outputMap": {"out_a": "leaf_ans"}, "metaCfg": {"branch": "a"}}
          ),
          NodeDef(
            id: NodeId("sub_b"),
            category: ncSubgraph,
            factoryId: FactorySubgraph,
            reads: @[SlotId("prompt")],
            writes: @[SlotId("out_b")],
            config: %*{"subgraphId": childSubId, "outputMap": {"out_b": "leaf_ans"}, "metaCfg": {"branch": "b"}}
          ),
          NodeDef(
            id: NodeId("m"),
            category: ncMerge,
            factoryId: FactoryMerge,
            reads: @[SlotId("out_a"), SlotId("out_b")],
            writes: @[SlotId("merged")],
            config: %*{"outputSlot": "merged"}
          ),
          NodeDef(id: NodeId("end"), category: ncEnd)
        ],
        edges: @[
          EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("sub_a"),
                  kind: mkControl, channelId: ChannelId("ch_bcast"), meta: %*{"fanout": 1}),
          EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("sub_b"),
                  kind: mkControl, channelId: ChannelId("ch_bcast"), meta: %*{"fanout": 2}),
          EdgeDef(id: EdgeId("e3"), fromNode: NodeId("sub_a"), toNode: NodeId("m"),
                  kind: mkData, channelId: ChannelId("ch_bar"), meta: %*{"join": "a"}),
          EdgeDef(id: EdgeId("e4"), fromNode: NodeId("sub_b"), toNode: NodeId("m"),
                  kind: mkData, channelId: ChannelId("ch_bar"), meta: %*{"join": "b"}),
          EdgeDef(id: EdgeId("e5"), fromNode: NodeId("m"), toNode: NodeId("end"),
                  kind: mkControl, channelId: ChannelId("ch_dir"))
        ]
      )

    var midGraph = makeBranchParent("mid_g", "leaf_g", 16)
    midGraph.slots[1] = SlotDecl(id: SlotId("out_a"), slotType: stString)
    midGraph.slots[2] = SlotDecl(id: SlotId("out_b"), slotType: stString)
    midGraph.slots.add(SlotDecl(id: SlotId("leaf_ans"), slotType: stString))
    midGraph.nodes[3].writes = @[SlotId("leaf_ans")]
    midGraph.nodes[3].config = %*{"outputSlot": "leaf_ans"}

    let lvl0Graph = makeBranchParent("lvl0_g", "mid_g", 20)
    var lvl0_3Graph = makeBranchParent("lvl0_3_g", "lvl1_g", 24)
    var lvl1Graph = makeBranchParent("lvl1_g", "mid_g", 20)
    lvl1Graph.slots.add(SlotDecl(id: SlotId("leaf_ans"), slotType: stString))
    lvl1Graph.nodes[3].writes = @[SlotId("leaf_ans")]
    lvl1Graph.nodes[3].config = %*{"outputSlot": "leaf_ans"}

    var emptyVerLeaf = leafGraph
    emptyVerLeaf.schemaVersion = ""

    let deps = RoleRuntimeDeps(
      llmClient: patternClient,
      toolProvider: tools,
      roles: catRes.catalog.roles,
      executor: concurrentExecutor(4),
      channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter(),
      subgraphs: @[
        ("leaf_g", leafGraph),
        ("mid_g", midGraph),
        ("lvl1_g", lvl1Graph),
        ("empty_ver_g", emptyVerLeaf)
      ],
      maxSubgraphDepth: 6
    )

    # 2-level nested parallel ncSubgraph: lvl0 -> 2 parallel mid -> 2 parallel leaf
    let reg2 = buildNodeRegistry(deps, lvl0Graph)
    let seqRes2 = runGraph(lvl0Graph, reg2, RunConfig(
      runId: RunId("nested-2lvl"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(seqRes2.status == rsCompleted)
    let seqTrace2 = toCanonicalJsonString(traceToJson(seqRes2.trace))
    check("nested-ok" in seqRes2.finalState.getSlot(SlotId("merged")).get().getStr())
    check("alpha-reply" in seqRes2.finalState.getSlot(SlotId("merged")).get().getStr())

    for attempt in 1 .. 35:
      GC_fullCollect()
      let concRes2 = runGraph(lvl0Graph, reg2, RunConfig(
        runId: RunId("nested-2lvl"),
        executor: concurrentExecutor(4),
        channelRouter: some(newChannelRouter())
      ))
      check(concRes2.status == rsCompleted)
      check(toCanonicalJsonString(traceToJson(concRes2.trace)) == seqTrace2)

    # 3-level nested parallel ncSubgraph: lvl0_3 -> 2 parallel lvl1 -> 2 parallel mid -> 2 parallel leaf
    let reg3 = buildNodeRegistry(deps, lvl0_3Graph)
    let seqRes3 = runGraph(lvl0_3Graph, reg3, RunConfig(
      runId: RunId("nested-3lvl"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(seqRes3.status == rsCompleted)
    let seqTrace3 = toCanonicalJsonString(traceToJson(seqRes3.trace))

    for attempt in 1 .. 30:
      GC_fullCollect()
      let concRes3 = runGraph(lvl0_3Graph, reg3, RunConfig(
        runId: RunId("nested-3lvl"),
        executor: concurrentExecutor(4),
        channelRouter: some(newChannelRouter())
      ))
      check(concRes3.status == rsCompleted)
      check(toCanonicalJsonString(traceToJson(concRes3.trace)) == seqTrace3)

    # Empty schemaVersion in registered subgraph still fails closed under V1
    let badSubVerG = makeBranchParent("bad_sub_ver", "empty_ver_g", 12)
    let badSubVerRes = runGraph(badSubVerG, buildNodeRegistry(deps, badSubVerG), RunConfig(
      channelRouter: some(newChannelRouter())
    ))
    check(badSubVerRes.status == rsFailed)
    check(badSubVerRes.error.isSome)
    check(badSubVerRes.error.get().kind == ekVersion)
