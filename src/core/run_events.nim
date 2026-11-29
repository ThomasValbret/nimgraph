## Émission des événements de flux, des enregistrements de trace et des résolutions de jointure (C6, C7, R35).
import std/[json, options, locks]
import ./[ids, types, trace, events, joins]
import ./[runtime_types, runtime_support, run_state]

proc emitStreamKind*(rl: RunLoop, stepVal: int, kind: StreamEventKind, nid: NodeId,
                    status: string = "", payload: JsonNode = nil): bool =
  ## Émet un événement de flux typé et bascule en échec fermé si le puits refuse (C6).
  if guards.sink.emitStream.isNil:
    result = true
    return
  var sErr: Option[RuntimeError]
  acquire(guards.lock)
  try:
    let s = guards.nextStreamSeq
    guards.nextStreamSeq = guards.nextStreamSeq + 1
    let ts = guards.clock.nowMs()
    sErr = guards.sink.emitStream(makeStreamEvent(kind, runId, s, ts, stepVal, nid, status, payload))
  finally:
    release(guards.lock)
  if sErr.isSome:
    runErr = sErr
    finalStatus = rsFailed
    streamFailed = true
    result = false
  else:
    result = true

proc mapTraceToStreamKind*(rl: RunLoop, k: TraceEventKind): tuple[sk: StreamEventKind, status: string] =
  ## Associe un type de trace à son type d'événement de flux et son statut (C6).
  case k
  of teRunStart: result = (sekRunStart, "running")
  of teStepStart: result = (sekStepStart, "running")
  of teNodeStart: result = (sekActivationStart, "started")
  of teNodeFinish: result = (sekActivationEnd, "ok")
  of teDeltaApplied: result = (sekDeltaApplied, "applied")
  of teEnvelopeSent: result = (sekEnvelopeSent, "sent")
  of teEnvelopeDelivered: result = (sekEnvelopeDelivered, "delivered")
  of teInfo: result = (sekInfo, "info")
  of teError: result = (sekError, "error")
  of teCheckpoint: result = (sekCheckpoint, "saved")
  of teRunEnd: result = (sekRunEnd, $finalStatus)

proc addTrace*(rl: RunLoop, stepVal: int, kind: TraceEventKind, nid: NodeId,
              details: JsonNode = newJNull(),
              streamPayload: JsonNode = nil,
              streamStatus: string = ""): bool =
  ## Ajoute un enregistrement de trace et son événement de flux (R35, C6).
  let mapped = mapTraceToStreamKind(rl, kind)
  let stStr = if streamStatus.len > 0: streamStatus else: mapped.status
  let sPayload = if not streamPayload.isNil: streamPayload else: details
  if not emitStreamKind(rl, stepVal, mapped.sk, nid, stStr, sPayload):
    result = false
    return
  let s = lockedNextSeq(guards)
  let ts = lockedNowMs(guards)
  traceRecords.add(TraceRecord(
    seq: s,
    step: stepVal,
    timestampMs: ts,
    kind: kind,
    nodeId: nid,
    details: canonicalJson(details)
  ))
  result = true

proc emitAndRecordInfo*(rl: RunLoop, stepVal: int, ev: InfoEvent): bool =
  ## Enregistre un événement info dans la trace et le flux sans le consommer (SPEC 5.4, C6).
  var enriched = ev
  if enriched.seq <= 0:
    enriched.seq = lockedNextSeq(guards)
  if enriched.timestampMs <= 0:
    enriched.timestampMs = lockedNowMs(guards)
  enriched.meta = cloneJson(enriched.meta)
  if enriched.kind == "usage":
    if not emitStreamKind(rl, stepVal, sekLlmCall, enriched.nodeId, "ok", enriched.meta):
      result = false
      return
  elif enriched.kind == "tool":
    let verdict = if not enriched.meta.isNil and enriched.meta.kind == JObject and
                     enriched.meta.hasKey("verdict") and enriched.meta["verdict"].kind == JString:
                    enriched.meta["verdict"].getStr()
                  else: "ok"
    if not emitStreamKind(rl, stepVal, sekToolCall, enriched.nodeId, verdict, enriched.meta):
      result = false
      return
  if not emitStreamKind(rl, stepVal, sekInfo, enriched.nodeId, enriched.kind, infoEventToJson(enriched)):
    result = false
    return
  if guards.sink.emitStream.isNil and not guards.sink.emit.isNil:
    acquire(guards.lock)
    try:
      guards.sink.emit(enriched)
    finally:
      release(guards.lock)
  allInfo.add(enriched)
  let s = enriched.seq
  let ts = enriched.timestampMs
  traceRecords.add(TraceRecord(
    seq: s,
    step: stepVal,
    timestampMs: ts,
    kind: teInfo,
    nodeId: enriched.nodeId,
    details: infoEventToJson(enriched)
  ))
  result = true

proc emitBarrierUpdates*(rl: RunLoop, stepVal: int, beforeSnap, afterSnap: JsonNode): bool =
  ## Émet les décisions de barrière déduites des instantanés avant/après livraison (C6).
  if guards.sink.emitStream.isNil:
    result = true
    return
  let bCounts = barrierCountsFromSnapshot(g, beforeSnap)
  let aCounts = barrierCountsFromSnapshot(g, afterSnap)
  for idx in 0 ..< bCounts.len:
    let bc = bCounts[idx]
    let ac = if idx < aCounts.len: aCounts[idx] else: bc
    var decision = ""
    if bc.received > 0 and ac.received == 0:
      decision = "released"
    elif ac.received > 0:
      decision = "waiting"
    if decision.len > 0:
      let bPayload = canonicalJson(%*{
        "channelId": $bc.channelId,
        "decision": decision,
        "expectedCount": bc.expected,
        "receivedCount": (if decision == "released": bc.received else: ac.received)
      })
      if not emitStreamKind(rl, stepVal, sekBarrierDecision, bc.targetNode, decision, bPayload):
        result = false
        return
  result = true

proc emitJoinResolution*(rl: RunLoop, stepVal: int, res: JoinResolutionResult,
                        failOnFailedMerge: bool = true): bool =
  ## Émet reçus d'annulation et rejets tardifs d'une résolution de jointure (C7.3, C7.4).
  for cr in res.cancelReceipts:
    let cPayload = canonicalJson(%*{
      "branchNode": $cr.branchNode,
      "channelId": $cr.channelId,
      "decision": "cancelled",
      "reason": cr.reason
    })
    if not emitStreamKind(rl, stepVal, sekBarrierDecision, cr.mergeNode, "cancelled", cPayload):
      result = false
      return
  for lr in res.lateRejections:
    let lrErr = lr.error
    if not addTrace(rl, stepVal, teError, lr.fromNode, runtimeErrorToJson(lrErr),
                    runtimeErrorToJson(lrErr), "rejected"):
      result = false
      return
    if not emitAndRecordInfo(rl, stepVal, InfoEvent(
      nodeId: lr.fromNode,
      kind: "error",
      text: lrErr.message,
      meta: runtimeErrorToJson(lrErr)
    )):
      result = false
      return
  if failOnFailedMerge and res.failedMerges.len > 0:
    for fm in res.failedMerges:
      discard addTrace(rl, stepVal, teError, fm.nodeId, runtimeErrorToJson(fm.error))
      discard emitAndRecordInfo(rl, stepVal, InfoEvent(
        nodeId: fm.nodeId,
        kind: "error",
        text: fm.error.message,
        meta: runtimeErrorToJson(fm.error)
      ))
    result = false
    return
  result = true
