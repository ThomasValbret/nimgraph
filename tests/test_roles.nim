# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Suite de tests hors-ligne des rôles JSON et fabriques de nœuds (T1, T2, T4, T5, T8, T11, I2, I5, I7, I8, R2, R9, R12, R21, R28, R29, R31, R32, SPEC 5.4, SPEC 9).
import std/[unittest, json, options, os, strutils]
import core/[ids, types, graph, runtime]
import channels/channels
import store/store except canonicalJson, toCanonicalJsonString
import llm/[types, mock, budget, replay]
import tools/[types, provider]
import roles/roles

proc makeTempWorkspace(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_roles_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

proc makeSimpleLlmGraph(id: string, roleId: string, promptTemplate: string,
                        addErrorEdge: bool = false): GraphDef =
  var nodes = @[
    NodeDef(id: NodeId("start"), category: ncStart),
    NodeDef(
      id: NodeId("llm_node"),
      category: ncLlm,
      factoryId: FactoryLlm,
      roleId: roleId,
      reads: @[SlotId("prompt"), SlotId("extra")],
      writes: @[SlotId("answer")],
      config: %*{"promptTemplate": promptTemplate, "outputSlot": "answer"}
    ),
    NodeDef(id: NodeId("end"), category: ncEnd)
  ]
  var edges = @[
    EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("llm_node"), kind: mkControl, channelId: ChannelId("ch")),
    EdgeDef(id: EdgeId("e2"), fromNode: NodeId("llm_node"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch"))
  ]
  if addErrorEdge:
    nodes.add(NodeDef(id: NodeId("err_end"), category: ncEnd))
    edges.add(EdgeDef(
      id: EdgeId("e_err"),
      fromNode: NodeId("llm_node"),
      toNode: NodeId("err_end"),
      kind: mkError,
      channelId: ChannelId("ch"),
      isErrorEdge: true
    ))
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: id,
    entryNode: NodeId("start"),
    maxSteps: 10,
    slots: @[
      SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"hello"),
      SlotDecl(id: SlotId("extra"), slotType: stJsonObject, defaultValue: %*{"b": 2, "a": 1}),
      SlotDecl(id: SlotId("answer"), slotType: stString)
    ],
    channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
    nodes: nodes,
    edges: edges
  )

type
  SpyState = ref object
    tools: seq[string]
    sawTemp: bool

proc makeSpyClient(spy: SpyState): LlmClient =
  let s = spy
  result = LlmClient(
    kind: lpMock,
    model: "mock-model",
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      var names: seq[string] = @[]
      for t in req.tools:
        names.add(t.name)
      s.tools = names
      s.sawTemp = req.temperature.isSome
      result = llmOk(LlmResponse(
        model: req.model,
        content: "reply:" & req.messages[0].content,
        finishReason: "stop",
        usage: LlmUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15, estimatedCostEur: 0.001)
      )),
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      if not onChunk.isNil:
        onChunk("")
      result = llmErr(makeLlmError(lekProvider, "unused", "unused"))
  )

