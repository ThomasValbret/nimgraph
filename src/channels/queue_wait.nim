## File d'attente bornée par horloge injectée pour csQueue, seuil csBarrier et encodage file (C7.5, AC7.3, R12).
import std/[json, options]
import ../core/[ids, types, joins]

type
  QueuedItem* = object
    targetNode*: NodeId
    edgeId*: EdgeId
    env*: Envelope

  WaitQueueItem* = object
    targetNode*: NodeId
    edgeId*: EdgeId
    env*: Envelope
    enqueuedAtMs*: int64
    deadlineMs*: int64
    enqueuedStep*: int

  WaitQueueState* = object
    items*: seq[WaitQueueItem]

proc makeFallbackClock*(): Clock =
  ## Construit une horloge monotone déterministe par défaut si aucune n'est injectée (I7).
  var tick = 0'i64
  result = Clock(
    nowMs: proc(): int64 {.gcsafe.} =
      tick = tick + 1
      result = tick
  )

proc nowMs*(clock: Clock): int64 =
  ## Lit l'horloge injectée en millisecondes de manière sûre.
  result = if clock.nowMs.isNil: 0'i64 else: clock.nowMs()

proc hasWaitPending*(wq: WaitQueueState): bool =
  ## Indique si des enveloppes attendent dans la file bornée csQueue (C7.5).
  result = wq.items.len > 0

proc enqueueOrWait*(wq: var WaitQueueState, targetNode: NodeId, edgeId: EdgeId,
                    env: Envelope, clock: Clock, queueWaitMs, step: int): Option[RuntimeError] =
  ## Place une enveloppe en attente bornée avec échéance sur l'horloge injectée (C7.5, AC7.3).
  let nowVal = nowMs(clock)
  let deadline = nowVal + int64(queueWaitMs)
  wq.items.add(WaitQueueItem(
    targetNode: targetNode,
    edgeId: edgeId,
    env: env,
    enqueuedAtMs: nowVal,
    deadlineMs: deadline,
    enqueuedStep: step
  ))
  result = none(RuntimeError)

proc checkWaitTimeouts*(wq: WaitQueueState, chId: ChannelId, clock: Clock, step: int): Option[RuntimeError] =
  ## Vérifie les échéances d'attente bornée csQueue et échoue fermement au dépassement (C7.5, AC7.3).
  if wq.items.len == 0:
    result = none(RuntimeError)
    return
  let nowVal = nowMs(clock)
  for item in wq.items:
    if nowVal >= item.deadlineMs or (step - item.enqueuedStep >= 1024):
      result = some(makeError(ekChannel, "errChannelQueueWaitTimeout",
        "csQueue bounded wait timeout deadline exceeded on channel '" & $chId &
        "' (deadlineMs=" & $item.deadlineMs & ", nowMs=" & $nowVal & ")",
        item.env.fromNode, step))
      return
  result = none(RuntimeError)

proc drainWaitQueue*(wq: var WaitQueueState, availableSlots: int): seq[WaitQueueItem] =
  ## Promeut en FIFO jusqu'à availableSlots enveloppes depuis la file d'attente bornée (C7.5).
  if availableSlots <= 0 or wq.items.len == 0:
    result = @[]
    return
  let takeCount = min(availableSlots, wq.items.len)
  var promoted: seq[WaitQueueItem] = @[]
  for i in 0 ..< takeCount:
    promoted.add(wq.items[i])
  if takeCount >= wq.items.len:
    wq.items = @[]
  else:
    var rest: seq[WaitQueueItem] = @[]
    for i in takeCount ..< wq.items.len:
      rest.add(wq.items[i])
    wq.items = rest
  result = promoted

proc encodeQueuedItems*(items: seq[QueuedItem]): JsonNode =
  ## Sérialise une liste de QueuedItem en JSON canonique trié (R12).
  var arr = newJArray()
  for it in items:
    var o = newJObject()
    o["edgeId"] = it.edgeId.toJson()
    o["envelope"] = envelopeToJson(it.env)
    o["targetNode"] = it.targetNode.toJson()
    arr.add(canonicalJson(o))
  result = arr

