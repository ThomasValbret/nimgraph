## Tests statiques et contrats de base du noyau autonome (T1, T2, T4, T5, T6, I3).
import std/[unittest, json, options, strutils]
import ids, types, state, graph, validate, trace, checkpoint

proc testCoreT1*() =
  ## Vérifie l'absence d'héritage et d'imports interdits dans les 47 fichiers du noyau.
  const coreFiles = [
    staticRead("../src/core/ids.nim"),
    staticRead("../src/core/types.nim"),
    staticRead("../src/core/types_enums.nim"),
    staticRead("../src/core/types_model.nim"),
    staticRead("../src/core/types_ports.nim"),
    staticRead("../src/core/types_codec.nim"),
    staticRead("../src/core/delta.nim"),
    staticRead("../src/core/state.nim"),
    staticRead("../src/core/graph_codec.nim"),
    staticRead("../src/core/graph.nim"),
    staticRead("../src/core/validate.nim"),
    staticRead("../src/core/trace.nim"),
    staticRead("../src/core/checkpoint.nim"),
    staticRead("../src/core/runtime.nim"),
    staticRead("../src/core/runtime_types.nim"),
    staticRead("../src/core/runtime_exec.nim"),
    staticRead("../src/core/runtime_support.nim"),
    staticRead("../src/core/direct_router.nim"),
    staticRead("../src/core/replay.nim"),
    staticRead("../src/core/run_state.nim"),
    staticRead("../src/core/run_events.nim"),
    staticRead("../src/core/run_deliver.nim"),
    staticRead("../src/core/run_stage_idle.nim"),
    staticRead("../src/core/run_stage_prep.nim"),
    staticRead("../src/core/run_stage_outcomes.nim"),
    staticRead("../src/core/run_stage_commit.nim"),
    staticRead("../src/core/payload_schema.nim"),
    staticRead("../src/core/payload.nim"),
    staticRead("../src/core/lease.nim"),
    staticRead("../src/core/resume_fragility.nim"),
    staticRead("../src/core/resume_snapshot.nim"),
    staticRead("../src/core/resume_validate.nim"),
    staticRead("../src/core/resume.nim"),
    staticRead("../src/core/accounting.nim"),
    staticRead("../src/core/events_codec.nim"),
    staticRead("../src/core/events_timeline.nim"),
    staticRead("../src/core/events_sinks.nim"),
    staticRead("../src/core/events.nim"),
    staticRead("../src/core/joins_policy.nim"),
    staticRead("../src/core/joins_coord.nim"),
    staticRead("../src/core/joins_codec.nim"),
    staticRead("../src/core/joins.nim"),
    staticRead("../src/core/builder.nim"),
    staticRead("../src/core/subgraph_val.nim"),
    staticRead("../src/core/condition.nim"),
    staticRead("../src/core/condition_val.nim"),
    staticRead("../src/core/human.nim")
  ]
  const forbiddenTokens = [
    "of RootObj", "of CatchableError", "of Exception"
  ]
  const forbiddenModules = [
    "os", "times", "random", "httpclient", "envvars", "threadpool",
    "channels", "llm", "tools", "store", "roles", "motifs", "cli"
  ]
  for src in coreFiles:
    for pat in forbiddenTokens:
      check(not src.contains(pat))
    for line in src.splitLines():
      let trimmed = line.strip()
      if trimmed.startsWith("import ") or trimmed.startsWith("from "):
        for modName in forbiddenModules:
          check(not trimmed.contains("/" & modName))
          check(not trimmed.contains(" " & modName))

proc testCoreT2*() =
  ## Vérifie les IDs distincts, les énumérations fermées et l'immutabilité de State.
  check(not compiles(NodeId("a") == EdgeId("a")))
  check(not compiles(SlotId("a") == ChannelId("a")))
  check(not compiles(RunId("a") == InterlocutorId("a")))
  check(ord(high(NodeCategory)) == 7)
  check(ord(high(ErrorKind)) == 8)
  check(ord(high(MessageKind)) == 3)
  check(ord(high(ChannelSemantics)) == 4)

  let decls = @[SlotDecl(id: SlotId("k"), slotType: stInt)]
  let initRes = newState(decls)
  check(initRes.err.isNone)
  var st = initRes.state
  check(st.version() == 0)
  check(not compiles(st.slots["k"] = newJInt(1)))
  check(not compiles(st.version = 10))
  check(not compiles(st.declared = @[]))

