## Suite de tests hors-ligne des fabriques ncLlm et ncTool (D6, R29, R31, R36).
import std/[unittest, json, options, os, strutils]
import core/[ids, types, runtime]
import llm/[types, mock, budget, replay]
import tools/[types, provider]
import roles/roles
import roles_test_support

suite "Roles Factories LLM & Tool (R29, R31, D6)":
  test "ncLlm: template rendering, allowedTools filtering, Replay/Mock, error routing & R31 statelessness":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let ws = makeTempWorkspace("llm")
    defer: removeDir(ws)
    let tools = defaultToolProvider(ws)

    let g = makeSimpleLlmGraph("g_llm", "architect", "P={{prompt}} E={{slot:extra}}")
    let spy = SpyState(tools: @[], sawTemp: false)
    let spyClient = makeSpyClient(spy)

    let deps = RoleRuntimeDeps(
      llmClient: spyClient,
      toolProvider: tools,
      roles: catRes.catalog.roles
    )
    let reg = buildNodeRegistry(deps, g)
    let res1 = runGraph(g, reg, RunConfig(runId: RunId("llm-1")))
    check(res1.status == rsCompleted)
    check(spy.tools == @["doc_extract", "doc_index", "doc_search"])
    check(not spy.sawTemp)
    check(res1.finalState.getSlot(SlotId("answer")).get().getStr() == """reply:P=hello E={"a":1,"b":2}""")

    # Verify InfoEvents include utterance and usage
    var kinds: seq[string] = @[]
    for ev in res1.trace.infoEvents:
      kinds.add(ev.kind)
      check(ev.interlocutorId == InterlocutorId("architect"))
    check(kinds == @["utterance", "usage"])

    # R31 statelessness: second run with different initialValues produces isolated result
    let res2 = runGraph(g, reg, RunConfig(
      runId: RunId("llm-2"),
      initialValues: @[(slotId: SlotId("prompt"), value: %"second")]
    ))
    check(res2.status == rsCompleted)
    check(res2.finalState.getSlot(SlotId("answer")).get().getStr() == """reply:P=second E={"a":1,"b":2}""")

    # Unknown roleId fails closed
    let badRoleG = makeSimpleLlmGraph("g_bad_role", "nonexistent_role", "{{prompt}}")
    let badRoleRes = runGraph(badRoleG, buildNodeRegistry(deps, badRoleG))
    check(badRoleRes.status == rsFailed)
    check(badRoleRes.error.get().code == "errUnknownRole")

    # Budget exhaustion triggers ekBudget -> mkError routing (D6)
    let budgetInit = newBudgetTracker(maxBudgetEur = 0.0000001)
    check(budgetInit.ok)
    let budgetClient = newMockLlmClient(MockLlmConfig(
      model: "mock-model",
      mode: mmEcho,
      budget: budgetInit.tracker
    ))
    let errG = makeSimpleLlmGraph("g_budget_err", "architect", "{{prompt}}", addErrorEdge = true)
    let errDeps = RoleRuntimeDeps(llmClient: budgetClient, toolProvider: tools, roles: catRes.catalog.roles)
    let errRes = runGraph(errG, buildNodeRegistry(errDeps, errG))
    check(errRes.status == rsCompleted)
    var sawErrEvent = false
    for ev in errRes.trace.infoEvents:
      if ev.kind == "error":
        sawErrEvent = true
        check(ev.meta["kind"].getStr() == "budget")
    check(sawErrEvent)

    # ReplayLlmClient integration
    let replayTraceJson = %*{
      "schemaVersion": "1.0",
      "entries": [{
        "requestKey": "k1",
        "model": "mock-model",
        "response": {
          "model": "mock-model",
          "content": "from-replay",
          "finishReason": "stop",
          "toolCalls": [],
          "usage": {"inputTokens": 3, "outputTokens": 4, "totalTokens": 7, "estimatedCostEur": 0.0},
          "rawMeta": {}
        },
        "chunks": []
      }]
    }
    let replayPath = ws / "llm_replay.json"
    writeFile(replayPath, $replayTraceJson)
    let loadedRep = loadReplayTrace(replayPath)
    check(loadedRep.ok)
    let repRes = newReplayLlmClient(loadedRep.trace, rmSequential)
    check(repRes.ok)
    let repDeps = RoleRuntimeDeps(llmClient: repRes.client, toolProvider: tools, roles: catRes.catalog.roles)
    let repRun = runGraph(g, buildNodeRegistry(repDeps, g))
    check(repRun.status == rsCompleted)
    check(repRun.finalState.getSlot(SlotId("answer")).get().getStr() == "from-replay")

  test "ncTool: dev_file_read, allowedTools enforcement, mkError routing, captureToolError & R29 safety":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let ws = makeTempWorkspace("tool")
    defer: removeDir(ws)
    writeFile(ws / "sample.txt", "nimgraph-hello")
    let tools = defaultToolProvider(ws)
    let deps = RoleRuntimeDeps(
      llmClient: newEchoMockClient("mock-model"),
      toolProvider: tools,
      roles: catRes.catalog.roles
    )

    # Success path with {{slot:target}} substitution
    let okGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_tool_ok",
      entryNode: NodeId("start"),
      maxSteps: 8,
      slots: @[
        SlotDecl(id: SlotId("target"), slotType: stString, defaultValue: %"sample.txt"),
        SlotDecl(id: SlotId("out"), slotType: stJsonObject)
      ],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("read_tool"),
          category: ncTool,
          factoryId: FactoryTool,
          roleId: "developer",
          toolName: "dev_file_read",
          reads: @[SlotId("target")],
          writes: @[SlotId("out")],
          config: %*{"toolArgs": {"path": "{{slot:target}}"}, "outputSlot": "out"}
        ),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("read_tool"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("read_tool"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch"))
      ]
    )
    let okRun = runGraph(okGraph, buildNodeRegistry(deps, okGraph))
    check(okRun.status == rsCompleted)
    let outVal = okRun.finalState.getSlot(SlotId("out")).get()
    check(outVal["ok"].getBool())
    check(outVal["data"]["content"].getStr() == "nimgraph-hello")

    # Role allowedTools violation fails closed (ekContract)
    var deniedGraph = okGraph
    deniedGraph.nodes[1].roleId = "moderator"
    let deniedRun = runGraph(deniedGraph, buildNodeRegistry(deps, deniedGraph))
    check(deniedRun.status == rsFailed)
    check(deniedRun.error.get().code == "errToolNotAllowedForRole")

    # Failing tool fails closed by default (D6) and routes on mkError if present
    let failToolGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_tool_fail",
      entryNode: NodeId("start"),
      maxSteps: 8,
      slots: @[SlotDecl(id: SlotId("out"), slotType: stJsonObject)],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("read_missing"),
          category: ncTool,
          factoryId: FactoryTool,
          roleId: "developer",
          toolName: "dev_file_read",
          writes: @[SlotId("out")],
          config: %*{"toolArgs": {"path": "does_not_exist.txt"}, "outputSlot": "out"}
        ),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("read_missing"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("read_missing"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch"))
      ]
    )
    let failRun = runGraph(failToolGraph, buildNodeRegistry(deps, failToolGraph))
    check(failRun.status == rsFailed)
    check(failRun.error.get().code == "errToolFailed")
    check(failRun.error.get().meta["ok"].getBool() == false)

    # captureToolError: true persists {"ok": false, ...} and lets ncRouter branch on ok == false
    let captureGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_tool_capture",
      entryNode: NodeId("start"),
      maxSteps: 8,
      slots: @[
        SlotDecl(id: SlotId("out"), slotType: stJsonObject),
        SlotDecl(id: SlotId("branch"), slotType: stString)
      ],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(
          id: NodeId("read_missing"),
          category: ncTool,
          factoryId: FactoryTool,
          roleId: "developer",
          toolName: "dev_file_read",
          writes: @[SlotId("out")],
          config: %*{"toolArgs": {"path": "missing.txt"}, "outputSlot": "out", "captureToolError": true}
        ),
        NodeDef(
          id: NodeId("check_gate"),
          category: ncRouter,
          factoryId: FactoryRouter,
          reads: @[SlotId("out")],
          config: %*{
            "routes": [
              {"whenSlot": "out", "path": "ok", "equals": false, "target": "recover_llm"}
            ],
            "defaultTarget": "end"
          }
        ),
        NodeDef(
          id: NodeId("recover_llm"),
          category: ncLlm,
          factoryId: FactoryLlm,
          roleId: "developer",
          writes: @[SlotId("branch")],
          config: %*{"promptTemplate": "handled:{{slot:out}}", "outputSlot": "branch"}
        ),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("read_missing"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("read_missing"), toNode: NodeId("check_gate"), kind: mkData, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e3"), fromNode: NodeId("check_gate"), toNode: NodeId("recover_llm"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e4"), fromNode: NodeId("check_gate"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e5"), fromNode: NodeId("recover_llm"), toNode: NodeId("end"), kind: mkControl, channelId: ChannelId("ch"))
      ]
    )
    let capRun = runGraph(captureGraph, buildNodeRegistry(deps, captureGraph))
    check(capRun.status == rsCompleted)
    check(capRun.finalState.getSlot(SlotId("out")).get()["ok"].getBool() == false)
    check("handled:" in capRun.finalState.getSlot(SlotId("branch")).get().getStr())

    # R29: throwing ToolProvider.run is contained as RuntimeError
    let throwingProvider = ToolProvider(
      listTools: proc(): seq[ToolSpec] {.gcsafe.} = @[],
      hasTool: proc(name: string): bool {.gcsafe.} = true,
      run: proc(name: string, args: JsonNode): ToolResult {.gcsafe.} =
        raise newException(ValueError, "boom"),
      registerTool: proc(spec: ToolSpec, fn: ToolFn) {.gcsafe.} = discard
    )
    let throwDeps = RoleRuntimeDeps(llmClient: newEchoMockClient(), toolProvider: throwingProvider)
    var throwGraph = failToolGraph
    throwGraph.nodes[1].roleId = ""
    let throwRun = runGraph(throwGraph, buildNodeRegistry(throwDeps, throwGraph))
    check(throwRun.status == rsFailed)
    check(throwRun.error.get().code == "errToolFailed")
    check("boom" in throwRun.error.get().message)

  test "Cross-LLM safeguards: mock-model fallback on live clients and non-empty tool_call utterance":
    type CrossLlmBox = ref object
      capturedModel: string
    proc makeLiveStub(b: CrossLlmBox): LlmClient =
      result = LlmClient(
        kind: lpOpenAiCompat,
        model: "gpt-4o-mini",
        generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
          b.capturedModel = req.model
          result = llmOk(LlmResponse(
            model: req.model,
            content: "",
            toolCalls: @[LlmToolCall(id: "tc_1", name: "doc_search", arguments: %*{"query": "SPEC"})],
            finishReason: "tool_calls",
            usage: LlmUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15, estimatedCostEur: 0.0001)
          ))
        ,
        generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
          if onChunk.isNil:
            discard
          result = llmOk(LlmResponse(model: req.model, content: ""))
      )

    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    let ws = makeTempWorkspace("cross_llm")
    defer: removeDir(ws)
    let tools = defaultToolProvider(ws)

    let box = CrossLlmBox(capturedModel: "")
    let liveStub = makeLiveStub(box)

    let g = makeSimpleLlmGraph("g_cross_llm", "architect", "Audit {{prompt}}")
    let deps = RoleRuntimeDeps(
      llmClient: liveStub,
      toolProvider: tools,
      roles: catRes.catalog.roles
    )
    let runRes = runGraph(g, buildNodeRegistry(deps, g), RunConfig(runId: RunId("cross-1")))
    check(runRes.status == rsCompleted)
    check(box.capturedModel == "gpt-4o-mini")
    let ans = runRes.finalState.getSlot(SlotId("answer")).get().getStr()
    check(ans.startsWith("[tool_call] doc_search("))
    var sawUtterance = false
    for ev in runRes.trace.infoEvents:
      if ev.kind == "utterance":
        sawUtterance = true
        check(ev.text == ans)
    check(sawUtterance)
