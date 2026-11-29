## Reconstruction et sérialisation canonique de la timeline d'un run (C6, AC6.1, R12).
import std/[json, options]
import ./[ids, types, events_codec]

type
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

proc `%`(x: NodeId): JsonNode =
  result = %($x)

proc `%`(x: RunId): JsonNode =
  result = %($x)

proc findF(p: JsonNode, k: string): JsonNode =
  if p.isNil or p.kind != JObject:
    result = nil
    return
  let d = p{k}
  if not d.isNil:
    result = d
    return
  for s in ["details", "accounting", "error", "data"]:
    let sub = p{s}
    if not sub.isNil and sub.kind == JObject:
      let v = sub{k}
      if not v.isNil:
        result = v
        return
  result = nil

proc sf(p: JsonNode, k: string, d = ""): string =
  let n = findF(p, k)
  result = if not n.isNil and n.kind == JString: n.getStr() else: d

proc inf(p: JsonNode, k: string, d = 0'i64): int64 =
  let n = findF(p, k)
  result = if not n.isNil and n.kind == JInt: n.getBiggestInt() else: d

proc ps(ev: StreamEvent, p: JsonNode, k1: string, k2 = "", d = "ok"): string =
  result = if ev.status.len > 0: ev.status else: sf(p, k1, if k2.len > 0: sf(p, k2, d) else: d)

proc aidStr(p: JsonNode): string =
  for k in ["attemptId", "activationId"]:
    let n = findF(p, k)
    if not n.isNil:
      if n.kind == JString:
        result = n.getStr()
        return
      if n.kind == JObject:
        result = toCanonicalJsonString(n)
        return
  result = ""

proc musdVal(p: JsonNode): int64 =
  for k in ["actualMicroUsd", "settledMicroUsd", "estimateMicroUsd", "reservedMicroUsd", "microUsd", "amountMicroUsd", "costMicroUsd"]:
    let n = findF(p, k)
    if not n.isNil and n.kind == JInt:
      result = n.getBiggestInt()
      return
  result = 0'i64

proc applyAcct(s: var TimelineAccountingSummary, kind: StreamEventKind, p: JsonNode) =
  let aid = aidStr(p)
  let amt = musdVal(p)
  var idx = -1
  template atts: untyped = s.attemptStates
  if aid.len > 0:
    for i, a in atts:
      if a.attemptId == aid:
        idx = i
        break
    if idx < 0:
      atts.add(TimelineAttemptState(attemptId: aid))
      idx = atts.len - 1
  template A: untyped = atts[idx]
  var rel = 0'i64
  if idx >= 0 and A.status == "reserved" and kind != sekAccountingReserve:
    rel = A.reservedMicroUsd
    s.reservedMicroUsd = max(0'i64, s.reservedMicroUsd - rel)
  case kind
  of sekAccountingReserve:
    inc s.reserveCount
    if idx < 0 or A.status.len == 0:
      s.reservedMicroUsd += amt
      if idx >= 0:
        A.status = "reserved"
        A.reservedMicroUsd = amt
  of sekAccountingSettle:
    inc s.settleCount
    if idx < 0 or A.status != "settled":
      s.settledMicroUsd += amt
    if idx >= 0:
      A.status = "settled"
      A.settledMicroUsd = some(amt)
  of sekAccountingUnknown:
    if idx < 0 or A.status != "unknown":
      inc s.unknownCount
      s.unknownHeldMicroUsd += rel
    if aid.len > 0 and aid notin s.unknownAttempts:
      s.unknownAttempts.add(aid)
    if idx >= 0:
      A.status = "unknown"
      A.settledMicroUsd = none(int64)
  of sekAccountingReleaseBeforeSend:
    if idx < 0 or A.status != "released":
      inc s.releasedCount
      s.releasedMicroUsd += rel
    if idx >= 0:
      A.status = "released"
      A.settledMicroUsd = none(int64)
  else:
    discard

proc reconstructTimeline*(events: seq[StreamEvent]): tuple[ok: bool, timeline: RunTimeline, error: Option[RuntimeError]] =
  ## Reconstruit la timeline complète depuis les StreamEvent (AC6.1).
  template failT(e: Option[RuntimeError]) =
    result = (false, RunTimeline(), e)
    return
  if events.len == 0:
    failT(eventValidationErr("errEmptyTimelineEvents", "Empty"))
  var tl = RunTimeline(
    schemaVersion: CurrentSchemaVersion,
    firstSeq: -1'i64,
    lastSeq: -1'i64,
    startedAtMs: -1'i64,
    endedAtMs: -1'i64,
    eventCount: events.len
  )
  var prev = -1'i64
  template acts: untyped = tl.activations
  for ev in events:
    let sq = ev.seq
    let st = ev.step
    let nid = ev.nodeId
    let ts = ev.timestampMs
    if ev.schemaVersion notin ["", CurrentSchemaVersion]:
      failT(some(makeError(ekVersion, "errUnsupportedSchemaVersion", "Bad ver", nid, st)))
    if ev.runId.isEmpty():
      failT(eventValidationErr("errInvalidStreamEvent", "Empty runId", nid, st))
    if sq <= prev:
      failT(eventValidationErr("errNonMonotonicSeq", "Bad seq", nid, st))
    prev = sq
    if tl.runId.isEmpty():
      tl.runId = ev.runId
    if tl.firstSeq < 0:
      tl.firstSeq = sq
    tl.lastSeq = sq
    if tl.startedAtMs < 0:
      tl.startedAtMs = ts
    let p = normEventPayload(ev.payload)
    template S(k: string; d = ""): untyped = sf(p, k, d)
    template I(k: string; d = 0'i64): untyped = inf(p, k, d)
    template P(k1: string; k2 = ""; d = "ok"): untyped = ps(ev, p, k1, k2, d)
    case ev.kind
    of sekRunStart, sekRunEnd:
      let gid = S("graphId")
      if gid.len > 0 and tl.graphId.len == 0:
        tl.graphId = gid
      if ev.kind == sekRunStart:
        tl.startedAtMs = ts
        if tl.status.len == 0:
          tl.status = P("status", d = "running")
      else:
        tl.endedAtMs = ts
        tl.status = P("status", d = "completed")
    of sekStepStart, sekStepEnd:
      var f = -1
      for i, s in tl.steps:
        if s.step == st:
          f = i
          break
      if f < 0:
        tl.steps.add(TimelineStep(step: st, startSeq: sq, startedAtMs: ts))
        f = tl.steps.len - 1
      let x = addr tl.steps[f]
      let rc = int(I("readyCount"))
      if ev.kind == sekStepStart:
        x[].startSeq = sq
        x[].startedAtMs = ts
        if rc > 0:
          x[].readyCount = rc
      else:
        x[].endSeq = sq
        x[].endedAtMs = ts
    of sekActivationStart:
      acts.add(TimelineActivation(
        nodeId: nid,
        step: st,
        attempt: int(I("attempt")),
        branch: S("branch"),
        verdict: S("verdict"),
        status: P("status", d = "started"),
        epoch: I("epoch"),
        startSeq: sq
      ))
    of sekActivationEnd:
      let br = S("branch")
      let att = int(I("attempt", -1))
      let vd = P("verdict", "status")
      let sv = P("status", d = vd)
      var m = -1
      for i in countdown(acts.len - 1, 0):
        let a = acts[i]
        if a.nodeId == nid and a.endSeq == 0 and (br.len == 0 or a.branch == br) and (att < 0 or a.attempt == att):
          m = i
          break
      if m < 0:
        acts.add(TimelineActivation(nodeId: nid, step: st, attempt: max(0, att), branch: br, startSeq: sq))
        m = acts.len - 1
      let a = addr acts[m]
      a[].endSeq = sq
      a[].verdict = vd
      a[].status = sv
      let ep = I("epoch")
      if ep > 0:
        a[].epoch = ep
    of sekLlmCall:
      let u = findF(p, "usage")
      tl.llmCalls.add(TimelineLlmCall(
        seq: sq,
        step: st,
        nodeId: nid,
        roleId: S("roleId"),
        model: S("model"),
        status: P("status"),
        attemptId: aidStr(p),
        usage: if u.isNil: newJNull() else: u
      ))
    of sekToolCall:
      tl.toolCalls.add(TimelineToolCall(
        seq: sq,
        durationMs: I("durationMs", I("duration")),
        step: st,
        nodeId: nid,
        toolName: S("toolName"),
        verdict: P("verdict", "status")
      ))
    of sekBarrierDecision:
      tl.barrierDecisions.add(TimelineBarrierDecision(
        seq: sq,
        step: st,
        nodeId: nid,
        channelId: S("channelId"),
        decision: P("decision", "action", ""),
        details: p
      ))
    of sekConflictResolved:
      var ovr: seq[NodeId] = @[]
      let oN = findF(p, "overridden")
      if not oN.isNil and oN.kind == JArray:
        for it in oN.items:
          if it.kind == JString:
            ovr.add(NodeId(it.getStr()))
      tl.resolvedConflicts.add(TimelineConflict(
        seq: sq,
        step: st,
        slotId: S("slotId"),
        winner: NodeId(S("winner")),
        overridden: ovr,
        details: p
      ))
    of sekAccountingReserve..sekAccountingReleaseBeforeSend:
      applyAcct(tl.accountingSummary, ev.kind, p)
    of sekError:
      tl.errors.add(TimelineError(
        seq: sq,
        step: st,
        nodeId: nid,
        kind: S("kind", P("kind", d = "error")),
        code: S("code"),
        message: S("message"),
        details: p
      ))
    else:
      discard
  if tl.status.len == 0:
    tl.status = if tl.errors.len > 0: "failed" else: "unknown"
  result = (true, tl, none(RuntimeError))

proc timelineToJson*(tl: RunTimeline): JsonNode =
  ## Sérialise une RunTimeline en JSON canonique trié (R12).
  result = canonicalJson(%tl)