proc decodeQueuedItems*(arr: JsonNode): tuple[items: seq[QueuedItem], err: Option[RuntimeError]] =
  ## Décode une liste de QueuedItem depuis JSON en mode fermé (R12).
  var outItems: seq[QueuedItem] = @[]
  if arr.isNil or arr.kind != JArray:
    result = (outItems, some(makeError(ekValidation, "errMalformedChannelSnapshot", "Expected items array")))
    return
  for el in arr.items:
    if el.isNil or el.kind != JObject or not el.hasKey("targetNode") or el["targetNode"].kind != JString or
       not el.hasKey("edgeId") or el["edgeId"].kind != JString or not el.hasKey("envelope"):
      result = (outItems, some(makeError(ekValidation, "errMalformedChannelSnapshot", "Invalid queued item")))
      return
    let envRes = envelopeFromJson(el["envelope"])
    if envRes.issue.isSome:
      let iss = envRes.issue.get()
      let errKind = if iss.clause == "I2/R9": ekVersion else: ekValidation
      result = (outItems, some(makeError(errKind, iss.code, iss.message)))
      return
    outItems.add(QueuedItem(targetNode: NodeId(el["targetNode"].getStr()), edgeId: EdgeId(el["edgeId"].getStr()), env: envRes.env))
  result = (outItems, none(RuntimeError))

proc waitQueueToJson*(wq: WaitQueueState): JsonNode =
  ## Sérialise la file d'attente bornée en JSON canonique (R12).
  var arr = newJArray()
  for it in wq.items:
    arr.add(canonicalJson(%*{
      "deadlineMs": it.deadlineMs,
      "edgeId": $it.edgeId,
      "enqueuedAtMs": it.enqueuedAtMs,
      "enqueuedStep": it.enqueuedStep,
      "envelope": envelopeToJson(it.env),
      "targetNode": $it.targetNode
    }))
  result = arr

proc waitQueueFromJson*(arr: JsonNode): tuple[wq: WaitQueueState, err: Option[RuntimeError]] =
  ## Décode la file d'attente bornée depuis un JSON canonique (R12).
  var wq = WaitQueueState(items: @[])
  if arr.isNil or arr.kind == JNull:
    result = (wq, none(RuntimeError))
    return
  if arr.kind != JArray:
    result = (wq, some(makeError(ekValidation, "errMalformedChannelSnapshot", "Expected waitQueue array")))
    return
  for el in arr.items:
    if el.isNil or el.kind != JObject or not el.hasKey("targetNode") or el["targetNode"].kind != JString or
       not el.hasKey("edgeId") or el["edgeId"].kind != JString or not el.hasKey("envelope") or
       not el.hasKey("deadlineMs") or el["deadlineMs"].kind != JInt:
      result = (wq, some(makeError(ekValidation, "errMalformedChannelSnapshot", "Invalid waitQueue item")))
      return
    let envRes = envelopeFromJson(el["envelope"])
    if envRes.issue.isSome:
      let iss = envRes.issue.get()
      let eKind = if iss.clause == "I2/R9": ekVersion else: ekValidation
      result = (wq, some(makeError(eKind, iss.code, iss.message)))
      return
    let enqAt = if el.hasKey("enqueuedAtMs") and el["enqueuedAtMs"].kind == JInt: el["enqueuedAtMs"].getBiggestInt() else: 0'i64
    let enqStep = if el.hasKey("enqueuedStep") and el["enqueuedStep"].kind == JInt: el["enqueuedStep"].getInt() else: 0
    wq.items.add(WaitQueueItem(
      targetNode: NodeId(el["targetNode"].getStr()),
      edgeId: EdgeId(el["edgeId"].getStr()),
      env: envRes.env,
      enqueuedAtMs: enqAt,
      deadlineMs: el["deadlineMs"].getBiggestInt(),
      enqueuedStep: enqStep
    ))
  result = (wq, none(RuntimeError))

proc barrierThreshold*(g: GraphDef, ch: ChannelDef, expectedCount: int): int =
  ## Retourne le seuil de libération effectif d'un canal csBarrier selon la politique de jointure (C7.2).
  result = barrierReleaseThreshold(g, ch, expectedCount)

proc shouldReleaseBarrier*(g: GraphDef, ch: ChannelDef,
                           expected: seq[tuple[fromNode: NodeId, toNode: NodeId, edgeId: EdgeId]],
                           received: seq[QueuedItem]): bool =
  ## Détermine si un canal csBarrier doit libérer ses enveloppes, incluant les erreurs mkError (C7.2, AC7.4).
  if received.len == 0:
    result = false
    return
  for rec in received:
    if rec.env.kind == mkError:
      result = true
      return
  let expFull = expected.len
  let expLen = barrierThreshold(g, ch, expFull)
  if expLen <= 0 or received.len < expLen:
    result = false
    return
  if expLen < expFull:
    result = true
    return
  for exp in expected:
    var found = false
    for rec in received:
      if rec.env.fromNode == exp.fromNode and rec.edgeId == exp.edgeId:
        found = true
        break
    if not found:
      result = false
      return
  result = true
