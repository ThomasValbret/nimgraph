## Suite de tests unitaires et propriétés pour C1 Contrats de charge utile sémantique (AC1.1-AC1.4).
import std/[unittest, json, options, os, math]
import core/[ids, types, graph, validate, runtime, payload]
import channels/channels
import llm/[types as llmTypes, mock, replay]
import tools/provider
import roles/[loader, factories]
import motifs/motifs
import cli/runner

proc makeTempWs(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_payload_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  writeFile(base / "README.md", "# nimgraph test doc\n\nnimgraph payload contract test.\n")
  result = base

proc makeOfflineDeps(ws: string): RoleRuntimeDeps =
  let catRes = loadRolesDir("roles")
  doAssert catRes.ok
  result = RoleRuntimeDeps(
    llmClient: newEchoMockClient("mock-model"),
    toolProvider: defaultToolProvider(ws),
    roles: catRes.catalog.roles,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
  )

proc buildReplayClientFromMotif(g: GraphDef, deps: RoleRuntimeDeps): LlmClient =
  var entries: seq[ReplayEntry] = @[]
  var counter = 0
  let spyClient = LlmClient(
    kind: lpMock,
    model: "mock-model",
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      let innerRes = deps.llmClient.generate(req)
      if innerRes.ok:
        counter = counter + 1
        entries.add(ReplayEntry(
          requestKey: "motif-req-" & $counter,
          model: innerRes.response.model,
          response: innerRes.response,
          chunks: @[]
        ))
      result = innerRes,
    generateStream: deps.llmClient.generateStream
  )
  var spyDeps = deps
  spyDeps.llmClient = spyClient
  let runRes = runGraph(g, buildNodeRegistry(spyDeps, g), RunConfig(
    runId: RunId("rec-" & g.id),
    channelRouter: some(newChannelRouter())
  ))
  doAssert runRes.status == rsCompleted
  let repRes = newReplayLlmClient(ReplayTrace(schemaVersion: CurrentLlmSchemaVersion, entries: entries), rmSequential)
  doAssert repRes.ok
  result = repRes.client

proc makeBadContractInjector(capEdge: EdgeDef, vLabel: string, payloadStr: string): NodeRunner =
  result = NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
    result = NodeOutcome(outbound: @[Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: "bad-" & vLabel,
      kind: capEdge.kind,
      channelId: capEdge.channelId,
      fromNode: ctx.node.id,
      toNode: some(capEdge.toNode),
      payload: parseJson(payloadStr)
    )])
  )