proc testCoreT4T5*() =
  ## Vérifie la validation stricte de schemaVersion et le JSON canonique déterministe.
  let decls = @[SlotDecl(id: SlotId("z"), slotType: stInt), SlotDecl(id: SlotId("a"), slotType: stString)]
  check(stateFromJson(%*{"slots": {"a": "hi"}, "version": 0}, decls).err.isSome)
  check(stateFromJson(%*{"schemaVersion": "99.0", "slots": {"a": "hi"}, "version": 0}, decls).err.isSome)
  check(stateFromJson(%*{"schemaVersion": "1.0", "slots": {"a": "hi"}}, decls).err.isSome)
  check(stateFromJson(%*{"schemaVersion": "1.0", "slots": {"a": "hi"}, "version": "0"}, decls).err.isSome)

  # Strict fail-closed JSON type checks across all decoders
  check(channelDefFromJson(%*{"id": "c", "semantics": "direct", "capacity": "ten"}).issue.isSome)
  check(nodeDefFromJson(%*{"id": "n", "category": "llm", "reads": "not_arr"}).issue.isSome)
  check(nodeDefFromJson(%*{"id": "n", "category": "llm", "reads": [123]}).issue.isSome)
  check(nodeDefFromJson(%*{"id": "n", "category": "llm", "writes": [true]}).issue.isSome)
  check(nodeDefFromJson(%*{"id": "n", "category": "llm", "factoryId": 42}).issue.isSome)
  check(edgeDefFromJson(%*{"id": "e", "fromNode": "a", "toNode": "b", "kind": "control", "channelId": "c", "slotId": 123}).issue.isSome)
  check(edgeDefFromJson(%*{"id": "e", "fromNode": "a", "toNode": "b", "kind": "control", "channelId": "c", "isErrorEdge": "yes"}).issue.isSome)
  check(slotDeclFromJson(%*{"id": "s", "required": "yes"}).issue.isSome)
  check(slotDeclFromJson(%*{"id": "s", "conflictPolicy": 9}).issue.isSome)
  let rtDeclSome = SlotDecl(id: SlotId("s1"), slotType: stInt, conflictPolicy: some(cpNodeIdOrder))
  let rtDeclNone = SlotDecl(id: SlotId("s2"), slotType: stString)
  check(slotDeclFromJson(slotDeclToJson(rtDeclSome)).decl.conflictPolicy == some(cpNodeIdOrder))
  check(slotDeclFromJson(slotDeclToJson(rtDeclNone)).decl.conflictPolicy.isNone)
  check(graphFromJson(%*{"schemaVersion": "1.0", "id": "g", "nodes": [], "edges": [], "channels": [], "maxSteps": "10"}).issue.isSome)
  check(traceFromJson(%*{
    "schemaVersion": "1.0", "runId": "r", "graphId": "g", "status": "completed",
    "records": [], "initialState": {}, "finalState": {}, "error": "corrupted"
  }).issue.isSome)
  check(traceFromJson(%*{
    "schemaVersion": "1.0", "runId": "r", "graphId": "g", "status": "completed",
    "records": [], "initialState": {}, "finalState": {}, "infoEvents": "bad"
  }).issue.isSome)
  check(traceRecordFromJson(%*{"seq": 1, "step": 0, "kind": "run_start", "timestampMs": "bad"}).issue.isSome)
  check(checkpointFromJson(%*{
    "schemaVersion": "1.0", "runId": "r", "graphId": "g", "step": 0,
    "status": "running", "state": {}, "readyNodes": [], "nextSeq": "bad"
  }).issue.isSome)
  check(envelopeFromJson(%*{
    "schemaVersion": "1.0", "id": "m", "kind": "control", "channelId": "c",
    "fromNode": "a", "step": "not_int"
  }).issue.isSome)
  check(envelopeFromJson(%*{
    "schemaVersion": "1.0", "id": "m", "kind": "control", "channelId": "c",
    "fromNode": "a", "toNode": 999
  }).issue.isSome)
  check(deltaFromJson(%*{"slotId": "s", "op": "set", "sourceNode": "n", "step": "x"}).issue.isSome)
  check(runtimeErrorFromJson(%*{"kind": "node", "step": "x"}).issue.isSome)
  check(infoEventFromJson(%*{"seq": 1, "timestampMs": 1, "kind": "status", "text": "ok", "nodeId": 7}).issue.isSome)

  let badVerGraph = %*{"schemaVersion": "2.0", "id": "g", "nodes": [], "edges": [], "channels": []}
  check(graphFromJson(badVerGraph).issue.isSome)
  check(traceFromJson(%*{"schemaVersion": "0.9"}).issue.isSome)
  check(checkpointFromJson(%*{"schemaVersion": "bad"}).issue.isSome)
  check(envelopeFromJson(%*{"schemaVersion": "bad"}).issue.isSome)

  let g1 = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "g1",
    name: "demo",
    entryNode: NodeId("start"),
    maxSteps: 10,
    conflictPolicy: cpNodeIdOrder,
    slots: decls,
    channels: @[
      ChannelDef(id: ChannelId("c2"), semantics: csDirect),
      ChannelDef(id: ChannelId("c1"), semantics: csBroadcast)
    ],
    nodes: @[
      NodeDef(id: NodeId("end"), category: ncEnd),
      NodeDef(id: NodeId("start"), category: ncStart)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("end"),
        kind: mkControl, channelId: ChannelId("c1"))
    ],
    meta: %*{"z": 1, "a": {"d": 4, "b": 2}}
  )
  let g2 = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "g1",
    name: "demo",
    entryNode: NodeId("start"),
    maxSteps: 10,
    conflictPolicy: cpNodeIdOrder,
    slots: @[decls[1], decls[0]],
    channels: @[g1.channels[1], g1.channels[0]],
    nodes: @[g1.nodes[1], g1.nodes[0]],
    edges: g1.edges,
    meta: %*{"a": {"b": 2, "d": 4}, "z": 1}
  )
  let s1 = toCanonicalJsonString(graphToJson(g1))
  let s2 = toCanonicalJsonString(graphToJson(g2))
  check(s1 == s2)
  let decoded = graphFromJson(parseJson(s1))
  check(decoded.issue.isNone)
  check(toCanonicalJsonString(graphToJson(decoded.graph)) == s1)

