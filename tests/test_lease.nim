## Suite de tests C-VER-1 et C2 : baux atomiques d'activation, epochs, expiration et rejeu (AC2.1-AC2.4).
import std/[unittest, json, options, os, atomics, strutils]
import core/[ids, types, state, graph, trace, checkpoint, runtime, lease]
import store/store except canonicalJson, toCanonicalJsonString
import roles/lease_store

proc makeTempLeaseDir(tag: string): string =
  let dir = getTempDir() / ("nimgraph_test_lease_" & tag & "_" & $getCurrentProcessId())
  if dirExists(dir):
    removeDir(dir)
  createDir(dir)
  result = dir

proc makeTwoStepGraph(withErrEdge: bool = false): GraphDef =
  var channels = @[ChannelDef(id: ChannelId("ctrl"), semantics: csDirect)]
  var nodes = @[
    NodeDef(id: NodeId("start"), category: ncStart),
    NodeDef(id: NodeId("worker"), category: ncLlm, factoryId: "work", writes: @[SlotId("out")]),
    NodeDef(id: NodeId("finish"), category: ncEnd)
  ]
  var edges = @[
    EdgeDef(id: EdgeId("e1"), fromNode: NodeId("start"), toNode: NodeId("worker"),
      kind: mkControl, channelId: ChannelId("ctrl")),
    EdgeDef(id: EdgeId("e2"), fromNode: NodeId("worker"), toNode: NodeId("finish"),
      kind: mkControl, channelId: ChannelId("ctrl"))
  ]
  if withErrEdge:
    nodes.add(NodeDef(id: NodeId("errEnd"), category: ncEnd))
    edges.add(EdgeDef(id: EdgeId("eErr"), fromNode: NodeId("worker"), toNode: NodeId("errEnd"),
      kind: mkError, channelId: ChannelId("ctrl"), isErrorEdge: true))
  result = GraphDef(
    schemaVersion: CurrentSchemaVersion,
    id: "lease_g",
    name: "Lease Test Graph",
    entryNode: NodeId("start"),
    maxSteps: 8,
    conflictPolicy: cpFailClosed,
    slots: @[SlotDecl(id: SlotId("out"), slotType: stString)],
    channels: channels,
    nodes: nodes,
    edges: edges
  )

when compileOption("threads"):
  type
    AcqArg = object
      rootDir: string
      won: bool
      refused: bool

    LatchRunArg = object
      rootDir: string
      entered: ptr Atomic[bool]
      release: ptr Atomic[bool]
      calls: ptr Atomic[int]
      clockMs: ptr Atomic[int64]
      valText: string
      res: RunResult

  proc acqThread(arg: ptr AcqArg) {.thread.} =
    let s = newFileStore(arg[].rootDir)
    let lStore = newStoreLeaseStore(s)
    let aid = ActivationId(runId: RunId("race"), nodeId: NodeId("w"), branch: "step-1", attempt: 0)
    let r = acquireActivationLease(lStore, aid, 1000'i64, 5000'i64)
    arg[].won = r.ok
    arg[].refused = (not r.ok and r.err.isSome and r.err.get().code == "errLeaseRefused")

  proc runLatchThread(arg: ptr LatchRunArg) {.thread.} =
    let s = newFileStore(arg[].rootDir)
    let lStore = newStoreLeaseStore(s)
    let enteredPtr = arg[].entered
    let releasePtr = arg[].release
    let callsPtr = arg[].calls
    let clockPtr = arg[].clockMs
    let outVal = arg[].valText
    let reg: NodeRegistry = @[
      ("work", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        if not callsPtr.isNil:
          discard callsPtr[].fetchAdd(1, moRelaxed)
        if not enteredPtr.isNil:
          enteredPtr[].store(true, moRelease)
        if not releasePtr.isNil:
          while not releasePtr[].load(moAcquire):
            sleep(1)
        result = NodeOutcome(
          deltas: @[Delta(slotId: SlotId("out"), op: doSet, value: %outVal)],
          outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "ok", kind: mkControl,
            channelId: ChannelId("ctrl"), fromNode: ctx.node.id, toNode: some(NodeId("finish")),
            payload: newJObject())]
        )
      ))
    ]
    let clk = Clock(nowMs: proc(): int64 {.gcsafe.} = clockPtr[].load(moAcquire))
    let runIdStr = if outVal == "winner": "dup-run" else: "takeover-run"
    let ttl = if outVal == "winner": 10_000'i64 else: 500'i64
    arg[].res = runGraph(makeTwoStepGraph(false), reg, RunConfig(
      runId: RunId(runIdStr),
      clock: clk,
      leaseStore: some(lStore),
      leaseTtlMs: ttl
    ))

