## Flux d'événements NDJSON versionné, saturation bornée et timeline (C6, AC6.1-AC6.3, SI-14).
import std/[json, options, strutils, locks]
import ./[ids, types]

type
  OE = Option[RuntimeError]
  SE = proc(ev: StreamEvent): OE {.gcsafe.}
  TimelineStep* = object
    step*, readyCount*: int
    startSeq*, endSeq*, startedAtMs*, endedAtMs*: int64
  TimelineActivation* = object
    nodeId*: NodeId
    step*, attempt*: int
    branch*, verdict*, status*: string
    epoch*, startSeq*, endSeq*: int64
  TimelineLlmCall* = object
    seq*: int64
    step*: int
    nodeId*: NodeId
    roleId*, model*, status*, attemptId*: string
    usage*: JsonNode
  TimelineToolCall* = object
    seq*, durationMs*: int64
    step*: int
    nodeId*: NodeId
    toolName*, verdict*: string
  TimelineBarrierDecision* = object
    seq*: int64
    step*: int
    nodeId*: NodeId
    channelId*, decision*: string
    details*: JsonNode
  TimelineConflict* = object
    seq*: int64
    step*: int
    slotId*: string
    winner*: NodeId
    overridden*: seq[NodeId]
    details*: JsonNode
  TimelineAttemptState* = object
    attemptId*, status*: string
    reservedMicroUsd*: int64
    settledMicroUsd*: Option[int64]
  TimelineAccountingSummary* = object
    reservedMicroUsd*, settledMicroUsd*, unknownHeldMicroUsd*, releasedMicroUsd*: int64
    reserveCount*, settleCount*, unknownCount*, releasedCount*: int
    unknownAttempts*: seq[string]
    attemptStates*: seq[TimelineAttemptState]
  TimelineError* = object
    seq*: int64
    step*: int
    nodeId*: NodeId
    kind*, code*, message*: string
    details*: JsonNode
  RunTimeline* = object
    schemaVersion*, graphId*, status*: string
    runId*: RunId
    eventCount*: int
    firstSeq*, lastSeq*, startedAtMs*, endedAtMs*: int64
    steps*: seq[TimelineStep]
    activations*: seq[TimelineActivation]
    llmCalls*: seq[TimelineLlmCall]
    toolCalls*: seq[TimelineToolCall]
    barrierDecisions*: seq[TimelineBarrierDecision]
    resolvedConflicts*: seq[TimelineConflict]
    accountingSummary*: TimelineAccountingSummary
    errors*: seq[TimelineError]
  MS = ref object
    lock: Lock
    outS: ref seq[StreamEvent]
  BS = ref object
    lock: Lock
    cap, inFlight: int
    waitMs: int64
    clock: Clock
    onEmit: proc(line: string): OE {.gcsafe.}
    onInfo: proc(ev: InfoEvent) {.gcsafe.}
  AO = object
    emit: SE
    clock: Clock
    nextSeq: proc(): int64 {.gcsafe.}
    stepFn: proc(): int {.gcsafe.}
    runId: RunId

proc `%`(x: NodeId): JsonNode =
  result = %($x)
proc `%`(x: RunId): JsonNode =
  result = %($x)
proc normP(p: JsonNode): JsonNode =
  result = if p.isNil or p.kind == JNull: newJObject() else: canonicalJson(p)
proc vErr(c, m: string, n = NodeId(""), s = 0): OE =
  result = some(makeError(ekValidation, c, m, n, s))
proc sErr(m: string, n = NodeId(""), s = 0): OE =
  result = some(makeError(ekChannel, "errEventSinkSaturated", m, n, s))
proc parseStreamEventKind*(s: string): Option[StreamEventKind] =
  ## Parse strict d'un StreamEventKind fermé (C6).
  for k in StreamEventKind:
    if $k == s:
      result = some(k); return
  result = none(StreamEventKind)
proc makeStreamEvent*(kind: StreamEventKind, runId: RunId, seq, timestampMs: int64,
                      step: int = 0, nodeId: NodeId = NodeId(""), status: string = "",
                      payload: JsonNode = nil): StreamEvent =
  ## Construit un StreamEvent versionné 1.1 (C6).
  result = StreamEvent(schemaVersion: CurrentSchemaVersion, seq: seq, timestampMs: timestampMs,
    runId: runId, step: step, kind: kind, nodeId: nodeId, status: status, payload: normP(payload))
