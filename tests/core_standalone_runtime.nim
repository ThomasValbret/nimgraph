## Tests d'exécution concurrente, routage d'erreur, checkpoint/reprise et rejeu (T8 partie 1).
import std/[unittest, json, options, locks]
import ids, types, state, checkpoint, runtime

proc testCoreT8Part1*(): tuple[graph: GraphDef, reg: NodeRegistry] =
  ## Exécute les vérifications T8 diamant, erreur, checkpoint/reprise et retourne le graphe intermédiaire.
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
  let pausedCpJson = checkpointToJson(pausedRun.lastCheckpoint.get())
  let pausedCpDecoded = checkpointFromJson(pausedCpJson)
  check(pausedCpDecoded.issue.isNone)
  # C4: graphHash mismatch (maxSteps=2 vs maxSteps=6) fails closed on resume
  let mismatchResumed = runGraph(midGraph, midReg, RunConfig(
    runId: RunId("cp-run"),
    resumeFrom: some(pausedCpDecoded.checkpoint)
  ))
  check(mismatchResumed.status == rsFailed)
  check(mismatchResumed.error.isSome and mismatchResumed.error.get().code == "errCheckpointGraphMismatch")

  # C4.4: interruptAt post_checkpoint on same graph resumes cleanly to completion
  let intRun = runGraph(midGraph, midReg, RunConfig(
    runId: RunId("cp-run"),
    checkpointInterval: 1,
    interruptAt: "post_checkpoint"
  ))
  check(intRun.status == rsRunning)
  check(intRun.lastCheckpoint.isSome)
  let cpJson = checkpointToJson(intRun.lastCheckpoint.get())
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

  let pausedDd = runGraph(defDelGraph, defDelReg, RunConfig(
    runId: RunId("dd-cp"),
    checkpointInterval: 1,
    interruptAt: "post_checkpoint"
  ))
  check(pausedDd.status == rsRunning)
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

  result = (graph: midGraph, reg: midReg)
