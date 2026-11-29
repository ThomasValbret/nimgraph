## Routeur complet des cinq sémantiques de canal et admission R7-R10 (SPEC 5.6, T7).
import std/[json, options, algorithm]
import ../core/[ids, types, graph, payload]
import ./queue_wait

type
  ChannelBucket = object
    channelDef: ChannelDef
    queue: seq[QueuedItem]
    waitQueue: WaitQueueState
    latestItems: seq[QueuedItem]
    barrierExpected: seq[tuple[fromNode: NodeId, toNode: NodeId, edgeId: EdgeId]]
    barrierReceived: seq[QueuedItem]

  RouterState = ref object
    graph: GraphDef
    buckets: seq[ChannelBucket]
    clock: Clock

proc cloneEnv(e: Envelope): Envelope =
  result = Envelope(
    schemaVersion: e.schemaVersion,
    id: e.id,
    kind: e.kind,
    channelId: e.channelId,
    fromNode: e.fromNode,
    toNode: e.toNode,
    step: e.step,
    payload: cloneJson(e.payload),
    interlocutorId: e.interlocutorId,
    meta: cloneJson(e.meta)
  )

proc buildBuckets(g: GraphDef): seq[ChannelBucket] =
  var sortedChannels = g.channels
  sort(sortedChannels, proc(a, b: ChannelDef): int = cmp(a.id, b.id))
  var res: seq[ChannelBucket] = @[]
  for ch in sortedChannels:
    var expected: seq[tuple[fromNode: NodeId, toNode: NodeId, edgeId: EdgeId]] = @[]
    if ch.semantics == csBarrier:
      var chEdges: seq[EdgeDef] = @[]
      for e in g.edges:
        if e.channelId == ch.id and e.kind != mkError and not e.isErrorEdge:
          chEdges.add(e)
      sort(chEdges, proc(a, b: EdgeDef): int =
        result = cmp(a.fromNode, b.fromNode)
        if result == 0:
          result = cmp(a.id, b.id)
      )
      for e in chEdges:
        expected.add((fromNode: e.fromNode, toNode: e.toNode, edgeId: e.id))
    res.add(ChannelBucket(
      channelDef: ch,
      queue: @[],
      latestItems: @[],
      barrierExpected: expected,
      barrierReceived: @[]
    ))
  result = res

proc findBucketIdx(buckets: seq[ChannelBucket], chId: ChannelId): int =
  for i, b in buckets:
    if b.channelDef.id == chId:
      result = i
      return
  result = -1

