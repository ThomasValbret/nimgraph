import std/[json, options]
import ids, types, payload, graph, builder

when not declared(newGraphBuilder) and not declared(initGraphBuilder):
  {.error: "builder.nim must export newGraphBuilder or initGraphBuilder".}

proc makeRefContract(): PayloadContract =
  let res = payloadContractFromJson(%*{
    "type": "object",
    "required": {"content": {"type": "string"}}
  })
  doAssert res.ok, res.message
  result = res.contract

when declared(newGraphBuilder):
  var b = newGraphBuilder("c8_builder_ref", "C8 Builder Canonical Reference", maxSteps = 16)
else:
  var b = initGraphBuilder("c8_builder_ref", "C8 Builder Canonical Reference", maxSteps = 16)

when compiles(b.addSlot(SlotDecl(id: SlotId("out_a"), slotType: stString))):
  b.addSlot(SlotDecl(id: SlotId("out_a"), slotType: stString, required: false, defaultValue: newJNull()))
  b.addSlot(SlotDecl(id: SlotId("prompt"), slotType: stString, required: false, defaultValue: %""))
  b.addChannel(ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect, capacity: 0, allowedKinds: @[mkControl, mkData, mkError], meta: newJObject()))
  b.addNode(NodeDef(id: NodeId("start"), category: ncStart, factoryId: "core.start", meta: newJObject()))
  b.addNode(NodeDef(
    id: NodeId("worker"), category: ncLlm, factoryId: "role.llm", roleId: "architect",
    interlocutorId: InterlocutorId("architect"), reads: @[SlotId("prompt")], writes: @[SlotId("out_a")],
    config: %*{"outputSlot": "out_a", "promptTemplate": "Analyze: {{prompt}}"},
    payloadContract: some(makeRefContract()), meta: newJObject()
  ))
  b.addNode(NodeDef(id: NodeId("end"), category: ncEnd, factoryId: "core.end", meta: newJObject()))
  b.addEdge(EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("worker"), kind: mkControl, channelId: ChannelId("ch_direct"), meta: newJObject()))
  b.addEdge(EdgeDef(id: EdgeId("e2"), fromNode: NodeId("worker"), toNode: NodeId("end"), kind: mkData, channelId: ChannelId("ch_direct"), slotId: some(SlotId("out_a")), payloadContract: some(makeRefContract()), meta: newJObject()))
else:
  quit(2)

when compiles(b.build()):
  let built = b.build()
  echo toCanonicalJsonString(graphToJson(built), prettyMode = true)
elif compiles(b.buildGraph()):
  let built = b.buildGraph()
  echo toCanonicalJsonString(graphToJson(built), prettyMode = true)
else:
  quit(2)