suite "Roles & Factories (T1, T2, T4, T5, T8, T11)":
  test "T1/D7/R2: static audit of src/roles/*.nim for zero inheritance and zero forbidden imports":
    const loaderSrc = staticRead("../src/roles/loader.nim")
    const factoriesSrc = staticRead("../src/roles/factories.nim")
    const rolesSrc = staticRead("../src/roles/roles.nim")
    for src in [loaderSrc, factoriesSrc, rolesSrc]:
      for pat in ["of RootObj", "of CatchableError", "of Exception"]:
        check(not src.contains(pat))
      for line in src.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in [
            "os", "times", "random", "httpclient", "envvars",
            "threadpool", "channels", "motifs", "cli"
          ]:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))
            check(not trimmed.contains("," & modName))
            check(not trimmed.contains("[" & modName))

  test "I2/R9/R12/R32: loadRolesDir loads 6 canonical roles sorted and rejects bad inputs":
    let catRes = loadRolesDir("roles")
    check(catRes.ok)
    check(catRes.catalog.roles.len == 6)
    let expectedIds = @["architect", "developer", "moderator", "researcher", "reviewer", "sql_auditor"]
    var gotIds: seq[string] = @[]
    var colors: seq[string] = @[]
    for r in catRes.catalog.roles:
      gotIds.add(r.id)
      colors.add(r.color)
      check(r.schemaVersion == "1.0")
      check(r.model == "mock-model")
      check(r.temperature == UnsetTemperatureSentinel)
    check(gotIds == expectedIds)
    check(colors == @["cyan", "green", "red", "magenta", "yellow", "blue"])

    let singleRes = loadRoleFile("roles/architect.json")
    check(singleRes.ok)
    check(singleRes.role.id == "architect")
    check(singleRes.role.allowedTools == @["doc_index", "doc_search", "doc_extract"])

    # Round-trip preserving optional temperature, maxTokens, and I5 slots in meta
    let customRaw = """{
      "schemaVersion": "1.0",
      "id": "custom_role",
      "name": "Custom",
      "interlocutorId": "custom_iid",
      "color": "cyan",
      "systemPrompt": "Be precise.",
      "model": "mock-model",
      "allowedTools": ["doc_search"],
      "temperature": 0.25,
      "maxTokens": 512,
      "slots": ["input_a", "output_b"],
      "meta": {"tier": 1}
    }"""
    let parsedCustom = parseRoleSpecJson(customRaw)
    check(parsedCustom.ok)
    check(parsedCustom.role.temperature == 0.25)
    check(parsedCustom.role.maxTokens == 512)
    check(parsedCustom.role.meta.hasKey("slots"))
    let reJson = roleSpecToJson(parsedCustom.role)
    let reparsed = roleSpecFromJson(reJson)
    check(reparsed.ok)
    check(toCanonicalJsonString(roleSpecToJson(reparsed.role)) == toCanonicalJsonString(reJson))

    # Fail-closed validation checks
    check(not parseRoleSpecJson("""{"id": "x", "systemPrompt": "y"}""").ok)
    let badVer = parseRoleSpecJson("""{"schemaVersion": "9.9", "id": "x", "systemPrompt": "y"}""")
    check(not badVer.ok)
    check(badVer.error.get().kind == ekVersion)
    let v11MissingOc = parseRoleSpecJson("""{"schemaVersion": "1.1", "id": "r11", "systemPrompt": "Be strict."}""")
    check(not v11MissingOc.ok)
    check(v11MissingOc.error.get().code == "errMissingOutputContract")
    let v11ValidOc = parseRoleSpecJson("""{
      "schemaVersion": "1.1",
      "id": "r11_ok",
      "systemPrompt": "Be strict.",
      "outputContract": {"type": "object", "required": {"content": {"type": "string"}}}
    }""")
    check(v11ValidOc.ok)
    check(v11ValidOc.role.schemaVersion == "1.1")
    check(v11ValidOc.role.outputContract.isSome)
    check(not parseRoleSpecJson("""{"schemaVersion": "1.0", "id": "", "systemPrompt": "y"}""").ok)
    check(not parseRoleSpecJson("""{"schemaVersion": "1.0", "id": "x", "systemPrompt": "y", "temperature": 3.5}""").ok)
    check(not parseRoleSpecJson("""{"schemaVersion": "1.0", "id": "x", "systemPrompt": "y", "maxTokens": 0}""").ok)
    check(not parseRoleSpecJson("""{"schemaVersion": "1.0", "id": "x", "systemPrompt": "y", "allowedTools": [""]}""").ok)

    # Duplicate role id across files fails closed
    let dupDir = makeTempWorkspace("dup_roles")
    defer: removeDir(dupDir)
    let st = newFileStore(dupDir)
    check(st.saveJson("a.json", %*{"schemaVersion": "1.0", "id": "dup", "systemPrompt": "A"}).ok)
    check(st.saveJson("b.json", %*{"schemaVersion": "1.0", "id": "dup", "systemPrompt": "B"}).ok)
    let dupRes = loadRolesDir(dupDir)
    check(not dupRes.ok)
    check(dupRes.error.get().code == "errDuplicateRoleId")

    # Nonexistent or empty roles directory fails closed (D6, R32)
    let missingDirRes = loadRolesDir(dupDir / "does_not_exist_subdir")
    check(not missingDirRes.ok)
    check(missingDirRes.error.isSome)
    check(missingDirRes.error.get().kind == ekValidation)
    check(missingDirRes.error.get().code == "errRolesDirEmptyOrMissing")

    let emptyDir = makeTempWorkspace("empty_roles")
    defer: removeDir(emptyDir)
    let emptyDirRes = loadRolesDir(emptyDir)
    check(not emptyDirRes.ok)
    check(emptyDirRes.error.isSome)
    check(emptyDirRes.error.get().kind == ekValidation)
    check(emptyDirRes.error.get().code == "errRolesDirEmptyOrMissing")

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

  test "doc_check passes with zero missing doc-comments on src/roles and src/motifs":
    let prov = defaultToolProvider(".")
    let rCheck = prov.run("doc_check", %*{"path": "src/roles"})
    check(rCheck.ok)
    check(rCheck.output["passed"].getBool())
    let mCheck = prov.run("doc_check", %*{"path": "src/motifs"})
    check(mCheck.ok)
    check(mCheck.output["passed"].getBool())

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