proc testCoreT6*() =
  ## Vérifie la validation statique V1-V8 et l'interdiction de mkInfo sur canaux.
  let validG = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "g_ok",
    entryNode: NodeId("s"),
    maxSteps: 5,
    channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
    nodes: @[
      NodeDef(id: NodeId("s"), category: ncStart),
      NodeDef(id: NodeId("e"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("s"), toNode: NodeId("e"),
        kind: mkControl, channelId: ChannelId("ch"))
    ]
  )
  check(validateGraph(validG).ok)

  var cycleG = validG
  cycleG.nodes.add(NodeDef(id: NodeId("mid"), category: ncRouter, factoryId: "r"))
  cycleG.edges = @[
    EdgeDef(id: EdgeId("e1"), fromNode: NodeId("s"), toNode: NodeId("mid"), kind: mkControl, channelId: ChannelId("ch")),
    EdgeDef(id: EdgeId("e2"), fromNode: NodeId("mid"), toNode: NodeId("mid"), kind: mkControl, channelId: ChannelId("ch")),
    EdgeDef(id: EdgeId("e3"), fromNode: NodeId("mid"), toNode: NodeId("e"), kind: mkControl, channelId: ChannelId("ch"))
  ]
  let cycRes = validateGraph(cycleG)
  check(cycRes.ok)
  check(cycRes.hasCycles)

  var zeroSteps = validG
  zeroSteps.maxSteps = 0
  check(not validateGraph(zeroSteps).ok)

  var infoEdgeG = validG
  infoEdgeG.edges[0].kind = mkInfo
  check(not validateGraph(infoEdgeG).ok)

  var infoChG = validG
  infoChG.channels[0].allowedKinds = @[mkControl, mkInfo]
  check(not validateGraph(infoChG).ok)

  var strictG = validG
  strictG.nodes.add(NodeDef(id: NodeId("w"), category: ncLlm, factoryId: "llm"))
  check(not validateGraph(strictG, strictErrorPaths = true).ok)

  # V8: missing factoryId on executable node
  var missingFacG = validG
  missingFacG.nodes.add(NodeDef(id: NodeId("noFac"), category: ncLlm, factoryId: ""))
  let v8Res = validateGraph(missingFacG)
  check(not v8Res.ok)
  check(v8Res.issues[0].clause == "V8")
  check(v8Res.issues[0].code == "errMissingFactoryId")

  # V7: isErrorEdge=true with kind != mkError rejected and errorEdgesFrom aligned
  var badErrEdgeG = validG
  badErrEdgeG.nodes.add(NodeDef(id: NodeId("worker"), category: ncLlm, factoryId: "w"))
  badErrEdgeG.edges.add(EdgeDef(id: EdgeId("badErr"), fromNode: NodeId("worker"),
    toNode: NodeId("e"), kind: mkControl, channelId: ChannelId("ch"), isErrorEdge: true))
  let v7Res = validateGraph(badErrEdgeG)
  check(not v7Res.ok)
  var sawInvalidErrEdge = false
  for iss in v7Res.issues:
    if iss.code == "errInvalidErrorEdge":
      sawInvalidErrEdge = true
  check(sawInvalidErrEdge)
  check(badErrEdgeG.errorEdgesFrom(NodeId("worker")).len == 0)

  # Cycle detection runs even when startNodes.len == 0
  let noStartCycleG = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "no_start_cycle",
    maxSteps: 5,
    channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
    nodes: @[
      NodeDef(id: NodeId("a"), category: ncLlm, factoryId: "f"),
      NodeDef(id: NodeId("b"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("a"), toNode: NodeId("a"),
        kind: mkControl, channelId: ChannelId("ch")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("a"), toNode: NodeId("b"),
        kind: mkControl, channelId: ChannelId("ch"))
    ]
  )
  let noStartRes = validateGraph(noStartCycleG)
  check(not noStartRes.ok)
  check(noStartRes.hasCycles)