proc streamEventToJson*(ev: StreamEvent): JsonNode =
  ## Sérialise un StreamEvent en JSON canonique 1.1 (R12).
  let p = normP(ev.payload)
  var o = %*{"eventType": $ev.kind, "runId": $ev.runId, "schemaVersion": CurrentSchemaVersion,
    "seq": ev.seq, "step": ev.step, "timestampMs": ev.timestampMs}
  if not ev.nodeId.isEmpty(): o["nodeId"] = ev.nodeId.toJson()
  if ev.status.len > 0: o["status"] = %ev.status
  if p.kind != JObject or p.len > 0: o["payload"] = p
  if ev.kind in sekAccountingReserve..sekAccountingReleaseBeforeSend and p.kind == JObject and p.len > 0:
    let ac = p{"accounting"}
    o["accounting"] = if not ac.isNil and ac.kind == JObject: ac else: p
  result = canonicalJson(o)
proc toNdjsonLine*(ev: StreamEvent): string =
  ## Sérialise un StreamEvent en ligne NDJSON canonique (C6).
  result = toCanonicalJsonString(streamEventToJson(ev), prettyMode = false)
proc streamEventFromJson*(node: JsonNode): tuple[ok: bool, event: StreamEvent, error: OE] =
  ## Décode un StreamEvent en mode fermé sur 1.1 (AC6.2).
  var z = StreamEvent()
  template fail(c, m: string) = (result = (false, z, vErr(c, m)); return)
  if node.isNil or node.kind != JObject: fail("errMalformedNdjson", "Not obj")
  let vi = checkStrictSchemaVersion(node, CurrentSchemaVersion)
  if vi.isSome: result = (false, z, some(makeError(ekVersion, vi.get().code, vi.get().message))); return
  let et = node{"eventType"}
  if et.isNil or et.kind != JString: fail("errMalformedNdjson", "No eventType")
  let ko = parseStreamEventKind(et.getStr()); if ko.isNone: fail("errUnknownStreamEventType", "Bad eventType")
  let rn = node{"runId"}
  if rn.isNil or rn.kind != JString or rn.getStr().strip().len == 0: fail("errInvalidStreamEvent", "Empty runId")
  for k in ["seq", "step", "timestampMs"]:
    let f = node{k}; if f.isNil or f.kind != JInt or f.getBiggestInt() < 0: fail("errInvalidStreamEvent", "Bad " & k)
  let sv = node["step"].getInt(); var nidS, stV = ""
  for k in ["nodeId", "status"]:
    let f = node{k}
    if not f.isNil and f.kind != JNull:
      if f.kind != JString: fail("errInvalidStreamEvent", "Bad " & k)
      if k == "nodeId": nidS = f.getStr() else: stV = f.getStr()
  var pVal: JsonNode; let pn = node{"payload"}
  if not pn.isNil:
    if pn.kind notin {JObject, JNull}: fail("errMalformedNdjson", "Bad payload")
    pVal = normP(pn)
  else:
    var ex = newJObject()
    for k, v in node.pairs:
      if k notin ["schemaVersion", "eventType", "seq", "timestampMs", "runId", "step", "nodeId", "status", "payload"]:
        ex[k] = v
    pVal = canonicalJson(ex)
  result = (true, StreamEvent(schemaVersion: node["schemaVersion"].getStr(), seq: node["seq"].getBiggestInt(),
    timestampMs: node["timestampMs"].getBiggestInt(), runId: RunId(rn.getStr()), step: sv,
    kind: ko.get(), nodeId: NodeId(nidS), status: stV, payload: pVal), none(RuntimeError))
proc parseNdjsonLine*(line: string): tuple[ok: bool, event: StreamEvent, error: OE] =
  ## Parse et valide une ligne NDJSON en mode fermé (C6.2).
  let t = line.strip(); if t.len == 0: result = (false, StreamEvent(), vErr("errMalformedNdjson", "Blank")); return
  var p: JsonNode = nil
  try: p = parseJson(t)
  except JsonParsingError as e: result = (false, StreamEvent(), vErr("errMalformedNdjson", e.msg)); return
  result = streamEventFromJson(p)