suite "Semantic Payload Contracts (C1, AC1.1-AC1.4)":
  test "C1.1 & AC1.3: all 7 constraint kinds, canonical JSON equality, and validatePayload determinism":
    let nimContract = makeContract(
      pNode(
        pvtObject,
        required = [
          ("kind", pNode(pvtString, enumVals = ["vote", "draft"])),
          ("score", pNode(pvtInt, minVal = some(0.0), maxVal = some(100.0))),
          ("tags", pNode(pvtArray, items = @[pNode(pvtString)]))
        ],
        optional = [
          ("note", pNode(pvtString)),
          ("weight", pNode(pvtNumber, minVal = some(0.0), maxVal = some(1.0)))
        ]
      ),
      %*{"z": 2, "a": 1}
    )

    let rawUnsorted = parseJson("""{
      "root": {
        "optional": {
          "weight": {"max": 1, "min": 0, "type": "number"},
          "note": {"type": "string"}
        },
        "required": {
          "tags": {"items": {"type": "string"}, "type": "array"},
          "score": {"max": 100, "min": 0, "type": "int"},
          "kind": {"enum": ["vote", "draft"], "type": "string"}
        },
        "type": "object"
      },
      "meta": {"a": 1, "z": 2}
    }""")
    let parsed = payloadContractFromJson(rawUnsorted)
    check(parsed.ok)
    check(toCanonicalJsonString(payloadContractToJson(nimContract)) ==
          toCanonicalJsonString(payloadContractToJson(parsed.contract)))

    let validPayload = %*{
      "kind": "draft",
      "score": 85,
      "tags": ["a", "b"],
      "weight": 0.5
    }
    for i in 0 ..< 5:
      discard i
      check(validatePayload(nimContract, validPayload).isNone)

    let badType = validatePayload(nimContract, %*{"kind": "draft", "score": "bad", "tags": ["a"]})
    check(badType.isSome and badType.get().kind == ekContract and badType.get().code == "errPayloadContract")
    let badMissing = validatePayload(nimContract, %*{"kind": "draft", "score": 10})
    check(badMissing.isSome and badMissing.get().code == "errPayloadContract")
    let badEnum = validatePayload(nimContract, %*{"kind": "unknown", "score": 10, "tags": []})
    check(badEnum.isSome and badEnum.get().code == "errPayloadContract")
    let badMin = validatePayload(nimContract, %*{"kind": "draft", "score": -1, "tags": []})
    check(badMin.isSome and badMin.get().code == "errPayloadContract")
    let badMax = validatePayload(nimContract, %*{"kind": "draft", "score": 101, "tags": []})
    check(badMax.isSome and badMax.get().code == "errPayloadContract")
    let badItem = validatePayload(nimContract, %*{"kind": "draft", "score": 10, "tags": [42]})
    check(badItem.isSome and badItem.get().code == "errPayloadContract")
    let badOpt = validatePayload(nimContract, %*{"kind": "draft", "score": 10, "tags": [], "note": 9})
    check(badOpt.isSome and badOpt.get().code == "errPayloadContract")
    # Determinism: repeated calls return identical error
    check(validatePayload(nimContract, %*{"kind": "draft", "score": 101, "tags": []}) == badMax)

    # Non-finite JFloat rejected even without min/max bounds
    let unconstrainedFloat = makeContract(pNode(pvtFloat))
    let unconstrainedNum = makeContract(pNode(pvtNumber))
    for badF in [NaN, Inf, -Inf]:
      let fErr = validatePayload(unconstrainedFloat, newJFloat(badF))
      check(fErr.isSome and fErr.get().kind == ekContract and fErr.get().code == "errPayloadContract")
      let nErr = validatePayload(unconstrainedNum, newJFloat(badF))
      check(nErr.isSome and nErr.get().kind == ekContract and nErr.get().code == "errPayloadContract")

  test "AC1.4: fail-closed loading on unknown/invalid constraints in graph, CLI normalizer, and roles":
    let badCases = @[
      %*{"type": "object", "additionalProperties": false},
      %*{"type": "string", "pattern": "^[a-z]+$"},
      %*{},
      %*{"type": "object", "required": {"a": {"type": "string"}}, "optional": {"a": {"type": "string"}}},
      %*{"type": "number", "min": 10, "max": 5},
      %*{"type": "string", "enum": []},
      %*{"type": "string", "enum": [1, 2]},
      %*{"type": "string", "required": {"a": {"type": "int"}}},
      %*{"type": "object", "items": {"type": "string"}},
      %*{"type": "bool", "min": 0},
      %*{"type": "int", "enum": ["1"]}
    ]
    for bc in badCases:
      check(not payloadContractFromJson(bc).ok)
      let rawEdgeGraph = %*{
        "schemaVersion": "1.0",
        "id": "bad_pc_g",
        "entryNode": "s",
        "maxSteps": 4,
        "channels": [{"id": "ch", "semantics": "direct"}],
        "nodes": [
          {"id": "s", "category": "start"},
          {"id": "e", "category": "end"}
        ],
        "edges": [{
          "id": "e1", "fromNode": "s", "toNode": "e",
          "kind": "control", "channelId": "ch",
          "payloadContract": bc
        }]
      }
      check(graphFromJson(rawEdgeGraph).issue.isSome)
      check(not normalizeGraphJson(rawEdgeGraph).ok)

    # Programmatic invalid PayloadContract rejected by validateGraph
    var badProg = buildSequentialMotif("p")
    badProg.nodes[0].payloadContract = some(PayloadContract(
      root: PayloadNode(hasType: true, valType: pvtString, minVal: some(1.0))
    ))
    check(not validateGraph(badProg).ok)

    # SI-13: RoleSpec 1.1 requires outputContract; 1.0 keeps it optional
    let r10 = parseRoleSpecJson("""{"schemaVersion":"1.0","id":"r1","systemPrompt":"hi"}""")
    check(r10.ok and r10.role.outputContract.isNone)
    check(not roleSpecToJson(r10.role).hasKey("outputContract"))
    let rBad = parseRoleSpecJson("""{
      "schemaVersion":"1.0","id":"r2","systemPrompt":"hi",
      "outputContract":{"type":"string","unknownRule":true}
    }""")
    check(not rBad.ok)
    let r11Missing = parseRoleSpecJson("""{"schemaVersion":"1.1","id":"r3","systemPrompt":"hi"}""")
    check(not r11Missing.ok)
    if CurrentSchemaVersion == "1.1":
      check(r11Missing.error.get().code == "errMissingOutputContract")
    else:
      check(r11Missing.error.get().code == "errUnsupportedSchemaVersion")

  test "C1.2 & C1.3 & AC1.2: admission preservation, consumer nodes (ncMerge/ncRouter), and RoleSpec.outputContract":
    let strictContract = makeContract(pNode(pvtObject,
      required = [("ok", pNode(pvtBool)), ("code", pNode(pvtString, enumVals = ["A", "B"]))]
    ))

    # C1.2: channel admission rejects violation, preserves envelope in meta, and routes on mkError edge
    let admGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "c1_adm",
      entryNode: NodeId("start"),
      maxSteps: 6,
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("prod"), category: ncLlm, factoryId: "badProd"),
        NodeDef(id: NodeId("sink"), category: ncEnd),
        NodeDef(id: NodeId("err_end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("prod"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("prod"), toNode: NodeId("sink"), kind: mkData, channelId: ChannelId("ch"),
                payloadContract: some(strictContract)),
        EdgeDef(id: EdgeId("e_err"), fromNode: NodeId("prod"), toNode: NodeId("err_end"), kind: mkError,
                channelId: ChannelId("ch"), isErrorEdge: true)
      ]
    )
    let badProdReg: NodeRegistry = @[
      ("badProd", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        result = NodeOutcome(outbound: @[Envelope(
          schemaVersion: CurrentSchemaVersion, id: "env-bad-1", kind: mkData,
          channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("sink")),
          payload: %*{"ok": true, "code": "Z"}
        )])
      ))
    ]
    let admRes = runGraph(admGraph, badProdReg, RunConfig(channelRouter: some(newChannelRouter())))
    check(admRes.status == rsCompleted)
    var sawPreserved = false
    for rec in admRes.trace.records:
      if rec.kind == teError and rec.details["code"].getStr() == "errPayloadContract":
        sawPreserved = rec.details["meta"]["envelope"]["id"].getStr() == "env-bad-1" and
                       rec.details["meta"]["envelope"]["payload"]["code"].getStr() == "Z"
    check(sawPreserved)

    # C1.2 regression: EdgeDef.payloadContract rejection must NOT leak node deltas into finalState
    var leakGraph = admGraph
    leakGraph.slots = @[SlotDecl(id: SlotId("leaked"), slotType: stString)]
    leakGraph.nodes[1].writes = @[SlotId("leaked")]
    leakGraph.nodes[1].factoryId = "leakProd"
    let leakReg: NodeRegistry = @[("leakProd", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      result = NodeOutcome(
        deltas: @[Delta(slotId: SlotId("leaked"), op: doSet, value: %"MUTATED")],
        outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "env-bad-delta", kind: mkData,
          channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("sink")),
          payload: %*{"ok": true, "code": "Z"})]
      )
    ))]
    let leakErrRes = runGraph(leakGraph, leakReg, RunConfig(channelRouter: some(newChannelRouter())))
    check(leakErrRes.status == rsCompleted and not leakErrRes.finalState.hasSlot(SlotId("leaked")))
    var sawLeakEnv = false
    for rec in leakErrRes.trace.records:
      check(rec.kind != teDeltaApplied)
      if rec.kind == teError and rec.details["code"].getStr() == "errPayloadContract":
        sawLeakEnv = rec.details["meta"]["envelope"]["id"].getStr() == "env-bad-delta"
    check(sawLeakEnv)
    leakGraph.edges.setLen(2)
    let leakFailRes = runGraph(leakGraph, leakReg, RunConfig(channelRouter: some(newChannelRouter())))
    check(leakFailRes.status == rsFailed and leakFailRes.error.get().code == "errPayloadContract")
    check(not leakFailRes.finalState.hasSlot(SlotId("leaked")))

    # C1.3: ncMerge and ncRouter consumer nodes validate incoming edges before processing
    let inEdge = EdgeDef(id: EdgeId("in_1"), fromNode: NodeId("prod"), toNode: NodeId("cons"),
                         kind: mkData, channelId: ChannelId("ch"), payloadContract: some(strictContract))
    let outEdge = EdgeDef(id: EdgeId("out_1"), fromNode: NodeId("cons"), toNode: NodeId("sink"),
                          kind: mkControl, channelId: ChannelId("ch"))
    let badEnv = Envelope(schemaVersion: CurrentSchemaVersion, id: "in-bad", kind: mkData,
                          channelId: ChannelId("ch"), fromNode: NodeId("prod"), toNode: some(NodeId("cons")),
                          payload: %*{"ok": "nope", "code": "A"})

    let mergeRunner = makeMergeRunner(@[inEdge, outEdge])
    let mergeOut = mergeRunner.run(NodeContext(
      node: NodeDef(id: NodeId("cons"), category: ncMerge, factoryId: FactoryMerge),
      inbox: @[badEnv], step: 1
    ))
    check(mergeOut.err.isSome and mergeOut.err.get().code == "errPayloadContract")
    check(mergeOut.deltas.len == 0 and mergeOut.outbound.len == 0)

    let routerRunner = makeRouterRunner(@[inEdge, outEdge])
    let routerOut = routerRunner.run(NodeContext(
      node: NodeDef(id: NodeId("cons"), category: ncRouter, factoryId: FactoryRouter,
                    config: %*{"defaultTarget": "sink"}),
      inbox: @[badEnv], step: 1
    ))
    check(routerOut.err.isSome and routerOut.err.get().code == "errPayloadContract")
    check(routerOut.outbound.len == 0)

    # AC1.2: RoleSpec.outputContract rejects non-conforming LLM output before delta or envelope emission
    let strictRoleRes = parseRoleSpecJson("""{
      "schemaVersion": """ & "\"" & CurrentSchemaVersion & "\"" & """,
      "id": "strict_rev",
      "systemPrompt": "Review",
      "model": "mock-model",
      "outputContract": {
        "type": "object",
        "required": {"finishReason": {"type": "string", "enum": ["length"]}}
      }
    }""")
    check(strictRoleRes.ok)
    var roleGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "g_role_oc",
      entryNode: NodeId("start"),
      maxSteps: 6,
      slots: @[SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %"hi"),
               SlotDecl(id: SlotId("ans"), slotType: stString)],
      channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("llm"), category: ncLlm, factoryId: FactoryLlm, roleId: "strict_rev",
                writes: @[SlotId("ans")], config: %*{"outputSlot": "ans"}),
        NodeDef(id: NodeId("end"), category: ncEnd),
        NodeDef(id: NodeId("err_end"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("llm"), kind: mkControl, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e2"), fromNode: NodeId("llm"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch")),
        EdgeDef(id: EdgeId("e_err"), fromNode: NodeId("llm"), toNode: NodeId("err_end"), kind: mkError,
                channelId: ChannelId("ch"), isErrorEdge: true)
      ]
    )
    let roleDeps = RoleRuntimeDeps(llmClient: newEchoMockClient("mock-model"),
                                   toolProvider: newToolProvider(), roles: @[strictRoleRes.role])
    let ocRun = runGraph(roleGraph, buildNodeRegistry(roleDeps, roleGraph), RunConfig(channelRouter: some(newChannelRouter())))
    check(ocRun.status == rsCompleted)
    check(not ocRun.finalState.hasSlot(SlotId("ans")))
    var sawRoleOcErr = false
    for rec in ocRun.trace.records:
      if rec.kind == teError and rec.details["code"].getStr() == "errPayloadContract":
        sawRoleOcErr = true
    check(sawRoleOcErr)
    # Without error edge, fails closed with no outbound/delta
    roleGraph.edges.setLen(2)
    let ocFail = runGraph(roleGraph, buildNodeRegistry(roleDeps, roleGraph), RunConfig(channelRouter: some(newChannelRouter())))
    check(ocFail.status == rsFailed and ocFail.error.get().code == "errPayloadContract")
    check(not ocFail.finalState.hasSlot(SlotId("ans")))

  test "AC1.1: all 8 motifs pass in replay mode and reject type/missing/enum/bound violations via error path":
    let ws = makeTempWs("motifs")
    defer: removeDir(ws)
    let deps = makeOfflineDeps(ws)
    let violations = @[
      ("type", %*{
        "content": 123, "finishReason": "stop", "model": "mock-model",
        "roleId": "architect", "slot": "s", "toolCalls": []
      }),
      ("missing_key", %*{
        "finishReason": "stop", "model": "mock-model",
        "roleId": "architect", "slot": "s", "toolCalls": []
      }),
      ("enum", %*{
        "content": "ok", "finishReason": "invalid_reason", "model": "mock-model",
        "roleId": "architect", "slot": "s", "toolCalls": []
      }),
      ("bound", %*{
        "content": "ok", "finishReason": "stop", "model": "mock-model",
        "roleId": "architect", "slot": "s", "toolCalls": [], "round": -5
      })
    ]

    for info in listMotifs():
      let g = buildMotif(info.kind, "contract audit")
      check(validateGraph(g).ok)
      # Replay pass
      var repDeps = deps
      repDeps.llmClient = buildReplayClientFromMotif(g, deps)
      let repRun = runGraph(g, buildNodeRegistry(repDeps, g), RunConfig(
        runId: RunId("rep-" & info.name),
        channelRouter: some(newChannelRouter())
      ))
      check(repRun.status == rsCompleted)
      check(replayTrace(repRun.trace, g.slots).ok)

      # Identify an LLM producer node & outgoing non-error edge in this motif
      var targetNode = NodeId("")
      var targetEdge = EdgeDef()
      for n in g.nodes:
        if n.category == ncLlm:
          for e in g.outgoingEdges(n.id):
            if e.kind != mkError and not e.isErrorEdge and e.payloadContract.isSome:
              targetNode = n.id
              targetEdge = e
              break
          if not targetNode.isEmpty():
            break
      check(not targetNode.isEmpty())

      # Test all 4 violation kinds on the motif's actual edge PayloadContract
      for (vLabel, badPayload) in violations:
        var vg = g
        let chId = vg.channels[0].id
        vg.nodes.add(NodeDef(id: NodeId("c_err_end"), category: ncEnd))
        vg.edges.add(EdgeDef(
          id: EdgeId("e_c_err"), fromNode: targetNode, toNode: NodeId("c_err_end"),
          kind: mkError, channelId: chId, isErrorEdge: true
        ))
        # Clear node-level contract on targetNode so the outgoing edge admission path (C1.2) is exercised directly
        for i in 0 ..< vg.nodes.len:
          if vg.nodes[i].id == targetNode:
            vg.nodes[i].payloadContract = none(PayloadContract)
            vg.nodes[i].factoryId = "badContractInjector"
        var vReg = buildNodeRegistry(deps, vg)
        vReg.add(("badContractInjector", makeBadContractInjector(targetEdge, vLabel, $badPayload)))
        let vRes = runGraph(vg, vReg, RunConfig(channelRouter: some(newChannelRouter())))
        check(vRes.status == rsCompleted)
        var foundContractErr = false
        for rec in vRes.trace.records:
          if rec.kind == teError and rec.details["code"].getStr() == "errPayloadContract":
            if rec.details["meta"]["envelope"]["id"].getStr() == "bad-" & vLabel:
              foundContractErr = true
        check(foundContractErr)