proc validateAdmissionCommon(g: GraphDef, env: Envelope): tuple[edges: seq[EdgeDef], err: Option[RuntimeError]] =
  # R7 : identité, origine et canal connu
  if env.id.len == 0 or env.fromNode.isEmpty() or env.channelId.isEmpty():
    result = (@[], some(makeError(ekChannel, "errInvalidEnvelopeIdentity",
      "Envelope requires non-empty id, fromNode, and channelId", env.fromNode, env.step)))
    return
  let chOpt = g.findChannel(env.channelId)
  if chOpt.isNone:
    result = (@[], some(makeError(ekChannel, "errUnknownChannel",
      "Channel '" & $env.channelId & "' is not declared", env.fromNode, env.step)))
    return
  let ch = chOpt.get()

  # R8 : SPEC 5.4 interdit mkInfo ; kind autorisé et arête déclarée
  if env.kind == mkInfo:
    result = (@[], some(makeError(ekContract, "errInfoEnvelopeForbidden",
      "mkInfo cannot be admitted on a channel (SPEC 5.4)", env.fromNode, env.step)))
    return
  if not (env.kind in effectiveAllowedKinds(ch)):
    result = (@[], some(makeError(ekChannel, "errDisallowedMessageKind",
      "MessageKind '" & $env.kind & "' not allowed on channel '" & $env.channelId & "'",
      env.fromNode, env.step)))
    return

  # R9 : charge non nulle et version supportée ("1.0" ou "1.1")
  if env.schemaVersion.len > 0 and not isSupportedSchemaVersion(env.schemaVersion):
    result = (@[], some(makeError(ekVersion, "errUnsupportedSchemaVersion",
      "Envelope schemaVersion must be '1.0' or '1.1'", env.fromNode, env.step)))
    return
  if env.payload.isNil:
    result = (@[], some(makeError(ekContract, "errNilEnvelopePayload",
      "Envelope payload cannot be nil", env.fromNode, env.step)))
    return
  if env.payload.kind == JObject and env.payload.hasKey("schemaVersion"):
    if env.payload["schemaVersion"].kind != JString or
       not isSupportedSchemaVersion(env.payload["schemaVersion"].getStr()):
      result = (@[], some(makeError(ekVersion, "errInvalidPayloadSchemaVersion",
        "Envelope payload schemaVersion must be '1.0' or '1.1'",
        env.fromNode, env.step)))
      return

  var matching: seq[EdgeDef] = @[]
  for e in g.outgoingEdges(env.fromNode):
    if e.channelId == env.channelId and e.kind == env.kind:
      if env.toNode.isNone or e.toNode == env.toNode.get():
        matching.add(e)
  if matching.len == 0:
    result = (@[], some(makeError(ekChannel, "errUndeclaredEdge",
      "No matching edge from '" & $env.fromNode & "' on channel '" & $env.channelId & "'",
      env.fromNode, env.step)))
    return
  sort(matching, proc(a, b: EdgeDef): int =
    result = cmp(a.toNode, b.toNode)
    if result == 0:
      result = cmp(a.id, b.id)
  )
  let contractErr = validateEdgesPayload(matching, env)
  if contractErr.isSome:
    result = (@[], contractErr)
    return
  result = (matching, none(RuntimeError))

