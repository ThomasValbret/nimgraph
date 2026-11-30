## Suite de tests hors-ligne de stress parallèle ncLlm/ncTool et durée de vie ORC (T8, R31, R35).
import std/[unittest, json, options, os, strutils]
import core/[ids, types, runtime]
import channels/channels
import llm/[types, mock, replay]
import tools/provider
import roles/roles
import roles_test_support

suite "Roles Stress & ORC Lifetime (T8, R31, R35)":
  test "T8/R35: parallel ncLlm + ncTool stress with MockLlmClient mmPattern, ReplayLlmClient rmByRequestKey & GC_fullCollect":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let ws = makeTempWorkspace("par_llm_tool_stress")
    defer: removeDir(ws)
    for tag in ["a", "b", "c", "d"]:
      writeFile(ws / ("file_" & tag & ".txt"), "content-" & tag)
    let tools = defaultToolProvider(ws)

    let parLlmToolGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_par_llm_tool",
      entryNode: NodeId("start"),
      maxSteps: 12,
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"stress"),
        SlotDecl(id: SlotId("la"), slotType: stString),
        SlotDecl(id: SlotId("lb"), slotType: stString),
        SlotDecl(id: SlotId("lc"), slotType: stString),
        SlotDecl(id: SlotId("ld"), slotType: stString),
        SlotDecl(id: SlotId("ta"), slotType: stJsonObject),
        SlotDecl(id: SlotId("tb"), slotType: stJsonObject),
        SlotDecl(id: SlotId("tc"), slotType: stJsonObject),
        SlotDecl(id: SlotId("td"), slotType: stJsonObject),
        SlotDecl(id: SlotId("merged"), slotType: stString)
      ],
      channels: @[
        ChannelDef(id: ChannelId("ch_bcast"), semantics: csBroadcast),
        ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect),
        ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier)
      ],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("llm_a"), category: ncLlm, factoryId: FactoryLlm, roleId: "architect",
                writes: @[SlotId("la")], config: %*{"promptTemplate": "KEY=A:{{prompt}}", "outputSlot": "la"}),
        NodeDef(id: NodeId("llm_b"), category: ncLlm, factoryId: FactoryLlm, roleId: "developer",
                writes: @[SlotId("lb")], config: %*{"promptTemplate": "KEY=B:{{prompt}}", "outputSlot": "lb"}),
        NodeDef(id: NodeId("llm_c"), category: ncLlm, factoryId: FactoryLlm, roleId: "reviewer",
                writes: @[SlotId("lc")], config: %*{"promptTemplate": "KEY=C:{{prompt}}", "outputSlot": "lc"}),
        NodeDef(id: NodeId("llm_d"), category: ncLlm, factoryId: FactoryLlm, roleId: "researcher",
                writes: @[SlotId("ld")], config: %*{"promptTemplate": "KEY=D:{{prompt}}", "outputSlot": "ld"}),
        NodeDef(id: NodeId("tool_a"), category: ncTool, factoryId: FactoryTool, roleId: "developer",
                toolName: "dev_file_read", writes: @[SlotId("ta")],
                config: %*{"toolArgs": {"path": "file_a.txt"}, "outputSlot": "ta"}),
        NodeDef(id: NodeId("tool_b"), category: ncTool, factoryId: FactoryTool, roleId: "developer",
                toolName: "dev_file_read", writes: @[SlotId("tb")],
                config: %*{"toolArgs": {"path": "file_b.txt"}, "outputSlot": "tb"}),
        NodeDef(id: NodeId("tool_c"), category: ncTool, factoryId: FactoryTool, roleId: "developer",
                toolName: "dev_file_read", writes: @[SlotId("tc")],
                config: %*{"toolArgs": {"path": "file_c.txt"}, "outputSlot": "tc"}),
        NodeDef(id: NodeId("tool_d"), category: ncTool, factoryId: FactoryTool, roleId: "developer",
                toolName: "dev_file_read", writes: @[SlotId("td")],
                config: %*{"toolArgs": {"path": "file_d.txt"}, "outputSlot": "td"}),
        NodeDef(id: NodeId("merge_all"), category: ncMerge, factoryId: FactoryMerge,
                reads: @[SlotId("la"), SlotId("lb"), SlotId("lc"), SlotId("ld"),
                         SlotId("ta"), SlotId("tb"), SlotId("tc"), SlotId("td")],
                writes: @[SlotId("merged")], config: %*{"outputSlot": "merged"}),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e_sa"), fromNode: NodeId("start"), toNode: NodeId("llm_a"), kind: mkControl, channelId: ChannelId("ch_bcast")),
        EdgeDef(id: EdgeId("e_sb"), fromNode: NodeId("start"), toNode: NodeId("llm_b"), kind: mkControl, channelId: ChannelId("ch_bcast")),
        EdgeDef(id: EdgeId("e_sc"), fromNode: NodeId("start"), toNode: NodeId("llm_c"), kind: mkControl, channelId: ChannelId("ch_bcast")),
        EdgeDef(id: EdgeId("e_sd"), fromNode: NodeId("start"), toNode: NodeId("llm_d"), kind: mkControl, channelId: ChannelId("ch_bcast")),
        EdgeDef(id: EdgeId("e_ta"), fromNode: NodeId("llm_a"), toNode: NodeId("tool_a"), kind: mkData, channelId: ChannelId("ch_dir")),
        EdgeDef(id: EdgeId("e_tb"), fromNode: NodeId("llm_b"), toNode: NodeId("tool_b"), kind: mkData, channelId: ChannelId("ch_dir")),
        EdgeDef(id: EdgeId("e_tc"), fromNode: NodeId("llm_c"), toNode: NodeId("tool_c"), kind: mkData, channelId: ChannelId("ch_dir")),
        EdgeDef(id: EdgeId("e_td"), fromNode: NodeId("llm_d"), toNode: NodeId("tool_d"), kind: mkData, channelId: ChannelId("ch_dir")),
        EdgeDef(id: EdgeId("e_ma"), fromNode: NodeId("tool_a"), toNode: NodeId("merge_all"), kind: mkData, channelId: ChannelId("ch_bar")),
        EdgeDef(id: EdgeId("e_mb"), fromNode: NodeId("tool_b"), toNode: NodeId("merge_all"), kind: mkData, channelId: ChannelId("ch_bar")),
        EdgeDef(id: EdgeId("e_mc"), fromNode: NodeId("tool_c"), toNode: NodeId("merge_all"), kind: mkData, channelId: ChannelId("ch_bar")),
        EdgeDef(id: EdgeId("e_md"), fromNode: NodeId("tool_d"), toNode: NodeId("merge_all"), kind: mkData, channelId: ChannelId("ch_bar")),
        EdgeDef(id: EdgeId("e_end"), fromNode: NodeId("merge_all"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_dir"))
      ]
    )

    var mockRules: seq[MockRule] = @[]
    for tag in ["A", "B", "C", "D"]:
      mockRules.add(MockRule(
        containsText: "KEY=" & tag,
        response: LlmResponse(
          model: "mock-model",
          content: "resp-" & tag,
          finishReason: "stop",
          toolCalls: @[LlmToolCall(
            id: "call_" & tag,
            name: "dev_file_read",
            arguments: %*{"nested": {"tag": tag, "nums": [1, 2, 3]}}
          )],
          usage: LlmUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15, estimatedCostEur: 0.001),
          rawMeta: %*{"metaTag": tag, "flags": [true, false]}
        )
      ))

    let mockCli = newMockLlmClient(MockLlmConfig(
      model: "mock-model",
      mode: mmPattern,
      rules: mockRules
    ))

    # Capture deterministic requestKeys sequentially for ReplayLlmClient (rmByRequestKey)
    type
      ReplayRecBox = ref object
        entries: seq[ReplayEntry]
    let recBox = ReplayRecBox(entries: @[])
    proc makeRecorderClient(inner: LlmClient, box: ReplayRecBox): LlmClient =
      let cli = inner
      let b = box
      result = LlmClient(
        kind: lpMock,
        model: "mock-model",
        generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
          let res = cli.generate(req)
          if res.ok:
            b.entries.add(ReplayEntry(
              requestKey: computeRequestKey(req, "mock-model"),
              model: "mock-model",
              response: res.response,
              chunks: @[]
            ))
          result = res
      )
    let recClient = makeRecorderClient(mockCli, recBox)
    let recDeps = RoleRuntimeDeps(llmClient: recClient, toolProvider: tools, roles: catRes.catalog.roles)
    let recRun = runGraph(parLlmToolGraph, buildNodeRegistry(recDeps, parLlmToolGraph), RunConfig(
      runId: RunId("rec-par"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(recRun.status == rsCompleted)
    check(recBox.entries.len == 4)

    # Stress MockLlmClient mmPattern + defaultToolProvider
    let mockDeps = RoleRuntimeDeps(llmClient: mockCli, toolProvider: tools, roles: catRes.catalog.roles)
    let mockReg = buildNodeRegistry(mockDeps, parLlmToolGraph)
    let mockSeq = runGraph(parLlmToolGraph, mockReg, RunConfig(
      runId: RunId("stress-mock"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(mockSeq.status == rsCompleted)
    let mockSeqStr = toCanonicalJsonString(traceToJson(mockSeq.trace))

    for attempt in 1 .. 30:
      GC_fullCollect()
      let concRes = runGraph(parLlmToolGraph, mockReg, RunConfig(
        runId: RunId("stress-mock"),
        executor: concurrentExecutor(4),
        channelRouter: some(newChannelRouter())
      ))
      check(concRes.status == rsCompleted)
      check(toCanonicalJsonString(traceToJson(concRes.trace)) == mockSeqStr)

    # Stress ReplayLlmClient rmByRequestKey + defaultToolProvider
    let repInit = newReplayLlmClient(
      ReplayTrace(schemaVersion: CurrentLlmSchemaVersion, entries: recBox.entries),
      rmByRequestKey,
      "mock-model"
    )
    check(repInit.ok)
    let repDeps = RoleRuntimeDeps(llmClient: repInit.client, toolProvider: tools, roles: catRes.catalog.roles)
    let repReg = buildNodeRegistry(repDeps, parLlmToolGraph)
    let repSeq = runGraph(parLlmToolGraph, repReg, RunConfig(
      runId: RunId("stress-replay"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(repSeq.status == rsCompleted)
    let repSeqStr = toCanonicalJsonString(traceToJson(repSeq.trace))

    for attempt in 1 .. 30:
      GC_fullCollect()
      let concRes = runGraph(parLlmToolGraph, repReg, RunConfig(
        runId: RunId("stress-replay"),
        executor: concurrentExecutor(4),
        channelRouter: some(newChannelRouter())
      ))
      check(concRes.status == rsCompleted)
      check(toCanonicalJsonString(traceToJson(concRes.trace)) == repSeqStr)

  test "R31/ORC: standalone make*Runner helper-proc lifetime survives stack exit and GC_fullCollect":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let ws = makeTempWorkspace("standalone_runners")
    defer: removeDir(ws)
    writeFile(ws / "standalone.txt", "standalone-file")
    let subG = makeSimpleLlmGraph("standalone_sub", "architect", "sub:{{prompt}}")

    let mainG = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_standalone",
      entryNode: NodeId("start"),
      maxSteps: 14,
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"go"),
        SlotDecl(id: SlotId("llm_ans"), slotType: stString),
        SlotDecl(id: SlotId("tool_res"), slotType: stJsonObject),
        SlotDecl(id: SlotId("sub_ans"), slotType: stString),
        SlotDecl(id: SlotId("merged"), slotType: stString)
      ],
      channels: @[
        ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect),
        ChannelDef(id: ChannelId("ch_bcast"), semantics: csBroadcast),
        ChannelDef(id: ChannelId("ch_bar"), semantics: csBarrier)
      ],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart, factoryId: "sa_start"),
        NodeDef(
          id: NodeId("gate"),
          category: ncRouter,
          factoryId: "sa_router",
          reads: @[SlotId("prompt")],
          config: %*{"routes": [{"whenSlot": "prompt", "equals": "go", "target": "llm_n"}]}
        ),
        NodeDef(
          id: NodeId("llm_n"),
          category: ncLlm,
          factoryId: "sa_llm",
          roleId: "developer",
          reads: @[SlotId("prompt")],
          writes: @[SlotId("llm_ans")],
          config: %*{"promptTemplate": "L:{{prompt}}", "outputSlot": "llm_ans"}
        ),
        NodeDef(
          id: NodeId("tool_n"),
          category: ncTool,
          factoryId: "sa_tool",
          roleId: "developer",
          toolName: "dev_file_read",
          writes: @[SlotId("tool_res")],
          config: %*{"toolArgs": {"path": "standalone.txt"}, "outputSlot": "tool_res"}
        ),
        NodeDef(
          id: NodeId("sub_n"),
          category: ncSubgraph,
          factoryId: "sa_sub",
          reads: @[SlotId("prompt")],
          writes: @[SlotId("sub_ans")],
          config: %*{"subgraphId": "sa_sub_g", "outputMap": {"sub_ans": "answer"}}
        ),
        NodeDef(
          id: NodeId("merge_n"),
          category: ncMerge,
          factoryId: "sa_merge",
          reads: @[SlotId("llm_ans"), SlotId("tool_res"), SlotId("sub_ans")],
          writes: @[SlotId("merged")],
          config: %*{"outputSlot": "merged"}
        ),
        NodeDef(id: NodeId("end"), category: ncEnd, factoryId: "sa_end")
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("gate"), kind: mkControl, channelId: ChannelId("ch_dir"), meta: %*{"k": "v1"}),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("gate"), toNode: NodeId("llm_n"), kind: mkControl, channelId: ChannelId("ch_dir"), meta: %*{"k": "v2"}),
        EdgeDef(id: EdgeId("e3"), fromNode: NodeId("llm_n"), toNode: NodeId("tool_n"), kind: mkData, channelId: ChannelId("ch_bcast"), meta: %*{"k": "v3"}),
        EdgeDef(id: EdgeId("e4"), fromNode: NodeId("llm_n"), toNode: NodeId("sub_n"), kind: mkData, channelId: ChannelId("ch_bcast"), meta: %*{"k": "v4"}),
        EdgeDef(id: EdgeId("e5"), fromNode: NodeId("tool_n"), toNode: NodeId("merge_n"), kind: mkData, channelId: ChannelId("ch_bar"), meta: %*{"k": "v5"}),
        EdgeDef(id: EdgeId("e6"), fromNode: NodeId("sub_n"), toNode: NodeId("merge_n"), kind: mkData, channelId: ChannelId("ch_bar"), meta: %*{"k": "v6"}),
        EdgeDef(id: EdgeId("e7"), fromNode: NodeId("merge_n"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch_dir"), meta: %*{"k": "v7"})
      ]
    )

    proc buildStandaloneInHelper(workDir: string, roles: seq[RoleSpec], subGraph, g: GraphDef): NodeRegistry =
      let localTools = defaultToolProvider(workDir)
      let localDeps = RoleRuntimeDeps(
        llmClient: newEchoMockClient("mock-model"),
        toolProvider: localTools,
        roles: roles,
        executor: concurrentExecutor(4),
        channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter(),
        subgraphs: @[("sa_sub_g", subGraph)]
      )
      result = @[
        ("sa_start", makeStartRunner(@[g.edges[0]])),
        ("sa_router", makeRouterRunner(@[g.edges[1]])),
        ("sa_llm", makeLlmRunner(localDeps, @[g.edges[2], g.edges[3]])),
        ("sa_tool", makeToolRunner(localDeps, @[g.edges[4]])),
        ("sa_sub", makeSubgraphRunner(localDeps, @[g.edges[5]])),
        ("sa_merge", makeMergeRunner(@[g.edges[6]])),
        ("sa_end", makeEndRunner())
      ]

    let saReg = buildStandaloneInHelper(ws, catRes.catalog.roles, subG, mainG)
    GC_fullCollect()
    let saSeq = runGraph(mainG, saReg, RunConfig(
      runId: RunId("sa-1"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(saSeq.status == rsCompleted)
    let mergedStr = saSeq.finalState.getSlot(SlotId("merged")).get().getStr()
    check("L:go" in mergedStr)
    check("standalone-file" in mergedStr)
    check("sub:go" in mergedStr)
    let saTraceStr = toCanonicalJsonString(traceToJson(saSeq.trace))

    for attempt in 1 .. 20:
      GC_fullCollect()
      let saConc = runGraph(mainG, saReg, RunConfig(
        runId: RunId("sa-1"),
        executor: concurrentExecutor(4),
        channelRouter: some(newChannelRouter())
      ))
      check(saConc.status == rsCompleted)
      check(toCanonicalJsonString(traceToJson(saConc.trace)) == saTraceStr)