proc parseNdjsonStream*(content: string): tuple[ok: bool, events: seq[StreamEvent], error: OE] =
  ## Parse et valide un flux NDJSON avec seq monotone (AC6.2).
  if content.strip().len == 0: result = (false, @[], vErr("errMalformedNdjson", "Empty")); return
  var lines = content.splitLines()
  if lines.len > 0 and lines[^1].len == 0: lines.setLen(lines.len - 1)
  var evs: seq[StreamEvent] = @[]; var prev = -1'i64
  for i, ln in lines:
    let r = parseNdjsonLine(ln)
    if not r.ok:
      var e = r.error.get(); e.message = "L" & $(i + 1) & ": " & e.message; result = (false, @[], some(e)); return
    if r.event.seq <= prev: result = (false, @[], vErr("errNonMonotonicSeq", "Bad seq", r.event.nodeId, r.event.step)); return
    prev = r.event.seq; evs.add(r.event)
  result = (true, evs, none(RuntimeError))
proc findF(p: JsonNode, k: string): JsonNode =
  if p.isNil or p.kind != JObject: result = nil; return
  let d = p{k}; if not d.isNil: result = d; return
  for s in ["details", "accounting", "error", "data"]:
    let sub = p{s}; if not sub.isNil and sub.kind == JObject:
      let v = sub{k}; if not v.isNil: result = v; return
  result = nil
proc sf(p: JsonNode, k: string, d = ""): string =
  let n = findF(p, k); result = if not n.isNil and n.kind == JString: n.getStr() else: d
