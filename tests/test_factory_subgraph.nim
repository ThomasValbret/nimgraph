## Suite de tests dédiée pour la fabrique ncSubgraph (C11.2, C4, C5, C8, SPEC 9).
import std/[unittest, json, options, strutils]
import core/[ids, types, state, accounting, runtime]
import channels/channels
import llm/mock
import tools/provider
import roles/factories

proc makeChildGraph(): GraphDef =
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "child_sub_g",
    name: "Child Subgraph",
    entryNode: NodeId("c_start"),
    maxSteps: 10,
    conflictPolicy: cpFailClosed,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %""),
      SlotDecl(id: SlotId("c_mid"), slotType: stString),
      SlotDecl(id: SlotId("c_out"), slotType: stString),
      SlotDecl(id: SlotId("secret_child"), slotType: stString, defaultValue: %"hidden")
    ],
    channels: @[ChannelDef(id: ChannelId("c_ch"), semantics: csDirect)],
    nodes: @[
      NodeDef(id: NodeId("c_start"), category: ncStart),
      NodeDef(id: NodeId("c_llm1"), category: ncLlm, factoryId: FactoryLlm, roleId: "r1",
        config: %*{"promptTemplate": "step1:{{prompt}}", "outputSlot": "c_mid"}),
      NodeDef(id: NodeId("c_llm2"), category: ncLlm, factoryId: FactoryLlm, roleId: "r1",
        config: %*{"promptTemplate": "step2:{{slot:c_mid}}", "outputSlot": "c_out"}),
      NodeDef(id: NodeId("c_end"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("ce1"), fromNode: NodeId("c_start"), toNode: NodeId("c_llm1"), kind: mkControl, channelId: ChannelId("c_ch")),
      EdgeDef(id: EdgeId("ce2"), fromNode: NodeId("c_llm1"), toNode: NodeId("c_llm2"), kind: mkData, channelId: ChannelId("c_ch")),
      EdgeDef(id: EdgeId("ce3"), fromNode: NodeId("c_llm2"), toNode: NodeId("c_end"), kind: mkControl, channelId: ChannelId("c_ch"))
    ]
  )

proc mkParentState(): State =
  let res = newState(@[
    SlotDecl(id: SlotId("parent_in"), slotType: stString, defaultValue: %"hello_sub"),
    SlotDecl(id: SlotId("parent_out"), slotType: stString),
    SlotDecl(id: SlotId("parent_guard"), slotType: stString, defaultValue: %"untouched")
  ])
  doAssert res.err.isNone
  result = res.state

proc mkSubDeps(maxDepth: int = 4, depth: int = 0): RoleRuntimeDeps =
  let role = RoleSpec(
    schemaVersion: CurrentSchemaVersion, id: "r1", name: "r1",
    interlocutorId: InterlocutorId("r1"), systemPrompt: "be concise",
    model: "mock-model", maxTokens: 64
  )
  result = RoleRuntimeDeps(
    llmClient: newEchoMockClient("mock-model"),
    toolProvider: newToolProvider(),
    roles: @[role],
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter(),
    subgraphs: @[("child_sub_g", makeChildGraph())],
    maxSubgraphDepth: maxDepth,
    subgraphDepth: depth
  )

