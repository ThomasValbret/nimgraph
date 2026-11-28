## Suite de tests autonome du noyau (T1-T6, T8, I3).
import std/[unittest, json, options, strutils, locks]
import ids, types, delta, state, graph, validate, trace, checkpoint, runtime

suite "Core Standalone (I3, T1-T6, T8)":
  test "T1: static audit of forbidden imports and zero inheritance":
    const coreFiles = [
      staticRead("../src/core/ids.nim"),
      staticRead("../src/core/types.nim"),
      staticRead("../src/core/delta.nim"),
      staticRead("../src/core/state.nim"),
      staticRead("../src/core/graph.nim"),
      staticRead("../src/core/validate.nim"),
      staticRead("../src/core/trace.nim"),
      staticRead("../src/core/checkpoint.nim"),
      staticRead("../src/core/runtime.nim")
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

  test "T2: distinct IDs, closed enums, and compile-time State immutability":
    check(not compiles(NodeId("a") == EdgeId("a")))
    check(not compiles(SlotId("a") == ChannelId("a")))
    check(not compiles(RunId("a") == InterlocutorId("a")))
    check(ord(high(NodeCategory)) == 6)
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

  test "T3: delta mutations, isolation, and conflict policies":
    let decls = @[
      SlotDecl(id: SlotId("count"), slotType: stInt, required: true, defaultValue: newJInt(1)),
      SlotDecl(id: SlotId("metaObj"), slotType: stJsonObject, required: false),
      SlotDecl(id: SlotId("items"), slotType: stJsonArray, required: false),
      SlotDecl(id: SlotId("shared"), slotType: stString, required: false)
    ]
    let initRes = newState(decls)
    check(initRes.err.isNone)
    var st = initRes.state
    check(st.version() == 1)
    check(st.getSlot(SlotId("count")).get().getInt() == 1)

    # Clone isolation
    var leaked = st.getSlot(SlotId("count")).get()
    leaked = newJInt(999)
    check(st.getSlot(SlotId("count")).get().getInt() == 1)

    # Merge object & append array
    let rMerge1 = applyDelta(st, Delta(sourceNode: NodeId("n1"), slotId: SlotId("metaObj"),
      op: doMergeObject, value: %*{"b": 2}))
    let rMerge2 = applyDelta(st, Delta(sourceNode: NodeId("n1"), slotId: SlotId("metaObj"),
      op: doMergeObject, value: %*{"a": 1}))
    let rAppend = applyDelta(st, Delta(sourceNode: NodeId("n1"), slotId: SlotId("items"),
      op: doAppend, value: %"x"))
    check(rMerge1.ok and rMerge2.ok and rAppend.ok)
    check(toCanonicalJsonString(st.getSlot(SlotId("metaObj")).get()) == """{"a":1,"b":2}""")
    check(st.getSlot(SlotId("items")).get().len == 1)

    # Fail closed on undeclared slot, type mismatch, and required slot delete (atomic rollback)
    let beforeVer = st.version()
    let badBatch = applyDeltas(st, @[
      Delta(sourceNode: NodeId("n1"), seqInNode: 0, slotId: SlotId("shared"), op: doSet, value: %"ok"),
      Delta(sourceNode: NodeId("n1"), seqInNode: 1, slotId: SlotId("count"), op: doDelete)
    ], cpFailClosed)
    check(not badBatch.ok)
    check(badBatch.error.get().code == "errRequiredSlotDelete")
    check(st.version() == beforeVer)
    check(not st.hasSlot(SlotId("shared")))

    let badType = applyDelta(st, Delta(sourceNode: NodeId("n1"), slotId: SlotId("count"),
      op: doSet, value: %"not_an_int"))
    check(not badType.ok)
    check(badType.error.get().code == "errSlotTypeMismatch")

    let undeclared = applyDelta(st, Delta(sourceNode: NodeId("n1"), slotId: SlotId("ghost"),
      op: doSet, value: %1))
    check(not undeclared.ok)
    check(undeclared.error.get().code == "errUndeclaredSlot")

    # ConflictPolicy: cpFailClosed vs cpNodeIdOrder
    let conflictDeltas = @[
      Delta(sourceNode: NodeId("nodeB"), seqInNode: 0, slotId: SlotId("shared"), op: doSet, value: %"fromB"),
      Delta(sourceNode: NodeId("nodeA"), seqInNode: 0, slotId: SlotId("shared"), op: doSet, value: %"fromA")
    ]
    let fcRes = applyDeltas(st, conflictDeltas, cpFailClosed)
    check(not fcRes.ok)
    check(fcRes.error.get().code == "errConcurrentSlotConflict")
    check(not st.hasSlot(SlotId("shared")))

    var st1 = cloneState(st)
    var st2 = cloneState(st)
    let ordRes1 = applyDeltas(st1, conflictDeltas, cpNodeIdOrder)
    let ordRes2 = applyDeltas(st2, @[conflictDeltas[1], conflictDeltas[0]], cpNodeIdOrder)
    check(ordRes1.ok and ordRes2.ok)
    check(st1.getSlot(SlotId("shared")).get().getStr() == "fromB")
    check(st2.getSlot(SlotId("shared")).get().getStr() == "fromB")

    # SlotDecl.conflictPolicy overrides graph-level conflictPolicy
    let overrideDecls = @[
      SlotDecl(id: SlotId("strictSlot"), slotType: stString, conflictPolicy: some(cpFailClosed)),
      SlotDecl(id: SlotId("looseSlot"), slotType: stString, conflictPolicy: some(cpNodeIdOrder)),
      SlotDecl(id: SlotId("inheritSlot"), slotType: stString)
    ]
    var ovSt = newState(overrideDecls).state
    let strictFail = applyDeltas(ovSt, @[
      Delta(sourceNode: NodeId("n1"), seqInNode: 0, slotId: SlotId("strictSlot"), op: doSet, value: %"a"),
      Delta(sourceNode: NodeId("n2"), seqInNode: 0, slotId: SlotId("strictSlot"), op: doSet, value: %"b")
    ], cpNodeIdOrder)
    check(not strictFail.ok)
    check(strictFail.error.get().code == "errConcurrentSlotConflict")

    let looseOk = applyDeltas(ovSt, @[
      Delta(sourceNode: NodeId("n2"), seqInNode: 0, slotId: SlotId("looseSlot"), op: doSet, value: %"b"),
      Delta(sourceNode: NodeId("n1"), seqInNode: 0, slotId: SlotId("looseSlot"), op: doSet, value: %"a")
    ], cpFailClosed)
    check(looseOk.ok)
    check(ovSt.getSlot(SlotId("looseSlot")).get().getStr() == "b")

    let inheritFail = applyDeltas(ovSt, @[
      Delta(sourceNode: NodeId("n1"), seqInNode: 0, slotId: SlotId("inheritSlot"), op: doSet, value: %"a"),
      Delta(sourceNode: NodeId("n2"), seqInNode: 0, slotId: SlotId("inheritSlot"), op: doSet, value: %"b")
    ], cpFailClosed)
    check(not inheritFail.ok)
    check(inheritFail.error.get().code == "errConcurrentSlotConflict")

    # restoreState direct validation & version preservation
    let resDecls = @[
      SlotDecl(id: SlotId("req"), slotType: stInt, required: true, defaultValue: %10),
      SlotDecl(id: SlotId("opt"), slotType: stString, required: false, defaultValue: %"ghost")
    ]
    let restoredOk = restoreState(resDecls, %*{"req": 25}, 7'i64)
    check(restoredOk.err.isNone)
    check(restoredOk.state.version() == 7'i64)
    check(restoredOk.state.getSlot(SlotId("req")).get().getInt() == 25)
    check(not restoredOk.state.hasSlot(SlotId("opt")))
    check(restoreState(resDecls, %*{"req": 25}, -1'i64).err.isSome)
    check(restoreState(resDecls, %*{"req": "bad"}, 1'i64).err.isSome)
    check(restoreState(resDecls, %*{"req": 1, "extra": 2}, 1'i64).err.isSome)
    check(restoreState(resDecls, %*{}, 1'i64).err.isSome)

  test "T4 & T5: strict schemaVersion and deterministic canonical JSON":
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

  test "T6: static validation V1-V8 and SPEC 5.4 mkInfo ban":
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

  test "T8: diamond concurrent execution, error routing, checkpoint/resume, and replay":
    proc runT8() =
      let diamond = GraphDef(
        schemaVersion: CurrentSchemaVersion,
        id: "diamond",
        entryNode: NodeId("start"),
        maxSteps: 10,
        conflictPolicy: cpNodeIdOrder,
        slots: @[
          SlotDecl(id: SlotId("aOut"), slotType: stString),
          SlotDecl(id: SlotId("bOut"), slotType: stString),
          SlotDecl(id: SlotId("orderLog"), slotType: stJsonArray),
          SlotDecl(id: SlotId("merged"), slotType: stString)
        ],
        channels: @[
          ChannelDef(id: ChannelId("bcast"), semantics: csBroadcast),
          ChannelDef(id: ChannelId("ctrl"), semantics: csDirect)
        ],
        nodes: @[
          NodeDef(id: NodeId("start"), category: ncStart),
          NodeDef(id: NodeId("branchB"), category: ncLlm, factoryId: "branch", interlocutorId: InterlocutorId("B")),
          NodeDef(id: NodeId("branchA"), category: ncLlm, factoryId: "branch", interlocutorId: InterlocutorId("A")),
          NodeDef(id: NodeId("merge"), category: ncMerge, factoryId: "merge"),
          NodeDef(id: NodeId("finish"), category: ncEnd)
        ],
        edges: @[
          EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("branchA"), kind: mkControl, channelId: ChannelId("bcast")),
          EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("branchB"), kind: mkControl, channelId: ChannelId("bcast")),
          EdgeDef(id: EdgeId("e3"), fromNode: NodeId("branchA"), toNode: NodeId("merge"), kind: mkData, channelId: ChannelId("ctrl")),
          EdgeDef(id: EdgeId("e4"), fromNode: NodeId("branchB"), toNode: NodeId("merge"), kind: mkData, channelId: ChannelId("ctrl")),
          EdgeDef(id: EdgeId("e5"), fromNode: NodeId("merge"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ctrl"))
        ]
      )

      type BarrierBox = ref object
        lock: Lock
        activeWorkers: int
        maxActiveWorkers: int
      var box = BarrierBox(activeWorkers: 0, maxActiveWorkers: 0)
      initLock(box.lock)

      let branchRunner = NodeRunner(
        run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          when compileOption("threads"):
            acquire(box.lock)
            box.activeWorkers = box.activeWorkers + 1
            if box.activeWorkers > box.maxActiveWorkers:
              box.maxActiveWorkers = box.activeWorkers
            release(box.lock)
            var spins = 0
            while spins < 200000:
              acquire(box.lock)
              let cur = box.maxActiveWorkers
              release(box.lock)
              if cur >= 2:
                break
              spins = spins + 1
            acquire(box.lock)
            box.activeWorkers = box.activeWorkers - 1
            release(box.lock)

          let tag = $ctx.node.id
          let slotName = if tag == "branchA": SlotId("aOut") else: SlotId("bOut")
          result = NodeOutcome(
            deltas: @[
              Delta(slotId: slotName, op: doSet, value: %(tag & ":done")),
              Delta(slotId: SlotId("orderLog"), op: doAppend, value: %tag)
            ],
            outbound: @[
              Envelope(
                schemaVersion: CurrentSchemaVersion,
                id: "msg-" & tag,
                kind: mkData,
                channelId: ChannelId("ctrl"),
                fromNode: ctx.node.id,
                toNode: some(NodeId("merge")),
                payload: %*{"from": tag}
              )
            ],
            info: @[
              InfoEvent(kind: "utterance", text: "Hello from " & tag)
            ]
          )
      )

      let mergeRunner = NodeRunner(
        run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          let aVal = ctx.stateSnapshot.getSlot(SlotId("aOut")).get(newJString("")).getStr()
          let bVal = ctx.stateSnapshot.getSlot(SlotId("bOut")).get(newJString("")).getStr()
          result = NodeOutcome(
            deltas: @[
              Delta(slotId: SlotId("merged"), op: doSet, value: %(aVal & "|" & bVal))
            ],
            outbound: @[
              Envelope(
                schemaVersion: CurrentSchemaVersion,
                id: "msg-merge",
                kind: mkControl,
                channelId: ChannelId("ctrl"),
                fromNode: ctx.node.id,
                toNode: some(NodeId("finish")),
                payload: newJObject()
              )
            ]
          )
      )

      let registry: NodeRegistry = @[
        ("branch", branchRunner),
        ("merge", mergeRunner)
      ]

      let seqRes = runGraph(diamond, registry, RunConfig(
        runId: RunId("r-seq"),
        executor: sequentialExecutor(),
        checkpointInterval: 1
      ))
      let concRes = runGraph(diamond, registry, RunConfig(
        runId: RunId("r-conc"),
        executor: concurrentExecutor(4),
        checkpointInterval: 1
      ))
      deinitLock(box.lock)

      check(seqRes.status == rsCompleted)
      check(concRes.status == rsCompleted)
      when compileOption("threads"):
        check(box.maxActiveWorkers >= 2)
      check(toCanonicalJsonString(stateToJson(seqRes.finalState)) ==
            toCanonicalJsonString(stateToJson(concRes.finalState)))
      check(concRes.finalState.getSlot(SlotId("merged")).get().getStr() == "branchA:done|branchB:done")
      let logArr = concRes.finalState.getSlot(SlotId("orderLog")).get()
      check(logArr[0].getStr() == "branchA" and logArr[1].getStr() == "branchB")

      type ReplayBox = ref object
        items: seq[InfoEvent]
      var rBox = ReplayBox(items: @[])
      let rep = replayTrace(concRes.trace, diamond.slots, EventSink(
        emit: proc(ev: InfoEvent) {.gcsafe.} =
          rBox.items.add(ev)
      ))
      check(rep.ok)
      check(toCanonicalJsonString(stateToJson(rep.finalState)) ==
            toCanonicalJsonString(stateToJson(concRes.finalState)))
      check(rBox.items.len == 2)

      var badTrace = concRes.trace
      badTrace.finalState = %*{"schemaVersion": "1.0", "slots": {}, "version": 0}
      check(not replayTrace(badTrace, diamond.slots).ok)

      let errGraph = GraphDef(
        schemaVersion: CurrentSchemaVersion,
        id: "err_route",
        entryNode: NodeId("start"),
        maxSteps: 6,
        slots: @[SlotDecl(id: SlotId("handled"), slotType: stBool)],
        channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
        nodes: @[
          NodeDef(id: NodeId("start"), category: ncStart),
          NodeDef(id: NodeId("boom"), category: ncTool, factoryId: "boom"),
          NodeDef(id: NodeId("handler"), category: ncMerge, factoryId: "handler"),
          NodeDef(id: NodeId("finish"), category: ncEnd)
        ],
        edges: @[
          EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("boom"), kind: mkControl, channelId: ChannelId("ch")),
          EdgeDef(id: EdgeId("e2"), fromNode: NodeId("boom"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ch")),
          EdgeDef(id: EdgeId("e_err"), fromNode: NodeId("boom"), toNode: NodeId("handler"), kind: mkError, channelId: ChannelId("ch"), isErrorEdge: true),
          EdgeDef(id: EdgeId("e3"), fromNode: NodeId("handler"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ch"))
        ]
      )
      let errReg: NodeRegistry = @[
        ("boom", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          discard ctx
          raise newException(ValueError, "simulated crash")
        )),
        ("handler", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          check(ctx.inbox.len == 1 and ctx.inbox[0].kind == mkError)
          result = NodeOutcome(
            deltas: @[Delta(slotId: SlotId("handled"), op: doSet, value: %true)],
            outbound: @[Envelope(
              schemaVersion: CurrentSchemaVersion,
              id: "recovered",
              kind: mkControl,
              channelId: ChannelId("ch"),
              fromNode: ctx.node.id,
              toNode: some(NodeId("finish")),
              payload: newJObject()
            )]
          )
        ))
      ]
      let errRun = runGraph(errGraph, errReg)
      check(errRun.status == rsCompleted)
      check(errRun.finalState.getSlot(SlotId("handled")).get().getBool() == true)

      let infoOutGraph = GraphDef(
        schemaVersion: CurrentSchemaVersion,
        id: "info_bad",
        entryNode: NodeId("start"),
        maxSteps: 4,
        channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
        nodes: @[
          NodeDef(id: NodeId("start"), category: ncStart),
          NodeDef(id: NodeId("bad"), category: ncLlm, factoryId: "bad"),
          NodeDef(id: NodeId("finish"), category: ncEnd)
        ],
        edges: @[
          EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("bad"), kind: mkControl, channelId: ChannelId("ch")),
          EdgeDef(id: EdgeId("e2"), fromNode: NodeId("bad"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ch"))
        ]
      )
      let badReg: NodeRegistry = @[
        ("bad", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          result = NodeOutcome(outbound: @[
            Envelope(schemaVersion: CurrentSchemaVersion, id: "x", kind: mkInfo,
              channelId: ChannelId("ch"), fromNode: ctx.node.id, payload: newJObject())
          ])
        ))
      ]
      let badInfoRun = runGraph(infoOutGraph, badReg)
      check(badInfoRun.status == rsFailed)
      check(badInfoRun.error.get().code == "errInfoEnvelopeForbidden")

      let midGraph = GraphDef(
        schemaVersion: CurrentSchemaVersion,
        id: "mid_cp",
        entryNode: NodeId("start"),
        maxSteps: 6,
        slots: @[SlotDecl(id: SlotId("val"), slotType: stInt)],
        channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
        nodes: @[
          NodeDef(id: NodeId("start"), category: ncStart),
          NodeDef(id: NodeId("step1"), category: ncLlm, factoryId: "s1"),
          NodeDef(id: NodeId("step2"), category: ncLlm, factoryId: "s2"),
          NodeDef(id: NodeId("finish"), category: ncEnd)
        ],
        edges: @[
          EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("step1"), kind: mkControl, channelId: ChannelId("ch")),
          EdgeDef(id: EdgeId("e2"), fromNode: NodeId("step1"), toNode: NodeId("step2"), kind: mkData, channelId: ChannelId("ch")),
          EdgeDef(id: EdgeId("e3"), fromNode: NodeId("step2"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ch"))
        ]
      )
      let midReg: NodeRegistry = @[
        ("s1", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          result = NodeOutcome(
            deltas: @[Delta(slotId: SlotId("val"), op: doSet, value: %10)],
            outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "m1", kind: mkData,
              channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("step2")), payload: %*{"inc": 5})]
          )
        )),
        ("s2", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          let cur = ctx.stateSnapshot.getSlot(SlotId("val")).get().getInt()
          let inc = ctx.inbox[0].payload["inc"].getInt()
          result = NodeOutcome(
            deltas: @[Delta(slotId: SlotId("val"), op: doSet, value: %(cur + inc))],
            outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "m2", kind: mkControl,
              channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("finish")), payload: newJObject())]
          )
        ))
      ]
      var pausedGraph = midGraph
      pausedGraph.maxSteps = 2
      let pausedRun = runGraph(pausedGraph, midReg, RunConfig(runId: RunId("cp-run"), checkpointInterval: 1))
      check(pausedRun.status == rsFailed)
      check(pausedRun.lastCheckpoint.isSome)
      let cpJson = checkpointToJson(pausedRun.lastCheckpoint.get())
      let cpDecoded = checkpointFromJson(cpJson)
      check(cpDecoded.issue.isNone)

      let resumedRun = runGraph(midGraph, midReg, RunConfig(
        runId: RunId("cp-run"),
        resumeFrom: some(cpDecoded.checkpoint)
      ))
      check(resumedRun.status == rsCompleted)
      check(resumedRun.finalState.getSlot(SlotId("val")).get().getInt() == 15)

      # Regression: replayTrace + Checkpoint with defaultValue and doDelete (no version inflation or slot resurrection)
      let defDelGraph = GraphDef(
        schemaVersion: CurrentSchemaVersion,
        id: "def_del",
        entryNode: NodeId("start"),
        maxSteps: 6,
        slots: @[
          SlotDecl(id: SlotId("counter"), slotType: stInt, required: true, defaultValue: %10),
          SlotDecl(id: SlotId("opt"), slotType: stString, required: false, defaultValue: %"ghost_default")
        ],
        channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)],
        nodes: @[
          NodeDef(id: NodeId("start"), category: ncStart),
          NodeDef(id: NodeId("n1"), category: ncLlm, factoryId: "n1"),
          NodeDef(id: NodeId("n2"), category: ncLlm, factoryId: "n2"),
          NodeDef(id: NodeId("finish"), category: ncEnd)
        ],
        edges: @[
          EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("n1"), kind: mkControl, channelId: ChannelId("ch")),
          EdgeDef(id: EdgeId("e2"), fromNode: NodeId("n1"), toNode: NodeId("n2"), kind: mkControl, channelId: ChannelId("ch")),
          EdgeDef(id: EdgeId("e3"), fromNode: NodeId("n2"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ch"))
        ]
      )
      let defDelReg: NodeRegistry = @[
        ("n1", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          let c = ctx.stateSnapshot.getSlot(SlotId("counter")).get().getInt()
          result = NodeOutcome(
            deltas: @[
              Delta(slotId: SlotId("counter"), op: doSet, value: %(c + 1)),
              Delta(slotId: SlotId("opt"), op: doDelete)
            ],
            outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "to-n2", kind: mkControl,
              channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("n2")), payload: newJObject())]
          )
        )),
        ("n2", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          check(not ctx.stateSnapshot.hasSlot(SlotId("opt")))
          let c = ctx.stateSnapshot.getSlot(SlotId("counter")).get().getInt()
          result = NodeOutcome(
            deltas: @[Delta(slotId: SlotId("counter"), op: doSet, value: %(c + 5))],
            outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "to-end", kind: mkControl,
              channelId: ChannelId("ch"), fromNode: ctx.node.id, toNode: some(NodeId("finish")), payload: newJObject())]
          )
        ))
      ]
      let defDelRun = runGraph(defDelGraph, defDelReg, RunConfig(runId: RunId("dd-full")))
      check(defDelRun.status == rsCompleted)
      check(defDelRun.finalState.getSlot(SlotId("counter")).get().getInt() == 16)
      check(not defDelRun.finalState.hasSlot(SlotId("opt")))
      let defDelReplay = replayTrace(defDelRun.trace, defDelGraph.slots)
      check(defDelReplay.ok)
      check(toCanonicalJsonString(stateToJson(defDelReplay.finalState)) ==
            toCanonicalJsonString(stateToJson(defDelRun.finalState)))

      var pausedDefDel = defDelGraph
      pausedDefDel.maxSteps = 2
      let pausedDd = runGraph(pausedDefDel, defDelReg, RunConfig(runId: RunId("dd-cp"), checkpointInterval: 1))
      check(pausedDd.status == rsFailed)
      check(pausedDd.lastCheckpoint.isSome)
      let resumedDd = runGraph(defDelGraph, defDelReg, RunConfig(
        runId: RunId("dd-cp"),
        resumeFrom: pausedDd.lastCheckpoint
      ))
      check(resumedDd.status == rsCompleted)
      check(not resumedDd.finalState.hasSlot(SlotId("opt")))
      check(resumedDd.finalState.getSlot(SlotId("counter")).get().getInt() == 16)

      # Regression: invalid NodeId in Checkpoint.readyNodes fails closed (no UnpackDefect)
      var badReadyCp = pausedDd.lastCheckpoint.get()
      badReadyCp.readyNodes = @[NodeId("nonexistent_node")]
      let badCpRun = runGraph(defDelGraph, defDelReg, RunConfig(resumeFrom: some(badReadyCp)))
      check(badCpRun.status == rsFailed)
      check(badCpRun.error.isSome)
      check(badCpRun.error.get().code == "errUnknownCheckpointNode")

      # Regression: deterministic per-(step, nodeId) Rng across sequential vs concurrent executors
      let rngGraph = GraphDef(
        schemaVersion: CurrentSchemaVersion,
        id: "rng_det",
        entryNode: NodeId("start"),
        maxSteps: 6,
        slots: @[
          SlotDecl(id: SlotId("a"), slotType: stInt),
          SlotDecl(id: SlotId("b"), slotType: stInt),
          SlotDecl(id: SlotId("af"), slotType: stFloat),
          SlotDecl(id: SlotId("bf"), slotType: stFloat)
        ],
        channels: @[
          ChannelDef(id: ChannelId("bcast"), semantics: csBroadcast, capacity: 1),
          ChannelDef(id: ChannelId("ctrl"), semantics: csDirect)
        ],
        nodes: @[
          NodeDef(id: NodeId("start"), category: ncStart),
          NodeDef(id: NodeId("wA"), category: ncLlm, factoryId: "rngWorker"),
          NodeDef(id: NodeId("wB"), category: ncLlm, factoryId: "rngWorker"),
          NodeDef(id: NodeId("finish"), category: ncEnd)
        ],
        edges: @[
          EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("wA"), kind: mkControl, channelId: ChannelId("bcast")),
          EdgeDef(id: EdgeId("e2"), fromNode: NodeId("start"), toNode: NodeId("wB"), kind: mkControl, channelId: ChannelId("bcast")),
          EdgeDef(id: EdgeId("e3"), fromNode: NodeId("wA"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ctrl")),
          EdgeDef(id: EdgeId("e4"), fromNode: NodeId("wB"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("ctrl"))
        ]
      )
      let rngReg: NodeRegistry = @[
        ("rngWorker", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          # Asymmetric spin so wB finishes before wA under concurrentExecutor
          if $ctx.node.id == "wA":
            var acc = 0
            for k in 0 ..< 50000:
              acc = acc + (k and 1)
            discard acc
          let ri = ctx.rng.nextInt(1_000_000)
          let rf = ctx.rng.nextFloat()
          let intSlot = if $ctx.node.id == "wA": SlotId("a") else: SlotId("b")
          let fltSlot = if $ctx.node.id == "wA": SlotId("af") else: SlotId("bf")
          result = NodeOutcome(
            deltas: @[
              Delta(slotId: intSlot, op: doSet, value: %ri),
              Delta(slotId: fltSlot, op: doSet, value: %rf)
            ],
            outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "fin-" & $ctx.node.id,
              kind: mkControl, channelId: ChannelId("ctrl"), fromNode: ctx.node.id,
              toNode: some(NodeId("finish")), payload: newJObject())]
          )
        ))
      ]
      let rngSeq = runGraph(rngGraph, rngReg, RunConfig(runId: RunId("rng"), executor: sequentialExecutor()))
      let rngConc = runGraph(rngGraph, rngReg, RunConfig(runId: RunId("rng"), executor: concurrentExecutor(2)))
      check(rngSeq.status == rsCompleted and rngConc.status == rsCompleted)
      check(toCanonicalJsonString(stateToJson(rngSeq.finalState)) ==
            toCanonicalJsonString(stateToJson(rngConc.finalState)))
      check(toCanonicalJsonString(traceToJson(rngSeq.trace)) ==
            toCanonicalJsonString(traceToJson(rngConc.trace)))

      # Regression: directControlRouter csBroadcast per-subscriber capacity enforcement
      var dRouter = directControlRouter()
      check(dRouter.init(rngGraph).isNone)
      check(dRouter.admit(Envelope(schemaVersion: CurrentSchemaVersion, id: "bc1", kind: mkControl,
        channelId: ChannelId("bcast"), fromNode: NodeId("start"), payload: newJObject())).ok)
      let bcFull = dRouter.admit(Envelope(schemaVersion: CurrentSchemaVersion, id: "bc2", kind: mkControl,
        channelId: ChannelId("bcast"), fromNode: NodeId("start"), payload: newJObject()))
      check(not bcFull.ok)
      check(bcFull.error.get().code == "errChannelFull")

    runT8()
