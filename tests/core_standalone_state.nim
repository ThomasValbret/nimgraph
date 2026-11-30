## Tests des deltas, politiques de conflit et gardes 1.0/1.1 du noyau autonome (T3, SI-19, C-VER-1.2, C2, C4).
import std/[unittest, json, options]
import ids, types, delta, state, graph, validate, checkpoint, runtime, lease

proc testCoreT3*() =
  ## Vérifie les mutations par delta, l'isolation de clone et les politiques de conflit.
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

proc testCoreSi19C2C4*() =
  ## Vérifie SI-19, C-VER-1.2, les baux C2 et la reprise checkpoint 1.0 C4.
  # SI-19: RunStatus rsWaiting rejected on 1.0 Checkpoint, TraceFile, and replayTrace
  let cpWait10 = checkpointFromJson(%*{
    "schemaVersion": "1.0", "runId": "r1", "graphId": "g1", "step": 0, "status": "waiting",
    "state": {"schemaVersion": "1.0", "version": 0, "slots": {}},
    "readyNodes": []
  })
  check(cpWait10.issue.isSome and cpWait10.issue.get().clause == "I2/R9")

  let trWait10 = traceFromJson(%*{
    "schemaVersion": "1.0", "runId": "r1", "graphId": "g1", "status": "waiting",
    "initialState": {"schemaVersion": "1.0", "version": 0, "slots": {}},
    "finalState": {"schemaVersion": "1.0", "version": 0, "slots": {}},
    "records": []
  })
  check(trWait10.issue.isSome and trWait10.issue.get().clause == "I2/R9")

  let repWait10 = replayTrace(TraceFile(schemaVersion: "1.0", status: rsWaiting), @[])
  check(not repWait10.ok and repWait10.error.isSome and repWait10.error.get().kind == ekVersion)

  # C-VER-1.2: ncHuman rejected on 1.0 GraphDef decode and static validation
  let gHuman10 = graphFromJson(%*{
    "schemaVersion": "1.0", "id": "gh10", "entryNode": "s", "maxSteps": 4,
    "channels": [{"id": "c", "semantics": "direct"}],
    "nodes": [
      {"id": "s", "category": "start"},
      {"id": "h", "category": "human"},
      {"id": "e", "category": "end"}
    ],
    "edges": [
      {"id": "e1", "fromNode": "s", "toNode": "h", "kind": "control", "channelId": "c"},
      {"id": "e2", "fromNode": "h", "toNode": "e", "kind": "control", "channelId": "c"}
    ]
  })
  check(gHuman10.issue.isSome and gHuman10.issue.get().code == "errHumanNodeInV10")
  let vHuman10 = validateGraph(GraphDef(
    schemaVersion: "1.0", id: "gh10v", entryNode: NodeId("s"), maxSteps: 4,
    channels: @[ChannelDef(id: ChannelId("c"), semantics: csDirect)],
    nodes: @[
      NodeDef(id: NodeId("s"), category: ncStart),
      NodeDef(id: NodeId("h"), category: ncHuman),
      NodeDef(id: NodeId("e"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("s"), toNode: NodeId("h"), kind: mkControl, channelId: ChannelId("c")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("h"), toNode: NodeId("e"), kind: mkControl, channelId: ChannelId("c"))
    ]
  ))
  check(not vHuman10.ok and vHuman10.issues[0].code == "errHumanNodeInV10")

  # C2: ncStart/ncEnd skip lease acquisition + injectedStaleEpoch triggers ekStale fail-closed
  let ls = newMemoryLeaseStore()
  let gLease = GraphDef(
    schemaVersion: CurrentSchemaVersion, id: "g_lease", entryNode: NodeId("s"), maxSteps: 8,
    slots: @[SlotDecl(id: SlotId("out"), slotType: stString)],
    channels: @[ChannelDef(id: ChannelId("c"), semantics: csDirect)],
    nodes: @[
      NodeDef(id: NodeId("s"), category: ncStart),
      NodeDef(id: NodeId("w"), category: ncLlm, factoryId: "w", writes: @[SlotId("out")]),
      NodeDef(id: NodeId("e"), category: ncEnd)
    ],
    edges: @[
      EdgeDef(id: EdgeId("e1"), fromNode: NodeId("s"), toNode: NodeId("w"), kind: mkControl, channelId: ChannelId("c")),
      EdgeDef(id: EdgeId("e2"), fromNode: NodeId("w"), toNode: NodeId("e"), kind: mkData, channelId: ChannelId("c"))
    ]
  )
  let regLease: NodeRegistry = @[
    ("w", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      result = NodeOutcome(
        deltas: @[Delta(slotId: SlotId("out"), op: doSet, value: %"ok")],
        outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "done", kind: mkData,
          channelId: ChannelId("c"), fromNode: ctx.node.id, toNode: some(NodeId("e")), payload: %*{"ok": true})]
      )
    ))
  ]
  let okRun = runGraph(gLease, regLease, RunConfig(runId: RunId("r-skip"), leaseStore: some(ls), leaseTtlMs: 5000))
  check(okRun.status == rsCompleted)
  check(not ls.read(ActivationId(runId: RunId("r-skip"), nodeId: NodeId("s"), branch: "step-0", attempt: 0)).found)
  check(ls.read(ActivationId(runId: RunId("r-skip"), nodeId: NodeId("w"), branch: "step-1", attempt: 0)).found)
  check(not ls.read(ActivationId(runId: RunId("r-skip"), nodeId: NodeId("e"), branch: "step-2", attempt: 0)).found)

  let staleRun = runGraph(gLease, regLease, RunConfig(
    runId: RunId("r-stale-hook"), leaseStore: some(ls), leaseTtlMs: 5000, injectedStaleEpoch: 99'i64
  ))
  check(staleRun.status == rsFailed and staleRun.error.isSome)
  check(staleRun.error.get().kind == ekStale and staleRun.error.get().code == "errStaleEpoch")

  # C4: 1.0 checkpoint with channelStates: {} validates and resumes cleanly
  let cp10EmptyCh = checkpointFromJson(%*{
    "schemaVersion": "1.0", "runId": "r-v10", "graphId": "g_lease", "step": 1, "nextSeq": 2,
    "status": "running", "state": {"schemaVersion": "1.0", "version": 0, "slots": {}},
    "readyNodes": ["w"], "completedNodes": ["s"], "channelStates": {}
  })
  check(cp10EmptyCh.issue.isNone)
  let resV10 = runGraph(gLease, regLease, RunConfig(runId: RunId("r-v10"), resumeFrom: some(cp10EmptyCh.checkpoint)))
  check(resV10.status == rsCompleted and resV10.finalState.getSlot(SlotId("out")).get().getStr() == "ok")
