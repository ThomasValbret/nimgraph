## Puits EventSink (mémoire, borné à saturation fermée) et observateur comptable (C6, AC6.3, SI-14).
import std/[json, options, locks]
import ./[ids, types, events_codec]

type
  OE = Option[RuntimeError]
  SE = proc(ev: StreamEvent): OE {.gcsafe.}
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

proc sErr(m: string, n = NodeId(""), s = 0): OE =
  result = some(makeError(ekChannel, "errEventSinkSaturated", m, n, s))

proc nowClk(c: Clock): int64 =
  result = if c.nowMs.isNil: 0'i64 else: c.nowMs()

proc waitStep(c: Clock, dl: int64, prev: var int64, stag: var int): bool =
  let cur = nowClk(c)
  if cur >= dl:
    result = false
    return
  if cur == prev:
    stag = stag + 1
    if stag >= 1024:
      result = false
      return
  else:
    prev = cur
    stag = 0
  result = true

proc newMemoryEventSink*(eventsOut: ref seq[StreamEvent] = nil): EventSink =
  ## Construit un EventSink thread-safe en mémoire (I3, C6).
  let tgt = if eventsOut.isNil: new(seq[StreamEvent]) else: eventsOut
  var st = MS(outS: tgt)
  initLock(st.lock)
  result = EventSink(
    emit: proc(ev: InfoEvent) {.gcsafe.} =
      let sev = makeStreamEvent(sekInfo, RunId("memory"), ev.seq, ev.timestampMs, 0, ev.nodeId, ev.kind, infoEventToJson(ev))
      acquire(st.lock)
      try:
        st.outS[].add(sev)
      finally:
        release(st.lock),
    emitStream: proc(ev: StreamEvent): OE {.gcsafe.} =
      var c = ev
      c.schemaVersion = CurrentSchemaVersion
      c.payload = normEventPayload(ev.payload)
      acquire(st.lock)
      try:
        st.outS[].add(c)
      finally:
        release(st.lock)
      result = none(RuntimeError)
  )

proc newBoundedEventSink*(maxCapacity: int, maxWaitMs: int64, clock: Clock,
                          onEmit: proc(line: string): OE {.gcsafe.},
                          onInfo: proc(ev: InfoEvent) {.gcsafe.} = nil): EventSink =
  ## Construit un EventSink borné avec échec fermé à saturation (AC6.3).
  var st = BS(cap: maxCapacity, waitMs: max(0'i64, maxWaitMs), clock: clock, onEmit: onEmit, onInfo: onInfo)
  initLock(st.lock)
  result = EventSink(
    emit: proc(ev: InfoEvent) {.gcsafe.} =
      if not st.onInfo.isNil:
        st.onInfo(ev),
    emitStream: proc(ev: StreamEvent): OE {.gcsafe.} =
      template sat(): untyped = sErr("Saturated", ev.nodeId, ev.step)
      if st.onEmit.isNil:
        result = sat()
        return
      let t0 = nowClk(st.clock)
      let dl = t0 + st.waitMs
      var prev = t0
      var stag = 0
      var acq = false
      template ws(): untyped = waitStep(st.clock, dl, prev, stag)
      while true:
        acquire(st.lock)
        if st.cap > 0 and st.inFlight < st.cap:
          st.inFlight = st.inFlight + 1
          acq = true
          release(st.lock)
          break
        release(st.lock)
        if not ws():
          result = sat()
          return
      let ln = toNdjsonLine(ev)
      try:
        while true:
          let dErr = st.onEmit(ln)
          if dErr.isNone:
            result = none(RuntimeError)
            break
          let e = dErr.get()
          if e.kind == ekChannel and e.recoverable:
            if not ws():
              result = sat()
              break
          else:
            result = dErr
            break
      finally:
        if acq:
          acquire(st.lock)
          st.inFlight = max(0, st.inFlight - 1)
          release(st.lock)
  )

proc emitAcct(obs: AO, r: OE, kind: StreamEventKind, id: AttemptId, sc: AccountingScope, ex: JsonNode = nil): OE =
  if r.isSome:
    result = r
    return
  if obs.emit.isNil:
    result = none(RuntimeError)
    return
  let (op, stStr) = case kind
    of sekAccountingReserve: ("reserve", "reserved")
    of sekAccountingSettle: ("settle", "settled")
    of sekAccountingUnknown: ("unknown", "unknown")
    else: ("releaseBeforeSend", "released")
  var sO = %*{"runId": $sc.runId}
  if sc.subgraphId.isSome:
    sO["subgraphId"] = %sc.subgraphId.get()
  var p = %*{
    "attemptId": %*{"attempt": int64(id.attempt), "branch": id.branch, "nodeId": $id.nodeId, "runId": $id.runId},
    "op": op,
    "scope": sO
  }
  if not ex.isNil and ex.kind == JObject:
    for k, v in ex.pairs:
      p[k] = v
  let s = if not obs.nextSeq.isNil: obs.nextSeq() else: 1'i64
  let st = if not obs.stepFn.isNil: obs.stepFn() else: 0
  result = obs.emit(makeStreamEvent(kind, if not obs.runId.isEmpty(): obs.runId else: id.runId, s, nowClk(obs.clock), st, id.nodeId, stStr, p))

proc wrapAccountingWithEventSink*(sink: AccountingSink, emitStream: SE, clock: Clock,
                                  nextSeq: proc(): int64 {.gcsafe.}, stepProvider: proc(): int {.gcsafe.},
                                  runId: RunId): AccountingSink =
  ## Enveloppe AccountingSink pour observer en StreamEvent (C6.3).
  let obs = AO(emit: emitStream, clock: clock, nextSeq: nextSeq, stepFn: stepProvider, runId: runId)
  template chk(resV: var OE, fn, call, k, ex) =
    if fn.isNil:
      resV = some(makeError(ekContract, "errInvalidAccountingSink", "nil sink op", id.nodeId))
      return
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