proc inf(p: JsonNode, k: string, d = 0'i64): int64 =
  let n = findF(p, k); result = if not n.isNil and n.kind == JInt: n.getBiggestInt() else: d
proc ps(ev: StreamEvent, p: JsonNode, k1: string, k2 = "", d = "ok"): string =
  result = if ev.status.len > 0: ev.status else: sf(p, k1, if k2.len > 0: sf(p, k2, d) else: d)
proc aidStr(p: JsonNode): string =
  for k in ["attemptId", "activationId"]:
    let n = findF(p, k)
    if not n.isNil:
      if n.kind == JString: result = n.getStr(); return
      if n.kind == JObject: result = toCanonicalJsonString(n); return
  result = ""
proc musdVal(p: JsonNode): int64 =
  for k in ["actualMicroUsd", "settledMicroUsd", "estimateMicroUsd", "reservedMicroUsd", "microUsd", "amountMicroUsd", "costMicroUsd"]:
    let n = findF(p, k); if not n.isNil and n.kind == JInt: result = n.getBiggestInt(); return
  result = 0'i64
proc applyAcct(s: var TimelineAccountingSummary, kind: StreamEventKind, p: JsonNode) =
  let aid = aidStr(p); let amt = musdVal(p); var idx = -1
  template atts: untyped = s.attemptStates
  if aid.len > 0:
    for i, a in atts:
      if a.attemptId == aid: idx = i; break
    if idx < 0: atts.add(TimelineAttemptState(attemptId: aid)); idx = atts.len - 1
  template A: untyped = atts[idx]
  var rel = 0'i64
  if idx >= 0 and A.status == "reserved" and kind != sekAccountingReserve:
    rel = A.reservedMicroUsd; s.reservedMicroUsd = max(0'i64, s.reservedMicroUsd - rel)
  case kind
  of sekAccountingReserve:
    inc s.reserveCount
    if idx < 0 or A.status.len == 0:
      s.reservedMicroUsd += amt
      if idx >= 0: A.status = "reserved"; A.reservedMicroUsd = amt
  of sekAccountingSettle:
    inc s.settleCount
    if idx < 0 or A.status != "settled": s.settledMicroUsd += amt
    if idx >= 0: A.status = "settled"; A.settledMicroUsd = some(amt)
  of sekAccountingUnknown:
    if idx < 0 or A.status != "unknown":
      inc s.unknownCount; s.unknownHeldMicroUsd += rel
    if aid.len > 0 and aid notin s.unknownAttempts: s.unknownAttempts.add(aid)
    if idx >= 0: A.status = "unknown"; A.settledMicroUsd = none(int64)
  of sekAccountingReleaseBeforeSend:
    if idx < 0 or A.status != "released":
      inc s.releasedCount; s.releasedMicroUsd += rel
    if idx >= 0: A.status = "released"; A.settledMicroUsd = none(int64)
  else: discard
proc reconstructTimeline*(events: seq[StreamEvent]): tuple[ok: bool, timeline: RunTimeline, error: OE] =
  ## Reconstruit la timeline complète depuis les StreamEvent (AC6.1).
  template failT(e: OE) = (result = (false, RunTimeline(), e); return)
  if events.len == 0: failT(vErr("errEmptyTimelineEvents", "Empty"))
  var tl = RunTimeline(schemaVersion: CurrentSchemaVersion, firstSeq: -1'i64, lastSeq: -1'i64,
    startedAtMs: -1'i64, endedAtMs: -1'i64, eventCount: events.len)
  var prev = -1'i64; template acts: untyped = tl.activations
  for ev in events:
    let sq = ev.seq; let st = ev.step; let nid = ev.nodeId; let ts = ev.timestampMs
    if ev.schemaVersion notin ["", CurrentSchemaVersion]: failT(some(makeError(ekVersion, "errUnsupportedSchemaVersion", "Bad ver", nid, st)))
    if ev.runId.isEmpty(): failT(vErr("errInvalidStreamEvent", "Empty runId", nid, st))
    if sq <= prev: failT(vErr("errNonMonotonicSeq", "Bad seq", nid, st))
    prev = sq; if tl.runId.isEmpty(): tl.runId = ev.runId
    if tl.firstSeq < 0: tl.firstSeq = sq
    tl.lastSeq = sq; if tl.startedAtMs < 0: tl.startedAtMs = ts
    let p = normP(ev.payload)
    template S(k: string; d = ""): untyped = sf(p, k, d)
    template I(k: string; d = 0'i64): untyped = inf(p, k, d)
    template P(k1: string; k2 = ""; d = "ok"): untyped = ps(ev, p, k1, k2, d)
    case ev.kind
    of sekRunStart, sekRunEnd:
      let gid = S("graphId"); if gid.len > 0 and tl.graphId.len == 0: tl.graphId = gid
      if ev.kind == sekRunStart:
        tl.startedAtMs = ts; if tl.status.len == 0: tl.status = P("status", d = "running")
      else: tl.endedAtMs = ts; tl.status = P("status", d = "completed")
    of sekStepStart, sekStepEnd:
      var f = -1
      for i, s in tl.steps:
        if s.step == st: f = i; break
      if f < 0: tl.steps.add(TimelineStep(step: st, startSeq: sq, startedAtMs: ts)); f = tl.steps.len - 1
      let x = addr tl.steps[f]; let rc = int(I("readyCount"))
      if ev.kind == sekStepStart:
        x[].startSeq = sq; x[].startedAtMs = ts; if rc > 0: x[].readyCount = rc
      else: x[].endSeq = sq; x[].endedAtMs = ts
    of sekActivationStart:
      acts.add(TimelineActivation(nodeId: nid, step: st, attempt: int(I("attempt")),
        branch: S("branch"), verdict: S("verdict"), status: P("status", d = "started"), epoch: I("epoch"), startSeq: sq))
    of sekActivationEnd:
      let br = S("branch"); let att = int(I("attempt", -1)); let vd = P("verdict", "status"); let sv = P("status", d = vd); var m = -1
      for i in countdown(acts.len - 1, 0):
        let a = acts[i]
        if a.nodeId == nid and a.endSeq == 0 and (br.len == 0 or a.branch == br) and (att < 0 or a.attempt == att):
          m = i; break
      if m < 0: acts.add(TimelineActivation(nodeId: nid, step: st, attempt: max(0, att), branch: br, startSeq: sq)); m = acts.len - 1
      let a = addr acts[m]; a[].endSeq = sq; a[].verdict = vd; a[].status = sv
      let ep = I("epoch"); if ep > 0: a[].epoch = ep
    of sekLlmCall:
      let u = findF(p, "usage")
      tl.llmCalls.add(TimelineLlmCall(seq: sq, step: st, nodeId: nid, roleId: S("roleId"), model: S("model"),
        status: P("status"), attemptId: aidStr(p), usage: if u.isNil: newJNull() else: u))
    of sekToolCall:
      tl.toolCalls.add(TimelineToolCall(seq: sq, durationMs: I("durationMs", I("duration")),
        step: st, nodeId: nid, toolName: S("toolName"), verdict: P("verdict", "status")))
    of sekBarrierDecision:
      tl.barrierDecisions.add(TimelineBarrierDecision(seq: sq, step: st, nodeId: nid,
        channelId: S("channelId"), decision: P("decision", "action", ""), details: p))
    of sekConflictResolved:
      var ovr: seq[NodeId] = @[]; let oN = findF(p, "overridden")
      if not oN.isNil and oN.kind == JArray:
        for it in oN.items: (if it.kind == JString: ovr.add(NodeId(it.getStr())))
      tl.resolvedConflicts.add(TimelineConflict(seq: sq, step: st, slotId: S("slotId"),
        winner: NodeId(S("winner")), overridden: ovr, details: p))
    of sekAccountingReserve..sekAccountingReleaseBeforeSend:
      applyAcct(tl.accountingSummary, ev.kind, p)
    of sekError:
      tl.errors.add(TimelineError(seq: sq, step: st, nodeId: nid, kind: S("kind", P("kind", d = "error")),
        code: S("code"), message: S("message"), details: p))
    else: discard
  if tl.status.len == 0: tl.status = if tl.errors.len > 0: "failed" else: "unknown"
  result = (true, tl, none(RuntimeError))
proc timelineToJson*(tl: RunTimeline): JsonNode =
  ## Sérialise une RunTimeline en JSON canonique trié (R12).
  result = canonicalJson(%tl)
proc newMemoryEventSink*(eventsOut: ref seq[StreamEvent] = nil): EventSink =
  ## Construit un EventSink thread-safe en mémoire (I3, C6).
  let tgt = if eventsOut.isNil: new(seq[StreamEvent]) else: eventsOut
  var st = MS(outS: tgt); initLock(st.lock)
  result = EventSink(
    emit: proc(ev: InfoEvent) {.gcsafe.} =
      let sev = makeStreamEvent(sekInfo, RunId("memory"), ev.seq, ev.timestampMs, 0, ev.nodeId, ev.kind, infoEventToJson(ev))
      acquire(st.lock); try: st.outS[].add(sev) finally: release(st.lock),
    emitStream: proc(ev: StreamEvent): OE {.gcsafe.} =
      var c = ev; c.schemaVersion = CurrentSchemaVersion; c.payload = normP(ev.payload)
      acquire(st.lock); try: st.outS[].add(c) finally: release(st.lock)
      result = none(RuntimeError)
  )
proc nowClk(c: Clock): int64 =
  result = if c.nowMs.isNil: 0'i64 else: c.nowMs()
proc waitStep(c: Clock, dl: int64, prev: var int64, stag: var int): bool =
  let cur = nowClk(c)
  if cur >= dl: result = false; return
  if cur == prev:
    stag = stag + 1; if stag >= 1024: result = false; return
  else: prev = cur; stag = 0
  result = true
proc newBoundedEventSink*(maxCapacity: int, maxWaitMs: int64, clock: Clock,
                          onEmit: proc(line: string): OE {.gcsafe.},
                          onInfo: proc(ev: InfoEvent) {.gcsafe.} = nil): EventSink =
  ## Construit un EventSink borné avec échec fermé à saturation (AC6.3).
  var st = BS(cap: maxCapacity, waitMs: max(0'i64, maxWaitMs), clock: clock, onEmit: onEmit, onInfo: onInfo)
  initLock(st.lock)
  result = EventSink(
    emit: proc(ev: InfoEvent) {.gcsafe.} =
      if not st.onInfo.isNil: st.onInfo(ev),
    emitStream: proc(ev: StreamEvent): OE {.gcsafe.} =
      template sat(): untyped = sErr("Saturated", ev.nodeId, ev.step)
      if st.onEmit.isNil: result = sat(); return
      let t0 = nowClk(st.clock); let dl = t0 + st.waitMs; var prev = t0; var stag = 0; var acq = false
      template ws(): untyped = waitStep(st.clock, dl, prev, stag)
      while true:
        acquire(st.lock)
        if st.cap > 0 and st.inFlight < st.cap: st.inFlight = st.inFlight + 1; acq = true; release(st.lock); break
        release(st.lock)
        if not ws(): result = sat(); return
      let ln = toNdjsonLine(ev)
      try:
        while true:
          let dErr = st.onEmit(ln); if dErr.isNone: result = none(RuntimeError); break
          let e = dErr.get()
          if e.kind == ekChannel and e.recoverable:
            if not ws(): result = sat(); break
          else: result = dErr; break
      finally:
        if acq: acquire(st.lock); st.inFlight = max(0, st.inFlight - 1); release(st.lock)
  )
proc emitAcct(obs: AO, r: OE, kind: StreamEventKind, id: AttemptId, sc: AccountingScope, ex: JsonNode = nil): OE =
  if r.isSome: result = r; return
  if obs.emit.isNil: result = none(RuntimeError); return
  let (op, stStr) = case kind
    of sekAccountingReserve: ("reserve", "reserved")
    of sekAccountingSettle: ("settle", "settled")
    of sekAccountingUnknown: ("unknown", "unknown")
    else: ("releaseBeforeSend", "released")
  var sO = %*{"runId": $sc.runId}; if sc.subgraphId.isSome: sO["subgraphId"] = %sc.subgraphId.get()
  var p = %*{"attemptId": %*{"attempt": int64(id.attempt), "branch": id.branch, "nodeId": $id.nodeId, "runId": $id.runId}, "op": op, "scope": sO}
  if not ex.isNil and ex.kind == JObject:
    for k, v in ex.pairs: p[k] = v
  let s = if not obs.nextSeq.isNil: obs.nextSeq() else: 1'i64
  let st = if not obs.stepFn.isNil: obs.stepFn() else: 0
  result = obs.emit(makeStreamEvent(kind, if not obs.runId.isEmpty(): obs.runId else: id.runId, s, nowClk(obs.clock), st, id.nodeId, stStr, p))
proc wrapAccountingWithEventSink*(sink: AccountingSink, emitStream: SE, clock: Clock,
                                  nextSeq: proc(): int64 {.gcsafe.}, stepProvider: proc(): int {.gcsafe.},
                                  runId: RunId): AccountingSink =
  ## Enveloppe AccountingSink pour observer en StreamEvent (C6.3).
  let obs = AO(emit: emitStream, clock: clock, nextSeq: nextSeq, stepFn: stepProvider, runId: runId)
  template chk(resV: var OE, fn, call, k, ex) =
    if fn.isNil: resV = some(makeError(ekContract, "errInvalidAccountingSink", "nil sink op", id.nodeId)); return
    resV = emitAcct(obs, call, k, id, sc, ex)
  result = AccountingSink(
    reserve: proc(id: AttemptId, sc: AccountingScope, est: int64): OE {.gcsafe.} =
      chk(result, sink.reserve, sink.reserve(id, sc, est), sekAccountingReserve, %*{"estimateMicroUsd": est, "microUsd": est}),
    settle: proc(id: AttemptId, sc: AccountingScope, act: int64, u: JsonNode): OE {.gcsafe.} =
      chk(result, sink.settle, sink.settle(id, sc, act, u), sekAccountingSettle,
        %*{"actualMicroUsd": act, "microUsd": act, "usage": if u.isNil: newJNull() else: canonicalJson(u)}),
    markUnknown: proc(id: AttemptId, sc: AccountingScope): OE {.gcsafe.} =
      chk(result, sink.markUnknown, sink.markUnknown(id, sc), sekAccountingUnknown, nil),
    releaseBeforeSend: proc(id: AttemptId, sc: AccountingScope): OE {.gcsafe.} =
      chk(result, sink.releaseBeforeSend, sink.releaseBeforeSend(id, sc), sekAccountingReleaseBeforeSend, nil),
    snapshot: sink.snapshot
  )