proc newChannelRouter*(clock: Clock = Clock()): ChannelRouter =
  ## Construit un ChannelRouter complet supportant csDirect, csBroadcast, csQueue, csLatest et csBarrier (SPEC 5.6, R7-R10).
  var st = RouterState(buckets: @[], clock: if clock.nowMs.isNil: makeFallbackClock() else: clock)
  result = ChannelRouter(
    init: proc(g: GraphDef): Option[RuntimeError] {.gcsafe.} =
      for c in g.channels:
        if c.semantics == csQueue and c.capacity <= 0:
          result = some(makeError(ekValidation, "errInvalidQueueCapacity",
            "csQueue channel '" & $c.id & "' requires capacity > 0"))
          return
      st.graph = g
      st.buckets = buildBuckets(g)
      result = none(RuntimeError),
    setClock: proc(c: Clock) {.gcsafe.} =
      if not c.nowMs.isNil: st.clock = c,
    admit: proc(env: Envelope): ChannelAdmitResult {.gcsafe.} =
      let common = validateAdmissionCommon(st.graph, env)
      if common.err.isSome:
        result = ChannelAdmitResult(ok: false, error: common.err)
        return
      let edges = common.edges
      let bIdx = findBucketIdx(st.buckets, env.channelId)
      if bIdx < 0:
        result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
          "errUnknownChannel", "Bucket missing for channel '" & $env.channelId & "'", env.fromNode, env.step)))
        return
      let ch = st.buckets[bIdx].channelDef

      case ch.semantics
      of csDirect:
        # R10 : cible unique non ambiguë
        if edges.len > 1:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
            "errAmbiguousDirectTarget", "csDirect envelope matches multiple target edges", env.fromNode, env.step)))
          return
        if ch.capacity > 0 and st.buckets[bIdx].queue.len >= ch.capacity:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
            "errChannelFull", "csDirect channel '" & $ch.id & "' capacity exceeded", env.fromNode, env.step)))
          return
        var cloned = cloneEnv(env)
        cloned.toNode = some(edges[0].toNode)
        st.buckets[bIdx].queue.add(QueuedItem(targetNode: edges[0].toNode, edgeId: edges[0].id, env: cloned))
      of csBroadcast:
        if ch.capacity > 0:
          for edge in edges:
            var countForSub = 0
            for item in st.buckets[bIdx].queue:
              if item.targetNode == edge.toNode:
                countForSub = countForSub + 1
            var addForSub = 0
            for e2 in edges:
              if e2.toNode == edge.toNode:
                addForSub = addForSub + 1
            if countForSub + addForSub > ch.capacity:
              result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
                "errChannelFull", "csBroadcast subscriber '" & $edge.toNode &
                "' capacity (" & $ch.capacity & ") exceeded on channel '" & $ch.id & "'",
                env.fromNode, env.step)))
              return
        for edge in edges:
          var cloned = cloneEnv(env)
          cloned.toNode = some(edge.toNode)
          st.buckets[bIdx].queue.add(QueuedItem(targetNode: edge.toNode, edgeId: edge.id, env: cloned))
      of csQueue:
        if ch.capacity <= 0:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekValidation,
            "errInvalidQueueCapacity", "csQueue requires capacity > 0", env.fromNode, env.step)))
          return
        if edges.len > 1:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
            "errAmbiguousQueueTarget", "csQueue envelope requires unambiguous target edge", env.fromNode, env.step)))
          return
        var cloned = cloneEnv(env)
        cloned.toNode = some(edges[0].toNode)
        if st.buckets[bIdx].queue.len >= ch.capacity:
          if ch.queueWaitMs > 0:
            let wErr = enqueueOrWait(st.buckets[bIdx].waitQueue, edges[0].toNode, edges[0].id, cloned, st.clock, ch.queueWaitMs, env.step)
            if wErr.isSome:
              result = ChannelAdmitResult(ok: false, error: wErr); return
          else:
            result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
              "errChannelFull", "csQueue channel '" & $ch.id & "' capacity (" & $ch.capacity & ") exceeded",
              env.fromNode, env.step)))
            return
        else:
          st.buckets[bIdx].queue.add(QueuedItem(targetNode: edges[0].toNode, edgeId: edges[0].id, env: cloned))
      of csLatest:
        if edges.len > 1:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
            "errAmbiguousLatestTarget", "csLatest envelope requires unambiguous target edge", env.fromNode, env.step)))
          return
        var cloned = cloneEnv(env)
        cloned.toNode = some(edges[0].toNode)
        let newItem = QueuedItem(targetNode: edges[0].toNode, edgeId: edges[0].id, env: cloned)
        var replaced = false
        for i in 0 ..< st.buckets[bIdx].latestItems.len:
          if st.buckets[bIdx].latestItems[i].targetNode == edges[0].toNode:
            st.buckets[bIdx].latestItems[i] = newItem
            replaced = true
            break
        if not replaced:
          st.buckets[bIdx].latestItems.add(newItem)
      of csBarrier:
        if edges.len > 1:
          result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
            "errAmbiguousBarrierTarget", "csBarrier envelope requires unambiguous producer edge", env.fromNode, env.step)))
          return
        let edge = edges[0]
        for prev in st.buckets[bIdx].barrierReceived:
          if prev.env.fromNode == env.fromNode and prev.edgeId == edge.id:
            result = ChannelAdmitResult(ok: false, error: some(makeError(ekChannel,
              "errBarrierDuplicateProducer",
              "Duplicate arrival from producer '" & $env.fromNode & "' before barrier release on '" & $ch.id & "'",
              env.fromNode, env.step)))
            return
        var cloned = cloneEnv(env)
        cloned.toNode = some(edge.toNode)
        st.buckets[bIdx].barrierReceived.add(QueuedItem(
          targetNode: edge.toNode,
          edgeId: edge.id,
          env: cloned
        ))

      result = ChannelAdmitResult(ok: true, error: none(RuntimeError)),
    deliver: proc(step: int): ChannelDeliverResult {.gcsafe.} =
      var deliveredItems: seq[QueuedItem] = @[]
      for i in 0 ..< st.buckets.len:
        case st.buckets[i].channelDef.semantics
        of csDirect, csBroadcast:
          for item in st.buckets[i].queue:
            deliveredItems.add(item)
          st.buckets[i].queue = @[]
        of csQueue:
          let wErr = checkWaitTimeouts(st.buckets[i].waitQueue, st.buckets[i].channelDef.id, st.clock, step)
          if wErr.isSome:
            result = ChannelDeliverResult(deliveries: @[], error: wErr); return
          for item in st.buckets[i].queue:
            deliveredItems.add(item)
          st.buckets[i].queue = @[]
          for p in drainWaitQueue(st.buckets[i].waitQueue, st.buckets[i].channelDef.capacity):
            st.buckets[i].queue.add(QueuedItem(targetNode: p.targetNode, edgeId: p.edgeId, env: p.env))
        of csLatest:
          for item in st.buckets[i].latestItems:
            deliveredItems.add(item)
          st.buckets[i].latestItems = @[]
        of csBarrier:
          if shouldReleaseBarrier(st.graph, st.buckets[i].channelDef,
                                  st.buckets[i].barrierExpected,
                                  st.buckets[i].barrierReceived):
            var batch = st.buckets[i].barrierReceived
            sort(batch, proc(a, b: QueuedItem): int =
              result = cmp(a.env.fromNode, b.env.fromNode)
              if result == 0:
                result = cmp(a.edgeId, b.edgeId)
            )
            for item in batch:
              deliveredItems.add(item)
            st.buckets[i].barrierReceived = @[]

      var nodeOrder: seq[NodeId] = @[]
      for item in deliveredItems:
        if not (item.targetNode in nodeOrder):
          nodeOrder.add(item.targetNode)
      sort(nodeOrder)

      var byNode: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
      for nid in nodeOrder:
        var envs: seq[Envelope] = @[]
        for item in deliveredItems:
          if item.targetNode == nid:
            envs.add(item.env)
        byNode.add((nodeId: nid, envelopes: envs))
      result = ChannelDeliverResult(deliveries: byNode, error: none(RuntimeError)),
    hasPending: proc(): bool {.gcsafe.} =
      for b in st.buckets:
        if b.queue.len > 0 or b.latestItems.len > 0 or b.barrierReceived.len > 0 or hasWaitPending(b.waitQueue):
          result = true
          return
      result = false,
    snapshot: proc(): JsonNode {.gcsafe.} =
      var bArr = newJArray()
      for b in st.buckets:
        var bo = newJObject()
        bo["barrierReceived"] = encodeQueuedItems(b.barrierReceived)
        bo["channelId"] = b.channelDef.id.toJson()
        bo["latestItems"] = encodeQueuedItems(b.latestItems)
        bo["queue"] = encodeQueuedItems(b.queue)
        if hasWaitPending(b.waitQueue):
          bo["waitQueue"] = waitQueueToJson(b.waitQueue)
        bArr.add(canonicalJson(bo))
      var obj = newJObject()
      obj["buckets"] = bArr
      obj["schemaVersion"] = %CurrentSchemaVersion
      result = canonicalJson(obj),
    restore: proc(snap: JsonNode): Option[RuntimeError] {.gcsafe.} =
      let verIssue = checkSchemaVersion(snap)
      if verIssue.isSome:
        let iss = verIssue.get()
        result = some(makeError(ekVersion, iss.code, iss.message))
        return
      if not snap.hasKey("buckets") or snap["buckets"].kind != JArray:
        result = some(makeError(ekValidation, "errMalformedChannelSnapshot", "Snapshot missing buckets array"))
        return

      var restoredBuckets = st.buckets
      for i in 0 ..< restoredBuckets.len:
        restoredBuckets[i].queue = @[]
        restoredBuckets[i].waitQueue = WaitQueueState(items: @[])
        restoredBuckets[i].latestItems = @[]
        restoredBuckets[i].barrierReceived = @[]

      for bNode in snap["buckets"].items:
        if bNode.isNil or bNode.kind != JObject or not bNode.hasKey("channelId") or bNode["channelId"].kind != JString:
          result = some(makeError(ekValidation, "errMalformedChannelSnapshot", "Invalid bucket entry"))
          return
        let idx = findBucketIdx(restoredBuckets, ChannelId(bNode["channelId"].getStr()))
        if idx < 0:
          result = some(makeError(ekChannel, "errUnknownChannelInSnapshot",
            "Unknown channel '" & bNode["channelId"].getStr() & "' in snapshot"))
          return
        if not bNode.hasKey("queue") or bNode["queue"].kind != JArray or
           not bNode.hasKey("latestItems") or bNode["latestItems"].kind != JArray or
           not bNode.hasKey("barrierReceived") or bNode["barrierReceived"].kind != JArray:
          result = some(makeError(ekValidation, "errMalformedChannelSnapshot",
            "Bucket missing required array field 'queue', 'latestItems', or 'barrierReceived'"))
          return
        let qRes = decodeQueuedItems(bNode["queue"])
        if qRes.err.isSome:
          result = qRes.err
          return
        let lRes = decodeQueuedItems(bNode["latestItems"])
        if lRes.err.isSome:
          result = lRes.err
          return
        let bRes = decodeQueuedItems(bNode["barrierReceived"])
        if bRes.err.isSome:
          result = bRes.err
          return
        restoredBuckets[idx].queue = qRes.items
        restoredBuckets[idx].latestItems = lRes.items
        restoredBuckets[idx].barrierReceived = bRes.items
        if bNode.hasKey("waitQueue"):
          let wRes = waitQueueFromJson(bNode["waitQueue"])
          if wRes.err.isSome:
            result = wRes.err; return
          restoredBuckets[idx].waitQueue = wRes.wq

      st.buckets = restoredBuckets
      result = none(RuntimeError)
  )

