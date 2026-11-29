## Suite de tests C8 : GraphBuilder, validation statique de sous-graphes et hooks State/Resume (AC8.1-AC8.3, C8.1-C8.4).
import std/[unittest, json, options]
import ../src/core/[ids, types, payload, graph, validate, state, resume, builder, subgraph_val]

proc validateFull(g: GraphDef, strictErrorPaths: bool, activeSubIds: seq[string]): ValidationResult {.gcsafe.} =
  let baseRes = validateGraph(g, strictErrorPaths)
  var allIssues = baseRes.issues
  let subIssues = validateSubgraphs(g, strictErrorPaths, activeSubIds, validateFull)
  for iss in subIssues:
    allIssues.add(iss)
  result = ValidationResult(
    ok: allIssues.len == 0,
    issues: allIssues,
    hasCycles: baseRes.hasCycles
  )

proc makeRefContract(): PayloadContract =
  let res = payloadContractFromJson(%*{
    "type": "object",
    "required": {"content": {"type": "string"}}
  })
  doAssert res.ok, res.message
  result = res.contract

proc makeValidChildGraph(id: string = "child_g", subSlot: string = "c_out"): GraphDef =
  var cb = newGraphBuilder(id, "Child Graph", maxSteps = 12)
  cb.addSlot("parent_in", stString, defaultValue = newJNull())
  cb.addSlot(subSlot, stString, defaultValue = newJNull())
  cb.addSlot("internal_tmp", stString, defaultValue = %"secret")
  cb.addChannel("ch_c", csDirect)
  cb.addNode(NodeDef(id: NodeId("cs"), category: ncStart, factoryId: "start"))
  cb.addNode(NodeDef(
    id: NodeId("c_worker"),
    category: ncLlm,
    factoryId: "llm",
    roleId: "architect",
    reads: @[SlotId("parent_in"), SlotId("internal_tmp")],
    writes: @[SlotId(subSlot)],
    config: %*{"outputSlot": subSlot, "promptTemplate": "{{parent_in}}"}
  ))
  cb.addNode(NodeDef(id: NodeId("ce"), category: ncEnd, factoryId: "end"))
  cb.addEdge("ce1", "cs", "c_worker", mkControl, "ch_c")
  cb.addEdge("ce2", "c_worker", "ce", mkData, "ch_c", slotId = some(SlotId(subSlot)))
  result = cb.build()