suite "C-VER-1 & C2 Activation Leases (AC2.1-AC2.4)":
  test "C-VER-1: 1.1 schema version, ekStale, and bidirectional 1.0/1.1 compat":
    check(CurrentSchemaVersion == "1.1")
    check($ekStale == "stale")
    check(parseErrorKind("stale") == some(ekStale))
    check(isSupportedSchemaVersion("1.0"))
    check(isSupportedSchemaVersion("1.1"))
    check(not isSupportedSchemaVersion("2.0"))

    let strict10 = checkStrictSchemaVersion(%*{"schemaVersion": "1.1"}, "1.0")
    check(strict10.isSome)
    check(strict10.get().code == "errUnsupportedSchemaVersion")

    var g10 = makeTwoStepGraph()
    g10.schemaVersion = "1.0"
    check(validateGraph(g10).ok)
    let g10Json = graphToJson(g10)
    check(g10Json["schemaVersion"].getStr() == "1.0")
    check(graphFromJson(g10Json).issue.isNone)

    let cp10Json = %*{
      "schemaVersion": "1.0",
      "runId": "r10",
      "graphId": "lease_g",
      "step": 1,
      "nextSeq": 2,
      "state": {"schemaVersion": "1.0", "slots": {}, "version": 0},
      "readyNodes": ["worker"],
      "channelStates": {},
      "status": "running"
    }
    check(checkpointFromJson(cp10Json).issue.isNone)

    let aid = ActivationId(runId: RunId("r/1"), nodeId: NodeId("n..1"), branch: "step-1", attempt: 2)
    let key = leaseKey(aid)
    check(".." notin key)
    let kEmpty = leaseKey(ActivationId(runId: RunId("run1"), nodeId: NodeId("n1"), branch: "", attempt: 0))
    let kDefault = leaseKey(ActivationId(runId: RunId("run1"), nodeId: NodeId("n1"), branch: "default", attempt: 0))
    let kLitEmpty = leaseKey(ActivationId(runId: RunId("run1"), nodeId: NodeId("n1"), branch: "_empty", attempt: 0))
    check(kEmpty != kDefault)
    check(kEmpty != kLitEmpty)
    check(kDefault != kLitEmpty)
    check("/_empty/" in kEmpty)
    check("/default/" in kDefault)
    check("/_5Fempty/" in kLitEmpty)
    let l = Lease(activationId: aid, epoch: 3, acquiredAtMs: 100, expiresAtMs: 600, released: false)
    let lj = leaseToJson(l)
    check(lj["schemaVersion"].getStr() == "1.1")
    let dec = leaseFromJson(lj)
    check(dec.issue.isNone and dec.lease == l)
    check(toCanonicalJsonString(leaseToJson(dec.lease)) == toCanonicalJsonString(lj))

  test "AC2.1: concurrent duplicate activations reach runner/provider at most once":
    let tmpDir = makeTempLeaseDir("ac21")
    defer: removeDir(tmpDir)
    let st = newFileStore(tmpDir / "store")
    let ls = newStoreLeaseStore(st)

    when compileOption("threads"):
      var acqArgs: array[8, AcqArg]
      var acqThreads: array[8, Thread[ptr AcqArg]]
      for i in 0 .. 7:
        acqArgs[i] = AcqArg(rootDir: tmpDir / "store", won: false, refused: false)
      for i in 0 .. 7:
        createThread(acqThreads[i], acqThread, addr acqArgs[i])
      joinThreads(acqThreads)
      var winners = 0
      var refusedCount = 0
      for i in 0 .. 7:
        if acqArgs[i].won: inc winners
        if acqArgs[i].refused: inc refusedCount
      check(winners == 1)
      check(refusedCount == 7)

      var enteredW1: Atomic[bool]
      var releaseW1: Atomic[bool]
      var providerCalls: Atomic[int]
      var clockVal: Atomic[int64]
      enteredW1.store(false)
      releaseW1.store(false)
      providerCalls.store(0)
      clockVal.store(1000'i64)

      var rArg1 = LatchRunArg(
        rootDir: tmpDir / "store",
        entered: addr enteredW1,
        release: addr releaseW1,
        calls: addr providerCalls,
        clockMs: addr clockVal,
        valText: "winner"
      )
      var t1: Thread[ptr LatchRunArg]
      createThread(t1, runLatchThread, addr rArg1)
      while not enteredW1.load(moAcquire):
        sleep(1)

      let g = makeTwoStepGraph(withErrEdge = false)
      let reg2: NodeRegistry = @[
        ("work", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          discard providerCalls.fetchAdd(1, moRelaxed)
          result = NodeOutcome(
            deltas: @[Delta(slotId: SlotId("out"), op: doSet, value: %"dup")],
            outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "ok2", kind: mkControl,
              channelId: ChannelId("ctrl"), fromNode: ctx.node.id, toNode: some(NodeId("finish")),
              payload: newJObject())]
          )
        ))
      ]
      let fixedClock = Clock(nowMs: proc(): int64 {.gcsafe.} = 1000'i64)
      let r2 = runGraph(g, reg2, RunConfig(
        runId: RunId("dup-run"),
        clock: fixedClock,
        leaseStore: some(ls),
        leaseTtlMs: 10_000'i64
      ))
      releaseW1.store(true, moRelease)
      joinThread(t1)

      check(providerCalls.load(moAcquire) == 1)
      check(rArg1.res.status == rsCompleted)
      check(rArg1.res.finalState.getSlot(SlotId("out")).get().getStr() == "winner")
      check(r2.status == rsFailed)
      check(r2.error.isSome)
      check(r2.error.get().kind == ekContract)
      check(r2.error.get().code == "errLeaseRefused")

      # Avec arête d'erreur : le doublon est routé sur mkError sans appeler le fournisseur
      let gErr = makeTwoStepGraph(withErrEdge = true)
      let aidErr = ActivationId(runId: RunId("dup-err"), nodeId: NodeId("worker"), branch: "step-1", attempt: 0)
      check(acquireActivationLease(ls, aidErr, 1000'i64, 5000'i64).ok)
      var errCalls = 0
      let errReg: NodeRegistry = @[
        ("work", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          inc errCalls
          result = NodeOutcome()
        ))
      ]
      let rErr = runGraph(gErr, errReg, RunConfig(
        runId: RunId("dup-err"),
        clock: fixedClock,
        leaseStore: some(ls),
        leaseTtlMs: 5000'i64
      ))
      check(errCalls == 0)
      check(rErr.status == rsCompleted)
      var sawErrTrace = false
      for rec in rErr.trace.records:
        if rec.kind == teError and rec.details["code"].getStr() == "errLeaseRefused":
          sawErrTrace = true
      check(sawErrTrace)

  test "AC2.2 & AC2.3: Clock expiry, epoch takeover, stale publish rejected with ekStale":
    let tmpDir = makeTempLeaseDir("ac22_23")
    defer: removeDir(tmpDir)
    let st = newFileStore(tmpDir / "store")
    let ls = newStoreLeaseStore(st)

    var simClockMs: Atomic[int64]
    simClockMs.store(1000'i64)
    let simClock = Clock(nowMs: proc(): int64 {.gcsafe.} = simClockMs.load(moAcquire))
    let g = makeTwoStepGraph(withErrEdge = false)
    let expReg: NodeRegistry = @[
      ("work", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        simClockMs.store(2000'i64, moRelease)
        result = NodeOutcome(
          deltas: @[Delta(slotId: SlotId("out"), op: doSet, value: %"expired_val")],
          outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "late", kind: mkControl,
            channelId: ChannelId("ctrl"), fromNode: ctx.node.id, toNode: some(NodeId("finish")),
            payload: newJObject())]
        )
      ))
    ]
    let expRes = runGraph(g, expReg, RunConfig(
      runId: RunId("exp-only"),
      clock: simClock,
      leaseStore: some(ls),
      leaseTtlMs: 500'i64
    ))
    check(expRes.status == rsFailed)
    check(expRes.error.isSome)
    check(expRes.error.get().kind == ekStale)
    check(expRes.error.get().code == "errStaleEpoch")
    check(not expRes.finalState.hasSlot(SlotId("out")))
    let readExp = ls.read(ActivationId(runId: RunId("exp-only"), nodeId: NodeId("worker"), branch: "step-1", attempt: 0))
    check(readExp.found and readExp.lease.released and readExp.lease.epoch == 1'i64)

    when compileOption("threads"):
      var w1Entered: Atomic[bool]
      var w2Done: Atomic[bool]
      var w2Calls: Atomic[int]
      var clock2Ms: Atomic[int64]
      w1Entered.store(false)
      w2Done.store(false)
      w2Calls.store(0)
      clock2Ms.store(1000'i64)
      let clock2 = Clock(nowMs: proc(): int64 {.gcsafe.} = clock2Ms.load(moAcquire))

      var sArg = LatchRunArg(
        rootDir: tmpDir / "store",
        entered: addr w1Entered,
        release: addr w2Done,
        calls: nil,
        clockMs: addr clock2Ms,
        valText: "stale_w1"
      )
      var tSlow: Thread[ptr LatchRunArg]
      createThread(tSlow, runLatchThread, addr sArg)
      while not w1Entered.load(moAcquire):
        sleep(1)

      clock2Ms.store(2000'i64, moRelease)
      let reg2: NodeRegistry = @[
        ("work", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          discard w2Calls.fetchAdd(1, moRelaxed)
          result = NodeOutcome(
            deltas: @[Delta(slotId: SlotId("out"), op: doSet, value: %"fresh_w2")],
            outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "w2-env", kind: mkControl,
              channelId: ChannelId("ctrl"), fromNode: ctx.node.id, toNode: some(NodeId("finish")),
              payload: newJObject())]
          )
        ))
      ]
      let res2 = runGraph(g, reg2, RunConfig(
        runId: RunId("takeover-run"),
        clock: clock2,
        leaseStore: some(ls),
        leaseTtlMs: 500'i64
      ))
      check(res2.status == rsCompleted)
      check(res2.finalState.getSlot(SlotId("out")).get().getStr() == "fresh_w2")
      check(w2Calls.load(moAcquire) == 1)

      w2Done.store(true, moRelease)
      joinThread(tSlow)

      check(sArg.res.status == rsFailed)
      check(sArg.res.error.isSome)
      check(sArg.res.error.get().kind == ekStale)
      check(sArg.res.error.get().code == "errStaleEpoch")
      check(not sArg.res.finalState.hasSlot(SlotId("out")))
      var sawStaleTrace = false
      for rec in sArg.res.trace.records:
        if rec.kind == teError and rec.details["kind"].getStr() == "stale":
          sawStaleTrace = true
        check(rec.kind != teDeltaApplied)
      check(sawStaleTrace)

      let finalLease = ls.read(ActivationId(runId: RunId("takeover-run"), nodeId: NodeId("worker"), branch: "step-1", attempt: 0))
      check(finalLease.found and finalLease.lease.epoch == 2'i64 and finalLease.lease.released)

  test "AC2.4: resumed run after lease expiry matches continuous run and deterministic replay":
    let tmpDir = makeTempLeaseDir("ac24")
    defer: removeDir(tmpDir)
    let st = newFileStore(tmpDir / "store")
    let ls = newStoreLeaseStore(st)

    var g = makeTwoStepGraph(withErrEdge = false)
    g.nodes.add(NodeDef(id: NodeId("worker2"), category: ncLlm, factoryId: "work", writes: @[SlotId("out")]))
    g.edges[1] = EdgeDef(id: EdgeId("e2"), fromNode: NodeId("worker"), toNode: NodeId("worker2"),
      kind: mkControl, channelId: ChannelId("ctrl"))
    g.edges.add(EdgeDef(id: EdgeId("e3"), fromNode: NodeId("worker2"), toNode: NodeId("finish"),
      kind: mkControl, channelId: ChannelId("ctrl")))
    let reg: NodeRegistry = @[
      ("work", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        let val = "step-" & $ctx.step & "-" & $ctx.node.id
        let nextTarget = if ctx.node.id == NodeId("worker"): NodeId("worker2") else: NodeId("finish")
        result = NodeOutcome(
          deltas: @[Delta(slotId: SlotId("out"), op: doSet, value: %val)],
          outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "done-" & $ctx.node.id, kind: mkControl,
            channelId: ChannelId("ctrl"), fromNode: ctx.node.id, toNode: some(nextTarget),
            payload: newJObject())]
        )
      ))
    ]

    let cont = runGraph(g, reg, RunConfig(
      runId: RunId("cont-run"),
      leaseStore: some(ls),
      leaseTtlMs: 5000'i64
    ))
    check(cont.status == rsCompleted)

    let paused = runGraph(g, reg, RunConfig(
      runId: RunId("res-run"),
      leaseStore: some(ls),
      leaseTtlMs: 5000'i64,
      checkpointInterval: 1,
      interruptAt: "post_checkpoint"
    ))
    check(paused.status == rsRunning and paused.lastCheckpoint.isSome)

    let crashedAid = ActivationId(runId: RunId("res-run"), nodeId: NodeId("worker2"), branch: "step-2", attempt: 0)
    check(acquireActivationLease(ls, crashedAid, 100'i64, 200'i64).ok)

    let resumeClock = Clock(nowMs: proc(): int64 {.gcsafe.} = 1000'i64)
    let resumed = runGraph(g, reg, RunConfig(
      runId: RunId("res-run"),
      clock: resumeClock,
      resumeFrom: paused.lastCheckpoint,
      leaseStore: some(ls),
      leaseTtlMs: 5000'i64
    ))
    check(resumed.status == rsCompleted)
    check(toCanonicalJsonString(stateToJson(resumed.finalState)) ==
          toCanonicalJsonString(stateToJson(cont.finalState)))
    let postLease = ls.read(crashedAid)
    check(postLease.found and postLease.lease.epoch == 2'i64 and postLease.lease.released)

    let rep = replayTrace(resumed.trace, g.slots)
    check(rep.ok)
    check(toCanonicalJsonString(stateToJson(rep.finalState)) ==
          toCanonicalJsonString(stateToJson(cont.finalState)))

    # Mid-step abort on w1 releases later parallel node w2's held lease cleanly
    let parGraph = GraphDef(
      schemaVersion: CurrentSchemaVersion,
      id: "lease_par_abort",
      entryNode: NodeId("start"),
      maxSteps: 6,
      channels: @[ChannelDef(id: ChannelId("bc"), semantics: csBroadcast)],
      nodes: @[
        NodeDef(id: NodeId("start"), category: ncStart),
        NodeDef(id: NodeId("w1"), category: ncLlm, factoryId: "failW"),
        NodeDef(id: NodeId("w2"), category: ncLlm, factoryId: "okW"),
        NodeDef(id: NodeId("finish"), category: ncEnd)
      ],
      edges: @[
        EdgeDef(id: EdgeId("b1"), fromNode: NodeId("start"), toNode: NodeId("w1"), kind: mkControl, channelId: ChannelId("bc")),
        EdgeDef(id: EdgeId("b2"), fromNode: NodeId("start"), toNode: NodeId("w2"), kind: mkControl, channelId: ChannelId("bc")),
        EdgeDef(id: EdgeId("o1"), fromNode: NodeId("w1"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("bc")),
        EdgeDef(id: EdgeId("o2"), fromNode: NodeId("w2"), toNode: NodeId("finish"), kind: mkControl, channelId: ChannelId("bc"))
      ]
    )
    let parReg: NodeRegistry = @[
      ("failW", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        result = NodeOutcome(err: some(makeError(ekValidation, "errBoom", "boom", ctx.node.id, ctx.step)))
      )),
      ("okW", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        result = NodeOutcome()
      ))
    ]
    let parRes = runGraph(parGraph, parReg, RunConfig(
      runId: RunId("par-abort-run"),
      leaseStore: some(ls),
      leaseTtlMs: 5000'i64
    ))
    check(parRes.status == rsFailed)
    let w2Lease = ls.read(ActivationId(runId: RunId("par-abort-run"), nodeId: NodeId("w2"), branch: "step-1", attempt: 0))
    check(w2Lease.found and w2Lease.lease.released)
