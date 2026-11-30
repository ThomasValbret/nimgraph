## Suite négative: saturation, attente bornée, baux (W1.6: C2.2-C2.4, C6.2, C7.5, AC2.1-2.3, AC6.2-6.3, AC7.3).
import std/[unittest, json, options, os, strutils, atomics]
import core/[ids, types, state, graph, validate, trace, lease, events, runtime]
import channels/channels
import store/store except canonicalJson, toCanonicalJsonString
import roles/[event_sink_bridge, lease_store, loader, factories]
import llm/mock
import tools/provider
import cli/graph_norm

const TkMap: array[TraceEventKind, StreamEventKind] = [
  sekRunStart, sekStepStart, sekActivationStart, sekActivationEnd, sekDeltaApplied,
  sekEnvelopeSent, sekEnvelopeDelivered, sekInfo, sekError, sekCheckpoint, sekRunEnd]

proc mkTmp(t: string): string =
  let d = getTempDir() / ("nimgraph_sat_" & t & "_" & $getCurrentProcessId())
  if dirExists(d): removeDir(d)
  createDir(d); result = d

proc mkClk(s: int64, inc = 0'i64): tuple[c: Clock, p: ptr Atomic[int64]] =
  var b = create(Atomic[int64]); b[].store(s, moRelaxed)
  result = (Clock(nowMs: proc(): int64 {.gcsafe.} =
    result = (if inc == 0'i64: b[].load(moAcquire) else: b[].fetchAdd(inc, moRelaxed))), b)

proc mkN(id: string, cat: NodeCategory, fid = "", wr: seq[string] = @[], cfg: JsonNode = nil): NodeDef =
  var ws: seq[SlotId] = @[]
  for w in wr: ws.add(SlotId(w))
  result = NodeDef(id: NodeId(id), category: cat, factoryId: fid, writes: ws, config: cfg)

proc mkE(id, fn, tn, ch: string, k = mkControl): EdgeDef =
  result = EdgeDef(id: EdgeId(id), fromNode: NodeId(fn), toNode: NodeId(tn), kind: k, channelId: ChannelId(ch), isErrorEdge: (k == mkError))

proc mkEnv(id, fn, tn, ch: string, k = mkData, st = 1): Envelope =
  result = Envelope(schemaVersion: CurrentSchemaVersion, id: id, kind: k, channelId: ChannelId(ch),
    fromNode: NodeId(fn), toNode: some(NodeId(tn)), step: st, payload: newJObject())

proc mkSimpleG(withErr = false): GraphDef =
  var ns = @[mkN("start", ncStart), mkN("worker", ncLlm, "work", @["out"]), mkN("finish", ncEnd)]
  var es = @[mkE("e1", "start", "worker", "ctrl"), mkE("e2", "worker", "finish", "ctrl")]
  if withErr: ns.add(mkN("errEnd", ncEnd)); es.add(mkE("eErr", "worker", "errEnd", "ctrl", mkError))
  result = GraphDef(schemaVersion: CurrentSchemaVersion, id: "sat_g", name: "SatG",
    entryNode: NodeId("start"), maxSteps: 10, conflictPolicy: cpFailClosed,
    slots: @[SlotDecl(id: SlotId("out"), slotType: stString)],
    channels: @[ChannelDef(id: ChannelId("ctrl"), semantics: csDirect)], nodes: ns, edges: es)

proc mkQueueG(qWait: int): GraphDef =
  result = GraphDef(schemaVersion: CurrentSchemaVersion, id: "sat_qg", name: "SatQG",
    entryNode: NodeId("start"), maxSteps: 12, slots: @[SlotDecl(id: SlotId("merged_out"), slotType: stString)],
    channels: @[ChannelDef(id: ChannelId("ch_bc"), semantics: csBroadcast, capacity: 8),
      ChannelDef(id: ChannelId("ch_q"), semantics: csQueue, capacity: 1, queueWaitMs: qWait),
      ChannelDef(id: ChannelId("ch_dir"), semantics: csDirect, capacity: 8)],
    nodes: @[mkN("start", ncStart), mkN("p1", ncLlm, "prod"), mkN("p2", ncLlm, "prod"), mkN("p3", ncLlm, "prod"),
      mkN("consumer", ncMerge, "cons", @["merged_out"], %*{"joinPolicy": "all_required", "outputSlot": "merged_out"}),
      mkN("end", ncEnd)],
    edges: @[mkE("es1", "start", "p1", "ch_bc"), mkE("es2", "start", "p2", "ch_bc"), mkE("es3", "start", "p3", "ch_bc"),
      mkE("e1c", "p1", "consumer", "ch_q", mkData), mkE("e2c", "p2", "consumer", "ch_q", mkData),
      mkE("e3c", "p3", "consumer", "ch_q", mkData), mkE("ece", "consumer", "end", "ch_dir")])

proc mkWorkReg(val: string, cal: ptr Atomic[int] = nil, setClk: ptr Atomic[int64] = nil,
               newMs = 0'i64, ent: ptr Atomic[bool] = nil, rel: ptr Atomic[bool] = nil): NodeRegistry =
  result = @[("work", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
    if not cal.isNil: discard cal[].fetchAdd(1, moRelaxed)
    if not setClk.isNil: setClk[].store(newMs, moRelease)
    if not ent.isNil: ent[].store(true, moRelease)
    if not rel.isNil:
      while not rel[].load(moAcquire): sleep(1)
    result = NodeOutcome(deltas: @[Delta(slotId: SlotId("out"), op: doSet, value: %val)],
      outbound: @[mkEnv("env-" & val, $ctx.node.id, "finish", "ctrl", mkControl, ctx.step)])
  ))]

proc aidOf(r: string): ActivationId =
  result = ActivationId(runId: RunId(r), nodeId: NodeId("worker"), branch: "step-1", attempt: 0)

proc lsOf(d: string): LeaseStore =
  result = newStoreLeaseStore(newFileStore(d))

proc hasErr(err: Option[RuntimeError], k: ErrorKind, c: string): bool =
  result = err.isSome and err.get().kind == k and err.get().code == c

proc hasTraceErr(tr: TraceFile, c: string): bool =
  for r in tr.records:
    if r.kind == teError and r.details.kind == JObject and r.details{"code"}.getStr() == c: result = true; return
  result = false

proc hasStreamErr(evs: seq[StreamEvent], c: string): bool =
  for e in evs:
    if e.kind == sekError and e.payload.kind == JObject and e.payload{"code"}.getStr() == c: result = true; return
  result = false

proc runL(g: GraphDef, reg: NodeRegistry, rid: string, c: Clock, ls: LeaseStore, ttl = 500'i64): RunResult =
  result = runGraph(g, reg, RunConfig(runId: RunId(rid), clock: c, leaseStore: some(ls), leaseTtlMs: ttl))

when compileOption("threads"):
  type
    SinkThArg = object
      sink: EventSink
      ev: StreamEvent
      err: Option[RuntimeError]
    LeaseRaceArg = object
      dir: string
      aid: ActivationId
      won, refused: bool
    LeaseRunArg = object
      dir, rid, val: string
      ttl: int64
      clk, ent, rel, cal: pointer
      res: RunResult

  proc sinkHoldW(a: ptr SinkThArg) {.thread.} =
    a[].err = a[].sink.emitStream(a[].ev)

  proc leaseRaceW(a: ptr LeaseRaceArg) {.thread.} =
    let r = acquireActivationLease(lsOf(a[].dir), a[].aid, 1000'i64, 5000'i64)
    a[].won = r.ok
    a[].refused = (not r.ok and hasErr(r.err, ekContract, "errLeaseRefused"))

  proc leaseRunW(a: ptr LeaseRunArg) {.thread.} =
    let cp = cast[ptr Atomic[int64]](a[].clk)
    let reg = mkWorkReg(a[].val, cast[ptr Atomic[int]](a[].cal), nil, 0'i64,
      cast[ptr Atomic[bool]](a[].ent), cast[ptr Atomic[bool]](a[].rel))
    let clk = Clock(nowMs: proc(): int64 {.gcsafe.} = result = cp[].load(moAcquire))
    a[].res = runL(mkSimpleG(false), reg, a[].rid, clk, lsOf(a[].dir), a[].ttl)

suite "W1.6 Negative Saturation, Bounded Queue, and Lease Conflict/Expiry":
  test "C6.2/AC6.3: EventSink bounded wait succeeds before deadline and fails closed past maxWaitMs":
    (proc() =
      let sf = mkClk(100'i64, 1'i64); defer: dealloc(sf.p)
      let deliv = new(seq[string]); var tries = new(int)
      let recSink = newBoundedEventSink(1, 5'i64, sf.c, proc(ln: string): Option[RuntimeError] {.gcsafe.} =
        inc tries[]
        if tries[] <= 2: result = some(makeError(ekChannel, "errEventSinkBusy", "busy", recoverable = true))
        else: deliv[].add(ln); result = none(RuntimeError))
      check(recSink.emitStream(makeStreamEvent(sekRunStart, RunId("rf"), 1, 100, 0)).isNone)
      check(tries[] == 3 and deliv[].len == 1)

      let ss = mkClk(200'i64, 2'i64); defer: dealloc(ss.p)
      let satD = new(seq[string])
      let stuck = newBoundedEventSink(1, 5'i64, ss.c, proc(ln: string): Option[RuntimeError] {.gcsafe.} =
        discard ln; result = some(makeError(ekChannel, "errEventSinkBusy", "full", recoverable = true)))
      check(hasErr(stuck.emitStream(makeStreamEvent(sekRunStart, RunId("rs"), 1, 200, 0)), ekChannel, "errEventSinkSaturated") and satD[].len == 0)
    )()
    when compileOption("threads"):
      (proc() =
        var entered, relFlag: Atomic[bool]; let (ep, rp) = (addr entered, addr relFlag)
        for isTo in [false, true]:
          let toMode = isTo
          entered.store(false, moRelaxed); relFlag.store(false, moRelaxed)
          let sim = mkClk(500'i64, if toMode: 2'i64 else: 1'i64); defer: dealloc(sim.p)
          let lines = new(seq[string])
          let sink = newBoundedEventSink(1, if toMode: 5'i64 else: 100_000'i64, sim.c,
            proc(ln: string): Option[RuntimeError] {.gcsafe.} =
              ep[].store(true, moRelease)
              while not rp[].load(moAcquire):
                if toMode: sleep(1)
              lines[].add(ln); result = none(RuntimeError))
          var a1 = SinkThArg(sink: sink, ev: makeStreamEvent(sekRunStart, RunId("rc"), 1, 500, 0))
          var th: Thread[ptr SinkThArg]; createThread(th, sinkHoldW, addr a1)
          while not entered.load(moAcquire): discard
          if not toMode: relFlag.store(true, moRelease)
          let e2 = sink.emitStream(makeStreamEvent(sekRunEnd, RunId("rc"), 2, 505, 1))
          if toMode: relFlag.store(true, moRelease)
          joinThread(th); check(a1.err.isNone)
          if toMode: check(hasErr(e2, ekChannel, "errEventSinkSaturated") and lines[].len == 1)
          else: check(e2.isNone and lines[].len == 2)
      )()

  test "C6.2/AC6.3/D6: runGraph saturation fails closed with core trace vs NDJSON stream consistency":
    (proc() =
      let sim = mkClk(1000'i64, 1'i64); defer: dealloc(sim.p)
      let buf = new(seq[string])
      let sink = newBoundedEventSink(1, 3'i64, sim.c, proc(ln: string): Option[RuntimeError] {.gcsafe.} =
        if buf[].len < 3: buf[].add(ln); result = none(RuntimeError)
        else: result = some(makeError(ekChannel, "errEventSinkBusy", "full", recoverable = true)))
      let res = runGraph(mkSimpleG(false), mkWorkReg("done"), RunConfig(runId: RunId("sat_cons"), clock: sim.c, eventSink: sink))
      check(res.status == rsFailed and hasErr(res.error, ekChannel, "errEventSinkSaturated") and buf[].len == 3)
      let parsed = parseNdjsonStream(buf[].join("\n") & "\n")
      check(parsed.ok and parsed.events.len == 3 and res.trace.records.len <= parsed.events.len)
      # Cohérence stricte: aucun événement tracé dans le noyau n'est absent du flux NDJSON
      var cur = 0
      for rec in res.trace.records:
        let ek = TkMap[rec.kind]; var matched = false
        while cur < parsed.events.len:
          let ev = parsed.events[cur]; inc cur
          if ev.kind == ek and ev.step == rec.step and ev.nodeId == rec.nodeId: matched = true; break
        check(matched)
    )()

  test "C6.2/AC6.2: fail-closed rejection of events_bad_version.ndjson, events_truncated.ndjson, stream errors":
    let fxDir = "tests/e2e/fixtures/phase2/c5_c6_accounting_events"
    for fx in [(p: fxDir / "events_bad_version.ndjson", k: ekVersion, c: "errUnsupportedSchemaVersion"),
               (p: fxDir / "events_truncated.ndjson", k: ekValidation, c: "errMalformedNdjson")]:
      check(fileExists(fx.p))
      let (insp, strm) = (inspectNdjsonFile(fx.p), parseNdjsonStream(readFile(fx.p)))
      check(not insp.ok and hasErr(insp.error, fx.k, fx.c) and not strm.ok and hasErr(strm.error, fx.k, fx.c))
    check(parseNdjsonLine("""{"eventType":"run_start","runId":"r1","schemaVersion":"1.0","seq":1,"step":0,"timestampMs":1}""").error.get().kind == ekVersion)
    check(parseNdjsonLine("""{"eventType":"bad_evt","runId":"r1","schemaVersion":"1.1","seq":1,"step":0,"timestampMs":1}""").error.get().code == "errUnknownStreamEventType")
    let dupSeq = parseNdjsonStream("{\"eventType\":\"run_start\",\"runId\":\"r1\",\"schemaVersion\":\"1.1\",\"seq\":2,\"step\":0,\"timestampMs\":1}\n" &
      "{\"eventType\":\"run_end\",\"runId\":\"r1\",\"schemaVersion\":\"1.1\",\"seq\":2,\"step\":1,\"timestampMs\":2}\n")
    check(not dupSeq.ok and dupSeq.error.get().code == "errNonMonotonicSeq")

  test "C7.5/AC7.3: csQueue bounded wait releases before deadline and fails closed past queueWaitMs":
    (proc() =
      let lk = mkClk(100'i64); defer: dealloc(lk.p)
      let g = mkQueueG(50); var r = newChannelRouter(lk.c); check(r.init(g).isNone)
      let (e1, e2, e3) = (mkEnv("q1", "p1", "consumer", "ch_q"), mkEnv("q2", "p2", "consumer", "ch_q"), mkEnv("q3", "p3", "consumer", "ch_q"))
      check(r.admit(e1).ok and r.admit(e2).ok)
      lk.p[].store(125'i64, moRelease)
      let d1 = r.deliver(1); check(d1.error.isNone and d1.deliveries[0].envelopes[0].id == "q1" and r.hasPending())
      lk.p[].store(149'i64, moRelease)
      let d2 = r.deliver(2); check(d2.error.isNone and d2.deliveries[0].envelopes[0].id == "q2" and not r.hasPending())
      lk.p[].store(100'i64, moRelease)
      var rTo = newChannelRouter(lk.c)
      check(rTo.init(g).isNone and rTo.admit(e1).ok and rTo.admit(e2).ok and rTo.admit(e3).ok)
      lk.p[].store(150'i64, moRelease)
      check(hasErr(rTo.deliver(1).error, ekChannel, "errChannelQueueWaitTimeout"))

      let reg: NodeRegistry = @[
        ("prod", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          result = NodeOutcome(outbound: @[mkEnv("m-" & $ctx.node.id, $ctx.node.id, "consumer", "ch_q")]))),
        ("cons", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
          result = NodeOutcome(deltas: @[Delta(slotId: SlotId("merged_out"), op: doSet, value: %("cnt=" & $ctx.inbox.len))],
            outbound: @[mkEnv("done-c", $ctx.node.id, "end", "ch_dir", mkControl)])))
      ]
      let okClk = mkClk(1000'i64, 1'i64); defer: dealloc(okClk.p)
      let okRun = runGraph(g, reg, RunConfig(runId: RunId("q_ok"), clock: okClk.c, channelRouter: some(newChannelRouter(okClk.c))))
      check(okRun.status == rsCompleted and okRun.finalState.getSlot(SlotId("merged_out")).get().getStr() == "cnt=3")
      let failClk = mkClk(1000'i64, 30'i64); defer: dealloc(failClk.p)
      let failRun = runGraph(g, reg, RunConfig(runId: RunId("q_to"), clock: failClk.c, channelRouter: some(newChannelRouter(failClk.c))))
      check(failRun.status == rsFailed and hasErr(failRun.error, ekChannel, "errChannelQueueWaitTimeout"))
      check(hasTraceErr(failRun.trace, "errChannelQueueWaitTimeout"))
    )()

  test "C7.5/AC7.3: exercise c7_queue_saturation_timeout.json via graphFromJson, router, and runGraph":
    (proc() =
      let fxPath = "tests/e2e/fixtures/phase2/c7_c8_joins_subgraphs/c7_queue_saturation_timeout.json"
      check(fileExists(fxPath))
      let norm = normalizeGraphJson(parseJson(readFile(fxPath))); check(norm.ok)
      let rt = graphFromJson(graphToJson(norm.graph)); check(rt.issue.isNone)
      let g = rt.graph; check(validateGraph(g).ok)
      let qCh = g.findChannel(ChannelId("ch_q"))
      check(qCh.isSome and qCh.get().semantics == csQueue and qCh.get().capacity == 1 and qCh.get().queueWaitMs == 1)

      let lk = mkClk(1000'i64); defer: dealloc(lk.p)
      var r = newChannelRouter(lk.c); check(r.init(g).isNone)
      for src in ["p1", "p2", "p3"]: check(r.admit(mkEnv("fx-" & src, src, "consumer", "ch_q")).ok)
      lk.p[].store(1001'i64, moRelease)
      check(hasErr(r.deliver(1).error, ekChannel, "errChannelQueueWaitTimeout"))

      let rolesRes = loadRolesDir("tests/e2e/fixtures/phase2/c5_c6_accounting_events/roles"); check(rolesRes.ok)
      let tmpDir = mkTmp("fx_qto"); defer: (if dirExists(tmpDir): removeDir(tmpDir))
      let deps = RoleRuntimeDeps(llmClient: newEchoMockClient("mock-model"), toolProvider: defaultToolProvider(tmpDir),
        roles: rolesRes.catalog.roles, channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter())
      let sim = mkClk(1000'i64, 2'i64); defer: dealloc(sim.p)
      let evs = new(seq[StreamEvent])
      let runRes = runGraph(g, buildNodeRegistry(deps, g), RunConfig(runId: RunId("fx_q_sat"), clock: sim.c,
        channelRouter: some(newChannelRouter(sim.c)), eventSink: newMemoryEventSink(evs)))
      check(runRes.status == rsFailed and hasErr(runRes.error, ekChannel, "errChannelQueueWaitTimeout"))
      check(hasTraceErr(runRes.trace, "errChannelQueueWaitTimeout") and hasStreamErr(evs[], "errChannelQueueWaitTimeout"))
    )()

  test "C2.2/AC2.1: competing lease acquisition refused fail-closed before any provider effect runs":
    (proc() =
      let tmpDir = mkTmp("c22"); defer: (if dirExists(tmpDir): removeDir(tmpDir))
      let ls = lsOf(tmpDir / "store"); let memLs = newMemoryLeaseStore(); let aid = aidOf("dup-run")
      for sc in [ls, memLs]:
        check(acquireActivationLease(sc, aid, 1000'i64, 5000'i64).ok)
        check(hasErr(acquireActivationLease(sc, aid, 5999'i64, 5000'i64).err, ekContract, "errLeaseRefused"))

      var calls: Atomic[int]; calls.store(0, moRelaxed)
      let reg = mkWorkReg("unused", addr calls)
      let clk = Clock(nowMs: proc(): int64 {.gcsafe.} = result = 2000'i64)
      let unrouted = runL(mkSimpleG(false), reg, "dup-run", clk, ls, 5000'i64)
      check(calls.load(moRelaxed) == 0 and unrouted.status == rsFailed and hasErr(unrouted.error, ekContract, "errLeaseRefused"))

      check(acquireActivationLease(ls, aidOf("dup-err"), 1000'i64, 5000'i64).ok)
      let routed = runL(mkSimpleG(true), reg, "dup-err", clk, ls, 5000'i64)
      check(calls.load(moRelaxed) == 0 and routed.status == rsCompleted and hasTraceErr(routed.trace, "errLeaseRefused"))

      when compileOption("threads"):
        let raceAid = aidOf("race"); var args: array[6, LeaseRaceArg]; var ths: array[6, Thread[ptr LeaseRaceArg]]
        for i in 0 .. 5: args[i] = LeaseRaceArg(dir: tmpDir / "store", aid: raceAid)
        for i in 0 .. 5: createThread(ths[i], leaseRaceW, addr args[i])
        joinThreads(ths)
        var wins, refusals = 0
        for i in 0 .. 5:
          if args[i].won: inc wins
          if args[i].refused: inc refusals
        check(wins == 1 and refusals == 5)
    )()

  test "C2.3/C2.4/AC2.2/AC2.3: Clock expiry, epoch takeover >= 2, and stale publish rejected ekStale":
    (proc() =
      let tmpDir = mkTmp("c23"); defer: (if dirExists(tmpDir): removeDir(tmpDir))
      let ls = lsOf(tmpDir / "store"); let aid = aidOf("exp-unit")
      let a1 = acquireActivationLease(ls, aid, 1000'i64, 500'i64)
      check(a1.ok and a1.lease.epoch == 1'i64 and not isLeaseExpired(a1.lease, 1499'i64) and isLeaseExpired(a1.lease, 1500'i64))
      check(not acquireActivationLease(ls, aid, 1499'i64, 500'i64).ok)
      let a2 = acquireActivationLease(ls, aid, 1500'i64, 500'i64)
      check(a2.ok and a2.lease.epoch >= 2'i64)
      check(hasErr(verifyAndReleaseLease(ls, a1.lease, 1600'i64), ekStale, "errStaleEpoch"))
      check(verifyAndReleaseLease(ls, a2.lease, 1600'i64).isNone)

      let lk = mkClk(1000'i64); defer: dealloc(lk.p)
      let expRes = runL(mkSimpleG(false), mkWorkReg("expired_out", nil, lk.p, 1500'i64), "exp-single", lk.c, ls)
      check(expRes.status == rsFailed and hasErr(expRes.error, ekStale, "errStaleEpoch") and not expRes.finalState.hasSlot(SlotId("out")))

      when compileOption("threads"):
        var w1Entered, w1Release: Atomic[bool]; var w1Calls, w2Calls: Atomic[int]; var clkBox: Atomic[int64]
        w1Entered.store(false, moRelaxed); w1Release.store(false, moRelaxed)
        w1Calls.store(0, moRelaxed); w2Calls.store(0, moRelaxed); clkBox.store(1000'i64, moRelaxed)
        var w1Arg = LeaseRunArg(dir: tmpDir / "store", rid: "takeover-sat", val: "stale_w1",
          ttl: 500'i64, clk: addr clkBox, ent: addr w1Entered, rel: addr w1Release, cal: addr w1Calls)
        var t1: Thread[ptr LeaseRunArg]; createThread(t1, leaseRunW, addr w1Arg)
        while not w1Entered.load(moAcquire): sleep(1)

        clkBox.store(2000'i64, moRelease)
        let clk2 = Clock(nowMs: proc(): int64 {.gcsafe.} = result = clkBox.load(moAcquire))
        let res2 = runL(mkSimpleG(false), mkWorkReg("fresh_w2", addr w2Calls), "takeover-sat", clk2, ls)
        check(res2.status == rsCompleted and res2.finalState.getSlot(SlotId("out")).get().getStr() == "fresh_w2" and w2Calls.load(moAcquire) == 1)

        w1Release.store(true, moRelease); joinThread(t1)
        check(w1Calls.load(moAcquire) == 1 and w1Arg.res.status == rsFailed and hasErr(w1Arg.res.error, ekStale, "errStaleEpoch"))
        check(not w1Arg.res.finalState.hasSlot(SlotId("out")))
        var sawStale = false
        for rec in w1Arg.res.trace.records:
          check(rec.kind != teDeltaApplied)
          if rec.kind == teEnvelopeSent: check(rec.nodeId != NodeId("worker"))
          if rec.kind == teError and rec.details{"kind"}.getStr() == "stale" and rec.details{"code"}.getStr() == "errStaleEpoch": sawStale = true
        check(sawStale)
        let postRead = ls.read(aidOf("takeover-sat"))
        check(postRead.found and postRead.lease.epoch >= 2'i64 and postRead.lease.released)
    )()