proc hasPending*(router: ChannelRouter): bool {.gcsafe.} =
  ## Indique si le routeur contient au moins une enveloppe en attente (C4, C6).
  result = not router.hasPending.isNil and router.hasPending()

proc allPendingEnvelopes*(router: ChannelRouter): seq[Envelope] {.gcsafe.} =
  ## Extrait toutes les enveloppes en attente dans le snapshot du routeur (C4.1, R12).
  var outEnvs: seq[Envelope] = @[]
  if router.snapshot.isNil:
    result = outEnvs
    return
  let snap = router.snapshot()
  if snap.isNil or snap.kind != JObject:
    result = outEnvs
    return
  if snap.hasKey("pending") and snap["pending"].kind == JArray:
    for item in snap["pending"].items:
      if item.kind == JObject and item.hasKey("envelope"):
        let eRes = envelopeFromJson(item["envelope"])
        if eRes.issue.isNone: outEnvs.add(eRes.env)
  if snap.hasKey("buckets") and snap["buckets"].kind == JArray:
    for b in snap["buckets"].items:
      if b.kind == JObject:
        for field in ["queue", "latestItems", "barrierReceived", "waitQueue"]:
          if b.hasKey(field) and b[field].kind == JArray:
            for item in b[field].items:
              if item.kind == JObject and item.hasKey("envelope"):
                let eRes = envelopeFromJson(item["envelope"])
                if eRes.issue.isNone: outEnvs.add(eRes.env)
  result = outEnvs

