## Suite de tests dédiée pour la fabrique LLM (C11.2, C1.4, C5, I8, R31, AC1.2, AC5.2).
import std/[unittest, json, options]
import core/[ids, types, delta, state, payload_schema, accounting, events, runtime]
import llm/[types as llmTypes, mock, openai_compat]
import tools/provider
import roles/[factory_common, llm_factory]

proc mkState(pairs: seq[tuple[id: string, val: JsonNode]]): State =
  var decls: seq[SlotDecl] = @[]
  for p in pairs:
    decls.add(SlotDecl(id: SlotId(p.id), slotType: stAny, defaultValue: p.val))
  let res = newState(decls)
  doAssert res.err.isNone
  result = res.state

proc mkRole(id, model: string, oc: Option[PayloadContract] = none(PayloadContract)): RoleSpec =
  result = RoleSpec(
    schemaVersion: CurrentSchemaVersion,
    id: id,
    name: id,
    interlocutorId: InterlocutorId(id),
    color: "cyan",
    systemPrompt: "sys:" & id,
    model: model,
    allowedTools: @["dev_file_list"],
    temperature: 0.2,
    maxTokens: 128,
    outputContract: oc,
    meta: newJNull()
  )

type
  LlmSpy = ref object
    prompt: string
    model: string
    calls: int

proc makeRetryCrashClient(spy: LlmSpy): LlmClient =
  let s = spy
  result = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
    model: "gpt-test",
    baseUrl: "http://127.0.0.1:9999/v1",
    allowUnauthenticated: true,
    retryEnabled: true,
    maxTransportRetries: 1,
    transport: some(HttpTransport(
      send: proc(req: HttpRequest): HttpTransportResult {.gcsafe.} =
        discard req
        let idx = s.calls
        s.calls = idx + 1
        if idx == 0:
          result = HttpTransportResult(
            ok: false,
            error: some(makeLlmError(lekNetwork, "errNet", "transient net", retryable = true))
          )
        else:
          raise newException(IOError, "socket reset on retry")
    ))
  ))

proc makeSpyLlmClient(spy: LlmSpy): LlmClient =
  let s = spy
  result = LlmClient(
    kind: lpOpenAiCompat,
    model: "gpt-live-real",
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      s.prompt = req.messages[0].content
      s.model = req.model
      result = llmOk(LlmResponse(
        model: req.model, content: "ok-reply", finishReason: "stop",
        usage: LlmUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15, estimatedCostEur: 0.001)
      ))
  )