suite "Factory Subgraph (C11.2)":
  test "Slot isolation (inputMap/outputMap) and maxSubgraphDepth enforcement":
    let edge = EdgeDef(id: EdgeId("pe1"), fromNode: NodeId("sub"), toNode: NodeId("end"),
      kind: mkData, channelId: ChannelId("p_ch"))
    let subNode = NodeDef(
      id: NodeId("sub"), category: ncSubgraph, factoryId: FactorySubgraph,
      writes: @[SlotId("parent_out")],
      config: %*{
        "subgraphId": "child_sub_g",
        "inputMap": {"prompt": "parent_in"},
        "outputMap": {"parent_out": "c_out"},
        "outputSlot": "parent_out"
      }
    )

    let runner = makeSubgraphRunner(mkSubDeps(4), @[edge])
    let okRes = runner.run(NodeContext(
      runId: RunId("rs1"), step: 1, node: subNode, stateSnapshot: mkParentState()
    ))
    check(okRes.err.isNone and okRes.outbound.len == 1)
    check(okRes.deltas.len == 1 and okRes.deltas[0].slotId == SlotId("parent_out"))
    check(not okRes.deltas[0].value.getStr().contains("hidden"))

    let depthRunner = makeSubgraphRunner(mkSubDeps(1, 1), @[edge])
    let depthErr = depthRunner.run(NodeContext(
      runId: RunId("rs1"), step: 1, node: subNode, stateSnapshot: mkParentState()
    ))
    check(depthErr.err.isSome and depthErr.err.get().code == "errSubgraphDepthExceeded")

  test "Nested AccountingScope budget enforcement and mid-subgraph checkpoint/resume (AC8.3, C4)":
    let subNode = NodeDef(
      id: NodeId("sub"), category: ncSubgraph, factoryId: FactorySubgraph,
      writes: @[SlotId("parent_out")],
      config: %*{
        "subgraphId": "child_sub_g",
        "inputMap": {"prompt": "parent_in"},
        "outputMap": {"parent_out": "c_out"},
        "outputSlot": "parent_out"
      }
    )
    let runner = makeSubgraphRunner(mkSubDeps(4), @[])

    # Budget overrun blocked when allowBudgetOverrun is false
    let tightLedger = newMemoryAccountingLedger(some(10'i64))
    let budgetFail = runner.run(NodeContext(
      runId: RunId("rs2"), step: 1, node: subNode, stateSnapshot: mkParentState(),
      accountingScope: AccountingScope(runId: RunId("rs2"), subgraphId: none(string)),
      accounting: tightLedger.asSink()
    ))
    check(budgetFail.err.isSome and budgetFail.err.get().kind == ekBudget)

    # Interrupt mid-subgraph and resume to match continuous output
    let fullRes = runner.run(NodeContext(
      runId: RunId("rs3"), step: 1, node: subNode, stateSnapshot: mkParentState()
    ))
    check(fullRes.err.isNone)

    let intRes = runner.run(NodeContext(
      runId: RunId("rs3"), step: 1, node: subNode, stateSnapshot: mkParentState(),
      interruptAt: "post_barrier:c_llm1"
    ))
    check(intRes.subgraphInterrupted and intRes.subgraphCheckpoint.isSome)

    let resOut = runner.run(NodeContext(
      runId: RunId("rs3"), step: 2, node: subNode, stateSnapshot: mkParentState(),
      resumeSubgraphCheckpoint: intRes.subgraphCheckpoint
    ))
    check(resOut.err.isNone and resOut.deltas.len == 1)
    check(resOut.deltas[0].value == fullRes.deltas[0].value)

  test "C12.2/C8: toolRunnerWrapper propagates into nested ncSubgraph child registries":
    var childToolGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "child_tool_g",
      entryNode: NodeId("cs"),
      maxSteps: 8,
      slots: @[SlotDecl(id: SlotId("tout"), slotType: stJsonObject)],
      channels: @[ChannelDef(id: ChannelId("c_ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("cs"), category: ncStart),
        NodeDef(id: NodeId("ct"), category: ncTool, factoryId: FactoryTool, toolName: "dev_file_read",
          writes: @[SlotId("tout")], config: %*{"toolArgs": {"path": "missing.txt"}, "outputSlot": "tout"}),
        NodeDef(id: NodeId("ce"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("ce1"), fromNode: NodeId("cs"), toNode: NodeId("ct"), kind: mkControl, channelId: ChannelId("c_ch")),
        EdgeDef(id: EdgeId("ce2"), fromNode: NodeId("ct"), toNode: NodeId("ce"), kind: mkData, channelId: ChannelId("c_ch"))
      ]
    )
    let parentG = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "parent_wrap_g",
      entryNode: NodeId("ps"),
      maxSteps: 8,
      slots: @[SlotDecl(id: SlotId("pout"), slotType: stJsonObject)],
      channels: @[ChannelDef(id: ChannelId("p_ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("ps"), category: ncStart),
        NodeDef(id: NodeId("psub"), category: ncSubgraph, factoryId: FactorySubgraph,
          writes: @[SlotId("pout")],
          config: %*{"subgraphId": "child_tool_g", "outputMap": {"pout": "tout"}}),
        NodeDef(id: NodeId("pe"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("pe1"), fromNode: NodeId("ps"), toNode: NodeId("psub"), kind: mkControl, channelId: ChannelId("p_ch")),
        EdgeDef(id: EdgeId("pe2"), fromNode: NodeId("psub"), toNode: NodeId("pe"), kind: mkData, channelId: ChannelId("p_ch"))
      ]
    )
    let seenNodes = new(seq[string])
    var deps = mkSubDeps(4)
    deps.subgraphs = @[("child_tool_g", childToolGraph)]
    deps.toolRunnerWrapper = proc(base: NodeRunner): NodeRunner {.gcsafe.} =
      result = NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        {.cast(gcsafe).}:
          seenNodes[].add($ctx.node.id)
        result = base.run(ctx)
      )
    let runRes = runGraph(parentG, buildNodeRegistry(deps, parentG), RunConfig(channelRouter: some(newChannelRouter())))
    check(runRes.status == rsFailed)
    check(seenNodes[] == @["ct"])