proc barrierStatuses*(g: GraphDef, router: ChannelRouter): seq[tuple[channelId: ChannelId, targetNode: NodeId, received: int, expected: int]] {.gcsafe.} =
  ## Résume l'état courant des canaux csBarrier (reçus vs attendus) pour l'observation C6.
  var res: seq[tuple[channelId: ChannelId, targetNode: NodeId, received: int, expected: int]] = @[]
  if router.snapshot.isNil:
    result = res
    return
  let snap = router.snapshot()
  if snap.isNil or snap.kind != JObject or not snap.hasKey("buckets") or snap["buckets"].kind != JArray:
    result = res
    return
  for ch in g.channels:
    if ch.semantics != csBarrier: continue
    var expCount = 0
    var tgt = NodeId("")
    for e in g.edges:
      if e.channelId == ch.id and e.kind != mkError and not e.isErrorEdge:
        expCount = expCount + 1
        if tgt.isEmpty(): tgt = e.toNode
    var recCount = 0
    for b in snap["buckets"].items:
      if b.kind == JObject and b.hasKey("channelId") and b["channelId"].getStr() == $ch.id and
         b.hasKey("barrierReceived") and b["barrierReceived"].kind == JArray:
        recCount = b["barrierReceived"].len
        break
    res.add((channelId: ch.id, targetNode: tgt, received: recCount, expected: expCount))
  result = res