suite "C8 GraphBuilder, Subgraph Isolation Validation & Resume Hooks":
  test "AC8.1: GraphBuilder canonical JSON matches decoded JSON byte-for-byte":
    var b = newGraphBuilder("c8_builder_ref", "C8 Builder Canonical Reference", maxSteps = 16)
    # Add in reverse/scrambled order to verify deterministic sorting (R12)
    b.addSlot(SlotDecl(id: SlotId("prompt"), slotType: stString, required: false, defaultValue: %""))
    b.addSlot(SlotDecl(id: SlotId("out_a"), slotType: stString, required: false, defaultValue: newJNull()))
    b.addChannel(ChannelDef(id: ChannelId("ch_direct"), semantics: csDirect, capacity: 0,
      allowedKinds: @[mkControl, mkData, mkError], meta: newJObject()))
    b.addNode(NodeDef(id: NodeId("end"), category: ncEnd, factoryId: "core.end"))
    b.addNode(NodeDef(
      id: NodeId("worker"), category: ncLlm, factoryId: "role.llm", roleId: "architect",
      interlocutorId: InterlocutorId("architect"), reads: @[SlotId("prompt")], writes: @[SlotId("out_a")],
      config: %*{"promptTemplate": "Analyze: {{prompt}}", "outputSlot": "out_a"},
      payloadContract: some(makeRefContract())
    ))
    b.addNode(NodeDef(id: NodeId("start"), category: ncStart, factoryId: "core.start"))
    b.addEdge(EdgeDef(id: EdgeId("e2"), fromNode: NodeId("worker"), toNode: NodeId("end"),
      kind: mkData, channelId: ChannelId("ch_direct"), slotId: some(SlotId("out_a")),
      payloadContract: some(makeRefContract())))
    b.addEdge(EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("worker"),
      kind: mkControl, channelId: ChannelId("ch_direct")))

    let builtRes = b.buildValidated()
    check(builtRes.issues.len == 0)
    check(builtRes.graph.entryNode == NodeId("start"))
    let builtStr = b.toCanonicalJsonString(prettyMode = true)

    let refJson = %*{
      "schemaVersion": "1.1",
      "id": "c8_builder_ref",
      "name": "C8 Builder Canonical Reference",
      "entryNode": "start",
      "maxSteps": 16,
      "conflictPolicy": "fail_closed",
      "slots": [
        {"id": "prompt", "slotType": "string", "required": false, "defaultValue": "", "conflictPolicy": nil},
        {"id": "out_a", "slotType": "string", "required": false, "defaultValue": nil, "conflictPolicy": nil}
      ],
      "channels": [
        {"id": "ch_direct", "semantics": "direct", "capacity": 0, "allowedKinds": ["control", "data", "error"], "meta": {}}
      ],
      "nodes": [
        {"id": "start", "category": "start", "factoryId": "core.start", "config": {}, "meta": {}},
        {
          "id": "worker", "category": "llm", "factoryId": "role.llm", "roleId": "architect",
          "interlocutorId": "architect", "reads": ["prompt"], "writes": ["out_a"],
          "config": {"outputSlot": "out_a", "promptTemplate": "Analyze: {{prompt}}"},
          "payloadContract": {"type": "object", "required": {"content": {"type": "string"}}},
          "meta": {}
        },
        {"id": "end", "category": "end", "factoryId": "core.end", "config": {}, "meta": {}}
      ],
      "edges": [
        {"id": "e1", "fromNode": "start", "toNode": "worker", "kind": "control", "channelId": "ch_direct", "meta": {}},
        {
          "id": "e2", "fromNode": "worker", "toNode": "end", "kind": "data", "channelId": "ch_direct",
          "slotId": "out_a", "payloadContract": {"type": "object", "required": {"content": {"type": "string"}}}, "meta": {}
        }
      ],
      "meta": {}
    }
    let dec = graphFromJson(refJson)
    check(dec.issue.isNone)
    let decodedStr = toCanonicalJsonString(graphToJson(dec.graph), prettyMode = true)
    check(builtStr == decodedStr)

  test "GraphBuilder setters, initGraphBuilder, and addSubgraphNode":
    var b = initGraphBuilder("parent_b", "Parent Builder", maxSteps = 8)
    b.setMaxSteps(20)
    b.setConflictPolicy(cpNodeIdOrder)
    b.setMeta(%*{"env": "test"})
    b.addSlot("parent_in", stString, defaultValue = %"hi")
    b.addSlot("parent_out", stString, defaultValue = newJNull())
    b.addChannel("ch", csDirect)
    b.addNode(NodeDef(id: NodeId("s0"), category: ncStart, factoryId: "start"))
    b.addNode(NodeDef(id: NodeId("s1"), category: ncStart, factoryId: "start"))
    b.setEntryNode("s1")
    let childG = makeValidChildGraph("child_iso", "parent_out")
    b.addSubgraphNode("sub_n", "Sub Node", "sub_iso", childG,
      reads = @[SlotId("parent_in")], writes = @[SlotId("parent_out")],
      allowBudgetOverrun = true, maxBudgetEur = 1.5)
    b.addNode(NodeDef(id: NodeId("e0"), category: ncEnd, factoryId: "end"))
    b.addEdge("e1", "s1", "sub_n", mkControl, "ch")
    b.addEdge("e2", "sub_n", "e0", mkData, "ch", slotId = some(SlotId("parent_out")))

    let g = b.buildGraph()
    check(g.entryNode == NodeId("s1"))
    check(g.maxSteps == 20)
    check(g.conflictPolicy == cpNodeIdOrder)
    check(g.meta["env"].getStr() == "test")
    check(validateFull(g, false, @[]).ok)

    var badB = newGraphBuilder("bad_g", "Bad", maxSteps = 0)
    badB.addNode(NodeDef(id: NodeId("e0"), category: ncEnd, factoryId: "end"))
    check(badB.validate().len >= 2)

  test "validateSubgraphs: rejects empty subgraphId when subgraphId or graph key present, preserves v1 subgraph":
    var b = newGraphBuilder("p_empty_id", "Empty SubId", maxSteps = 12)
    b.addChannel("ch", csDirect)
    b.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    b.addNode(NodeDef(
      id: NodeId("sub"), category: ncSubgraph, factoryId: "subgraph",
      config: %*{"subgraphId": "", "graph": graphToJson(makeValidChildGraph())}
    ))
    b.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    b.addEdge("e1", "s", "sub", mkControl, "ch")
    b.addEdge("e2", "sub", "e", mkControl, "ch")
    let issuesEmpty = validateFull(b.build(), false, @[]).issues
    check(issuesEmpty.len > 0)
    var sawEmpty = false
    for iss in issuesEmpty:
      if iss.code == "errEmptySubgraphId":
        sawEmpty = true
    check(sawEmpty)

    # Missing subgraphId with "graph" key -> rejected
    var gMissingId = b.build()
    gMissingId.nodes[2].config.delete("subgraphId")
    let issuesMissing = validateFull(gMissingId, false, @[]).issues
    var sawMissingForGraph = false
    for iss in issuesMissing:
      if iss.code == "errEmptySubgraphId":
        sawMissingForGraph = true
    check(sawMissingForGraph)

    # v1 "subgraph" key omitting "subgraphId" -> allowed
    var v1B = newGraphBuilder("p_v1", "V1 Legacy Sub", maxSteps = 12)
    v1B.addSlot("parent_in", stString)
    v1B.addSlot("c_out", stString)
    v1B.addChannel("ch", csDirect)
    v1B.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    v1B.addNode(NodeDef(
      id: NodeId("sub"), category: ncSubgraph, factoryId: "subgraph",
      reads: @[SlotId("parent_in")], writes: @[SlotId("c_out")],
      config: %*{"subgraph": graphToJson(makeValidChildGraph())}
    ))
    v1B.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    v1B.addEdge("e1", "s", "sub", mkControl, "ch")
    v1B.addEdge("e2", "sub", "e", mkControl, "ch")
    check(validateFull(v1B.build(), false, @[]).ok)

  test "validateSubgraphs: rejects cyclic subgraphId and invalid child graph, allows siblings":
    var innerB = newGraphBuilder("c_cyc", "Inner Cyclic", maxSteps = 8)
    innerB.addChannel("ch", csDirect)
    innerB.addNode(NodeDef(id: NodeId("cs"), category: ncStart, factoryId: "start"))
    innerB.addNode(NodeDef(
      id: NodeId("rec"), category: ncSubgraph, factoryId: "subgraph",
      config: %*{"subgraphId": "cyc_id"}
    ))
    innerB.addNode(NodeDef(id: NodeId("ce"), category: ncEnd, factoryId: "end"))
    innerB.addEdge("ce1", "cs", "rec", mkControl, "ch")
    innerB.addEdge("ce2", "rec", "ce", mkControl, "ch")

    var cycB = newGraphBuilder("p_cyc", "Outer Cyclic", maxSteps = 16)
    cycB.addChannel("ch", csDirect)
    cycB.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    cycB.addSubgraphNode("sub", "Sub", "cyc_id", innerB.build())
    cycB.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    cycB.addEdge("e1", "s", "sub", mkControl, "ch")
    cycB.addEdge("e2", "sub", "e", mkControl, "ch")
    let cycRes = validateFull(cycB.build(), false, @[])
    check(not cycRes.ok)
    var sawCyc = false
    for iss in cycRes.issues:
      if iss.code == "errCyclicSubgraph":
        sawCyc = true
    check(sawCyc)

    # Child graph missing ncStart -> rejected recursively
    var noStartChild = newGraphBuilder("c_ns", "No Start", maxSteps = 8)
    noStartChild.addChannel("ch", csDirect)
    noStartChild.addNode(NodeDef(id: NodeId("ce"), category: ncEnd, factoryId: "end"))
    var pNsB = newGraphBuilder("p_ns", "Parent No Start", maxSteps = 16)
    pNsB.addChannel("ch", csDirect)
    pNsB.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    pNsB.addSubgraphNode("sub", "Sub", "sub_ns", noStartChild.build())
    pNsB.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    pNsB.addEdge("e1", "s", "sub", mkControl, "ch")
    pNsB.addEdge("e2", "sub", "e", mkControl, "ch")
    let nsRes = validateFull(pNsB.build(), false, @[])
    check(not nsRes.ok)
    var sawNoStart = false
    for iss in nsRes.issues:
      if iss.code == "errMissingStartNode":
        sawNoStart = true
    check(sawNoStart)

    # Two sibling ncSubgraph nodes referencing same registered subgraphId -> allowed
    var sibB = newGraphBuilder("p_sib", "Siblings", maxSteps = 16)
    sibB.addChannel("ch", csDirect)
    sibB.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    sibB.addNode(NodeDef(id: NodeId("sub_a"), category: ncSubgraph, factoryId: "subgraph", config: %*{"subgraphId": "shared_id"}))
    sibB.addNode(NodeDef(id: NodeId("sub_b"), category: ncSubgraph, factoryId: "subgraph", config: %*{"subgraphId": "shared_id"}))
    sibB.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    sibB.addEdge("e1", "s", "sub_a", mkControl, "ch")
    sibB.addEdge("e2", "sub_a", "sub_b", mkControl, "ch")
    sibB.addEdge("e3", "sub_b", "e", mkControl, "ch")
    check(validateFull(sibB.build(), false, @[]).ok)

  test "validateSubgraphs: rejects namespace collision, cross-namespace parent/child access, and invalid budget/joinPolicy":
    # 1. Parent slot starting with sub_iso:: -> errSubgraphNamespaceCollision
    var colB = newGraphBuilder("p_col", "Collision", maxSteps = 16)
    colB.addSlot("parent_in", stString)
    colB.addSlot("c_out", stString)
    colB.addSlot("sub_iso::collide", stString)
    colB.addChannel("ch", csDirect)
    colB.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    colB.addSubgraphNode("sub", "Sub", "sub_iso", makeValidChildGraph(),
      reads = @[SlotId("parent_in")], writes = @[SlotId("c_out")])
    colB.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    colB.addEdge("e1", "s", "sub", mkControl, "ch")
    colB.addEdge("e2", "sub", "e", mkControl, "ch")
    let colRes = validateFull(colB.build(), false, @[])
    check(not colRes.ok)
    var sawCol = false
    for iss in colRes.issues:
      if iss.code == "errSubgraphNamespaceCollision":
        sawCol = true
    check(sawCol)

    # 2. Non-subNode parent node reading sub_iso::internal_tmp -> errSubgraphCrossNamespaceAccess
    var cpB = newGraphBuilder("p_cross", "Cross Parent", maxSteps = 16)
    cpB.addSlot("parent_in", stString)
    cpB.addSlot("c_out", stString)
    cpB.addChannel("ch", csDirect)
    cpB.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    cpB.addSubgraphNode("sub", "Sub", "sub_iso", makeValidChildGraph(),
      reads = @[SlotId("parent_in")], writes = @[SlotId("c_out")])
    cpB.addNode(NodeDef(id: NodeId("sneaky"), category: ncLlm, factoryId: "llm",
      reads: @[SlotId("sub_iso::internal_tmp")]))
    cpB.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    cpB.addEdge("e1", "s", "sub", mkControl, "ch")
    cpB.addEdge("e2", "sub", "sneaky", mkControl, "ch")
    cpB.addEdge("e3", "sneaky", "e", mkControl, "ch")
    let cpRes = validateFull(cpB.build(), false, @[])
    check(not cpRes.ok)
    var sawCrossParent = false
    for iss in cpRes.issues:
      if iss.code == "errSubgraphCrossNamespaceAccess":
        sawCrossParent = true
    check(sawCrossParent)

    # 3. Child node reading parent_secret not in child slots or subNode reads -> errSubgraphCrossNamespaceAccess
    var badChild = makeValidChildGraph()
    badChild.nodes[1].reads.add(SlotId("parent_secret"))
    var ccB = newGraphBuilder("p_cross_c", "Cross Child", maxSteps = 16)
    ccB.addSlot("parent_in", stString)
    ccB.addSlot("c_out", stString)
    ccB.addSlot("parent_secret", stString)
    ccB.addChannel("ch", csDirect)
    ccB.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    ccB.addSubgraphNode("sub", "Sub", "sub_iso", badChild,
      reads = @[SlotId("parent_in")], writes = @[SlotId("c_out")])
    ccB.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    ccB.addEdge("e1", "s", "sub", mkControl, "ch")
    ccB.addEdge("e2", "sub", "e", mkControl, "ch")
    let ccRes = validateFull(ccB.build(), false, @[])
    check(not ccRes.ok)
    var sawCrossChild = false
    for iss in ccRes.issues:
      if iss.code == "errSubgraphCrossNamespaceAccess":
        sawCrossChild = true
    check(sawCrossChild)

    # 4. Invalid budget (> 10.0) & joinPolicy ("majority") -> rejected
    var badCfgB = newGraphBuilder("p_bad_cfg", "Bad Cfg", maxSteps = 16)
    badCfgB.addSlot("parent_in", stString)
    badCfgB.addSlot("c_out", stString)
    badCfgB.addChannel("ch", csDirect)
    badCfgB.addNode(NodeDef(id: NodeId("s"), category: ncStart, factoryId: "start"))
    badCfgB.addNode(NodeDef(
      id: NodeId("sub"), category: ncSubgraph, factoryId: "subgraph",
      reads: @[SlotId("parent_in")], writes: @[SlotId("c_out")],
      config: %*{
        "subgraphId": "sub_cfg",
        "allowBudgetOverrun": "yes",
        "maxBudgetEur": 25.0,
        "joinPolicy": "majority",
        "graph": graphToJson(makeValidChildGraph())
      }
    ))
    badCfgB.addNode(NodeDef(id: NodeId("e"), category: ncEnd, factoryId: "end"))
    badCfgB.addEdge("e1", "s", "sub", mkControl, "ch")
    badCfgB.addEdge("e2", "sub", "e", mkControl, "ch")
    let cfgIssues = validateFull(badCfgB.build(), false, @[]).issues
    var codes: seq[string] = @[]
    for iss in cfgIssues:
      codes.add(iss.code)
    check("errInvalidSubgraphConfig" in codes)
    check("errInvalidSubgraphBudget" in codes)
    check("errInvalidJoinPolicy" in codes)

  test "State/Resume hooks: NodeContext/NodeOutcome fields & shouldInterruptAt point:nodeId":
    let ctx = NodeContext(
      runId: RunId("r1"),
      step: 1,
      resumeSubgraphCheckpoint: some(%*{"step": 2}),
      interruptAt: "post_barrier:rs_a",
      injectFault: "post_barrier:rs_a"
    )
    check(ctx.resumeSubgraphCheckpoint.isSome)
    check(ctx.interruptAt == "post_barrier:rs_a")
    check(ctx.injectFault == "post_barrier:rs_a")

    let outc = NodeOutcome(
      subgraphCheckpoint: some(%*{"subgraphId": "sub1"}),
      subgraphInterrupted: true
    )
    check(outc.subgraphCheckpoint.isSome)
    check(outc.subgraphInterrupted)

    check(shouldInterruptAt("post_barrier", "post_barrier"))
    check(not shouldInterruptAt("post_barrier", "pre_barrier"))
    check(shouldInterruptAt("post_barrier:rs_a", "post_barrier", @[NodeId("rs_a")]))
    check(shouldInterruptAt("post_barrier:rs_a", "post_barrier", 2, true, @[NodeId("rs_b"), NodeId("rs_a")]))
    check(not shouldInterruptAt("post_barrier:rs_a", "post_barrier", @[NodeId("rs_b")]))
    check(not shouldInterruptAt("post_barrier:rs_a", "post_barrier", @[]))
    check(not shouldInterruptAt("post_barrier:rs_a", "pre_barrier", @[NodeId("rs_a")]))
    check(not shouldInterruptAt("post_barrier:", "post_barrier", @[NodeId("")]))
    check(not shouldInterruptAt("post_barrier:rs_a", "post_barrier", 1, false, @[NodeId("rs_a")]))
    check(not shouldInterruptAt("post_barrier:rs_a", "post_barrier", -1, true, @[NodeId("rs_a")]))
    check(not shouldInterruptAt("unknown:rs_a", "unknown", @[NodeId("rs_a")]))