suite "Factory LLM (C11.2)":
  test "RoleSpec resolution, unknown roleId fail-closed, and promptTemplate rendering":
    let st = mkState(@[
      ("prompt", %"base prompt"),
      ("ctx", %*{"b": 2, "a": 1}),
      ("ans", newJNull())
    ])
    let edge = EdgeDef(
      id: EdgeId("e1"), fromNode: NodeId("n_llm"), toNode: NodeId("end"),
      kind: mkData, channelId: ChannelId("ch")
    )
    let inEnv = Envelope(
      schemaVersion: CurrentSchemaVersion, id: "in1", kind: mkData,
      channelId: ChannelId("ch"), fromNode: NodeId("start"), toNode: some(NodeId("n_llm")),
      step: 1, payload: %*{"msg": "hi"}, meta: newJNull()
    )
    let spy = LlmSpy()
    let spyClient = makeSpyLlmClient(spy)
    let runner = makeLlmRunner(
      RoleRuntimeDeps(llmClient: spyClient, toolProvider: newToolProvider(), roles: @[mkRole("arch", "mock-model")]),
      @[edge]
    )

    # Unknown roleId fails closed
    let badRoleCtx = NodeContext(
      runId: RunId("r1"), step: 1,
      node: NodeDef(id: NodeId("n_llm"), category: ncLlm, roleId: "missing"),
      stateSnapshot: st
    )
    let badRes = runner.run(badRoleCtx)
    check(badRes.err.isSome and badRes.err.get().code == "errUnknownRole")

    # Known role renders {{prompt}}, {{slot:ctx}}, {{inbox}} canonically & substitutes mock-model on live client
    let okCtx = NodeContext(
      runId: RunId("r1"), step: 1,
      node: NodeDef(
        id: NodeId("n_llm"), category: ncLlm, roleId: "arch",
        config: %*{"promptTemplate": "P={{prompt}}|S={{slot:ctx}}|I={{inbox}}", "outputSlot": "ans"}
      ),
      stateSnapshot: st,
      inbox: @[inEnv]
    )
    let okRes = runner.run(okCtx)
    check(okRes.err.isNone)
    check(spy.prompt == """P=base prompt|S={"a":1,"b":2}|I=[{"msg":"hi"}]""")
    check(spy.model == "gpt-live-real")
    check(okRes.outbound.len == 1 and okRes.deltas.len == 1 and okRes.deltas[0].value == %"ok-reply")

  test "outputContract and NodeDef payloadContract reject invalid LLM output (AC1.2)":
    let ocRes = payloadContractFromJson(%*{
      "type": "object",
      "required": {
        "content": {"type": "string", "enum": ["APPROVED"]}
      }
    })
    check(ocRes.ok)
    let client = newEchoMockClient("mock-model")
    let edge = EdgeDef(
      id: EdgeId("e1"), fromNode: NodeId("n_llm"), toNode: NodeId("end"),
      kind: mkData, channelId: ChannelId("ch")
    )
    let runner = makeLlmRunner(
      RoleRuntimeDeps(llmClient: client, toolProvider: newToolProvider(), roles: @[mkRole("rev", "mock-model", some(ocRes.contract))]),
      @[edge]
    )
    let ctx = NodeContext(
      runId: RunId("r2"), step: 1,
      node: NodeDef(id: NodeId("n_llm"), category: ncLlm, roleId: "rev",
        config: %*{"promptTemplate": "unapproved_text", "outputSlot": "ans"}),
      stateSnapshot: mkState(@[("ans", newJNull())])
    )
    let outcome = runner.run(ctx)
    check(outcome.err.isSome and outcome.err.get().code == "errPayloadContract")
    check(outcome.outbound.len == 0 and outcome.deltas.len == 0)
    check(outcome.err.get().meta.hasKey("envelopePayload"))

  test "ekTimeout marks AccountingSink unknown and produces J03 unknownEffects (AC5.2)":
    let ledger = newMemoryAccountingLedger(some(100_000'i64))
    let sink = ledger.asSink()
    let timeoutClient = LlmClient(
      kind: lpMock,
      model: "mock-model",
      generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
        discard req
        result = llmErr(makeLlmError(lekTimeout, "errPostSendTimeout", "timed out after send"))
    )
    let runner = makeLlmRunner(
      RoleRuntimeDeps(llmClient: timeoutClient, toolProvider: newToolProvider(), roles: @[mkRole("dev", "mock-model")]),
      @[]
    )
    let aid = ActivationId(runId: RunId("r3"), nodeId: NodeId("n_llm"), branch: "main", attempt: 0)
    let scope = AccountingScope(runId: RunId("r3"), subgraphId: none(string))
    check(sink.reserve(aid, scope, 500'i64).isNone)
    let ctx = NodeContext(
      runId: RunId("r3"), step: 1,
      node: NodeDef(id: NodeId("n_llm"), category: ncLlm, roleId: "dev"),
      stateSnapshot: mkState(@[("prompt", %"go")]),
      activationId: aid,
      accountingScope: scope,
      accounting: sink,
      preReservedMicroUsd: 500'i64
    )
    let outcome = runner.run(ctx)
    check(outcome.err.isSome and outcome.err.get().kind == ekTimeout)
    check(outcome.unknownEffects.len == 1 and outcome.unknownEffects[0].status == eesUnknown)
    let snap = sink.snapshot()
    check(snap.unknownCount == 1 and snap.unknownHeldMicroUsd == 500'i64)

  test "C5.4/SI-18: LlmClient.generate exception releases pre-reserved budget for non-replay clients and lekInvalidRequest maps to ekContract":
    check(mapLlmErrorKind(lekInvalidRequest, "errBadReq", newJNull()) == ekContract)

    let g = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_llm_exc_release",
      entryNode: NodeId("start"),
      maxSteps: 6,
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"hi"),
        SlotDecl(id: SlotId("ans"), slotType: stString)
      ],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("llm1"), category: ncLlm, factoryId: FactoryLlm, roleId: "dev",
          writes: @[SlotId("ans")], config: %*{"promptTemplate": "{{prompt}}", "outputSlot": "ans"}),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("llm1"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("llm1"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch"))
      ]
    )

    for k in [lpMock, lpOpenAiCompat]:
      let ledger = newMemoryAccountingLedger(some(100_000'i64))
      let sink = ledger.asSink()
      let crashClient = LlmClient(
        kind: k,
        model: "mock-model",
        generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
          discard req
          raise newException(ValueError, "simulated provider crash")
      )
      let runner = makeLlmRunner(
        RoleRuntimeDeps(llmClient: crashClient, toolProvider: newToolProvider(), roles: @[mkRole("dev", "mock-model")]),
        g.edges
      )
      let reg = @[
        (FactoryStart, NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          NodeOutcome(outbound: @[Envelope(
            schemaVersion: CurrentSchemaVersion, id: "e1", kind: mkControl,
            channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("llm1")),
            step: ctx.step, payload: newJObject(), meta: newJNull()
          )])
        )),
        (FactoryLlm, runner),
        (FactoryEnd, NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} = NodeOutcome()))
      ]
      let res = runGraph(g, reg, RunConfig(
        runId: RunId("r_crash_" & $k),
        accountingSink: some(sink),
        estimateMicroUsd: proc(ctx: NodeContext): int64 {.gcsafe.} = 12_345'i64
      ))
      check(res.status == rsFailed)
      check(res.error.isSome and res.error.get().code == "errLlmCallException")
      let snap = sink.snapshot()
      check(snap.reservedMicroUsd == 0'i64)
      check(snap.spentMicroUsd == 0'i64)
      check(snap.releasedCount == 1)

  test "C5.2/C5.4/R29: lpOpenAiCompat retry releasing reserved budget when retry raises IOError":
    let g = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_oai_retry_exc",
      entryNode: NodeId("start"),
      maxSteps: 6,
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"hi"),
        SlotDecl(id: SlotId("ans"), slotType: stString)
      ],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("llm1"), category: ncLlm, factoryId: FactoryLlm, roleId: "dev",
          writes: @[SlotId("ans")], config: %*{"promptTemplate": "{{prompt}}", "outputSlot": "ans"}),
        NodeDef(id: NodeId("end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("llm1"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("llm1"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch"))
      ]
    )
    let ledger = newMemoryAccountingLedger(some(100_000'i64))
    let sink = ledger.asSink()
    let spy = LlmSpy()
    let oaiClient = makeRetryCrashClient(spy)
    let runner = makeLlmRunner(
      RoleRuntimeDeps(llmClient: oaiClient, toolProvider: newToolProvider(), roles: @[mkRole("dev", "gpt-test")]),
      g.edges
    )
    let reg = @[
      (FactoryStart, NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        NodeOutcome(outbound: @[Envelope(
          schemaVersion: CurrentSchemaVersion, id: "e1", kind: mkControl,
          channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("llm1")),
          step: ctx.step, payload: newJObject(), meta: newJNull()
        )])
      )),
      (FactoryLlm, runner),
      (FactoryEnd, NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} = NodeOutcome()))
    ]
    let res = runGraph(g, reg, RunConfig(
      runId: RunId("r_oai_retry_exc"),
      accountingSink: some(sink),
      estimateMicroUsd: proc(ctx: NodeContext): int64 {.gcsafe.} = 12_345'i64
    ))
    check(res.status == rsFailed)
    check(res.error.isSome and res.error.get().code == "errLlmCallException")
    check(spy.calls == 2)
    let snap = sink.snapshot()
    check(snap.reservedMicroUsd == 0'i64)
    check(snap.spentMicroUsd == 0'i64)
    check(snap.unknownHeldMicroUsd == 0'i64)
    check(snap.releasedCount == 2)

  test "C4.1/C4.3/C5.2/J03: postSend non-timeout error propagates unknownEffects and sekError meta.status=unknown":
    let g = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_postsend_prov_err",
      entryNode: NodeId("start"),
      maxSteps: 6,
      slots: @[
        SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"hi"),
        SlotDecl(id: SlotId("ans"), slotType: stString)
      ],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("llm1"), category: ncLlm, factoryId: FactoryLlm, roleId: "dev",
          writes: @[SlotId("ans")], config: %*{"promptTemplate": "{{prompt}}", "outputSlot": "ans"}),
        NodeDef(id: NodeId("end"), category: ncEnd),
        NodeDef(id: NodeId("err_end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("llm1"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("llm1"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e_err"), fromNode: NodeId("llm1"), toNode: NodeId("err_end"), kind: mkError, channelId: ChannelId("ch"), isErrorEdge: true)
      ]
    )
    let ledger = newMemoryAccountingLedger(some(100_000'i64))
    let sink = ledger.asSink()
    let mockClient = newMockLlmClient(MockLlmConfig(
      model: "mock-model",
      mode: mmSequence,
      rules: @[MockRule(
        postSend: true,
        error: some(makeLlmError(lekProvider, "errPostSendProv", "failed after send", retryable = false))
      )],
      retryEnabled: false,
      maxTransportRetries: 0
    ))
    let runner = makeLlmRunner(
      RoleRuntimeDeps(llmClient: mockClient, toolProvider: newToolProvider(), roles: @[mkRole("dev", "mock-model")]),
      g.edges
    )
    let reg = @[
      (FactoryStart, NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        NodeOutcome(outbound: @[Envelope(
          schemaVersion: CurrentSchemaVersion, id: "e1", kind: mkControl,
          channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("llm1")),
          step: ctx.step, payload: newJObject(), meta: newJNull()
        )])
      )),
      (FactoryLlm, runner),
      (FactoryEnd, NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} = NodeOutcome()))
    ]
    var streamEvents = new(seq[StreamEvent])
    let res = runGraph(g, reg, RunConfig(
      runId: RunId("r_postsend_prov"),
      accountingSink: some(sink),
      eventSink: newMemoryEventSink(streamEvents),
      estimateMicroUsd: proc(ctx: NodeContext): int64 {.gcsafe.} = 12_345'i64
    ))
    check(res.status == rsCompleted)
    let snap = sink.snapshot()
    check(snap.unknownCount == 1 and snap.unknownHeldMicroUsd > 0'i64)
    check(res.lastCheckpoint.isSome and res.lastCheckpoint.get().unknownEffects.len == 1)
    check(res.lastCheckpoint.get().unknownEffects[0].status == eesUnknown)
    var sawSekErrUnknown = false
    var sawActUnknown = false
    for ev in streamEvents[]:
      if ev.kind == sekError and ev.payload{"code"}.getStr() == "errPostSendProv" and
         ev.payload{"meta"}{"status"}.getStr() == "unknown":
        sawSekErrUnknown = true
      if ev.kind == sekActivationEnd and ev.nodeId == NodeId("llm1") and ev.status == "unknown":
        sawActUnknown = true
    check(sawSekErrUnknown and sawActUnknown)
