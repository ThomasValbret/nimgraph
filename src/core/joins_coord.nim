## Coordination d'exécution des jointures, annulation de branches et rejet tardif (C7.2-C7.4, AC7.1-AC7.4).
import std/[json, options, algorithm]
import ./[ids, types, graph, joins_policy]

proc branchChannel(g: GraphDef, mergeId, prodId: NodeId): ChannelId =
  for e in g.incomingEdges(mergeId):
    if e.fromNode == prodId:
      result = e.channelId
      return
  result = ChannelId("")

proc computeCancelledBranchNodes(g: GraphDef, mergeId: NodeId, prods: seq[NodeId]): seq[NodeId] =
  if prods.len == 0:
    result = @[]
    return
  var canEnd, q, canC, cq: seq[NodeId] = @[]
  for n in g.nodes:
    if n.category == ncEnd:
      canEnd.add(n.id)
      q.add(n.id)
  var h = 0
  while h < q.len:
    let cur = q[h]
    h += 1
    for e in g.incomingEdges(cur):
      if cur == mergeId and (e.fromNode in prods):
        continue
      if not (e.fromNode in canEnd):
        canEnd.add(e.fromNode)
        q.add(e.fromNode)
  for p in prods:
    if not (p in canC):
      canC.add(p)
      cq.add(p)
  h = 0
  while h < cq.len:
    let cur = cq[h]
    h += 1
    for e in g.incomingEdges(cur):
      if not (e.fromNode in canC):
        canC.add(e.fromNode)
        cq.add(e.fromNode)
  var res: seq[NodeId] = @[]
  for n in g.nodes:
    if not (n.category in {ncStart, ncEnd}) and n.id != mergeId and (n.id in canC) and not (n.id in canEnd):
      res.add(n.id)
  sort(res)
  result = res

proc initJoinCoordinator*(g: GraphDef): JoinCoordinator =
  ## Initialise le coordinateur de jointure pour les nœuds ncMerge du graphe (C7).
  var trackers: seq[JoinNodeTracker] = @[]
  var nodes = g.nodes
  sort(nodes, proc(a, b: NodeDef): int = cmp(a.id, b.id))
  for n in nodes:
    if n.category != ncMerge:
      continue
    let hasExp = not n.config.isNil and n.config.kind == JObject and n.config.hasKey("joinPolicy")
    var nonErr = 0
    for e in g.incomingEdges(n.id):
      if e.kind != mkError and not e.isErrorEdge:
        nonErr += 1
    if (not hasExp) and nonErr == 0:
      continue
    let p = parseNodeJoinConfig(n)
    let cfg = if p.err.isNone: p.cfg else: JoinConfig(policy: jpAllRequired, quorum: 0)
    var br: seq[JoinBranchState] = @[]
    for pr in incomingBranchProducers(g, n.id):
      br.add(JoinBranchState(producerNode: pr, outcome: jboPending))
    trackers.add(JoinNodeTracker(
      mergeNode: n.id,
      config: cfg,
      status: jnsPending,
      branches: br,
      cancelledNodes: @[],
      winnerBranches: @[],
      retainedEnvelopes: @[]
    ))
  result = JoinCoordinator(graph: g, trackers: trackers, cancelledNodes: @[])

proc findTrackerIdx*(coord: JoinCoordinator, mergeId: NodeId): int =
  ## Retourne l'indice du tracker ncMerge ou -1 s'il est absent.
  for i, tr in coord.trackers:
    if tr.mergeNode == mergeId:
      result = i
      return
  result = -1

proc isNodeCancelled*(coord: JoinCoordinator, nid: NodeId): bool =
  ## Indique si un nœud appartient à une branche annulée par une jointure résolue (C7.4).
  result = nid in coord.cancelledNodes

proc hasUnresolvedJoin*(coord: JoinCoordinator): bool =
  ## Indique si une jointure en cours retient des enveloppes partielles (C7).
  for tr in coord.trackers:
    if tr.status == jnsPending and tr.retainedEnvelopes.len > 0:
      result = true
      return
  result = false

proc countOutcomes(tr: JoinNodeTracker): tuple[s, f, p: int] =
  for b in tr.branches:
    case b.outcome
    of jboSucceeded: result.s += 1
    of jboFailed: result.f += 1
    of jboPending: result.p += 1
    of jboCancelled: discard

proc cancelPending(coord: var JoinCoordinator, tIdx, step: int, reason: string, res: var JoinResolutionResult) =
  var prods: seq[NodeId] = @[]
  template tr: untyped = coord.trackers[tIdx]
  for i in 0 ..< tr.branches.len:
    if tr.branches[i].outcome == jboPending:
      tr.branches[i].outcome = jboCancelled
      prods.add(tr.branches[i].producerNode)
  if prods.len == 0:
    return
  for p in prods:
    res.cancelReceipts.add(JoinCancelReceipt(
      mergeNode: tr.mergeNode,
      branchNode: p,
      channelId: branchChannel(coord.graph, tr.mergeNode, p),
      step: step,
      reason: reason
    ))
  for cn in computeCancelledBranchNodes(coord.graph, tr.mergeNode, prods):
    if not (cn in tr.cancelledNodes):
      tr.cancelledNodes.add(cn)
    if not (cn in coord.cancelledNodes):
      coord.cancelledNodes.add(cn)
  sort(tr.cancelledNodes)
  sort(coord.cancelledNodes)

proc makeLateErr(nid, fromNid: NodeId, env: Envelope, step: int, msg: string): RuntimeError =
  result = makeError(ekContract, "errJoinCancelledLateArrival", msg, fromNid, step,
    meta = %*{"envelope": envelopeToJson(env), "targetNode": $nid})

proc evalTracker(coord: var JoinCoordinator, tIdx, step: int, res: var JoinResolutionResult): Option[seq[Envelope]] =
  let c = countOutcomes(coord.trackers[tIdx])
  template tr: untyped = coord.trackers[tIdx]
  let mid = tr.mergeNode
  template failJoin(code, msg, reason: string) =
    tr.status = jnsFailed
    let fe = makeError(ekNode, code, msg, mid, step)
    tr.lastFailureError = some(fe)
    cancelPending(coord, tIdx, step, reason, res)
    res.failedMerges.add((nodeId: mid, error: fe))
    result = none(seq[Envelope])
    return
  case tr.config.policy
  of jpAllRequired:
    if c.f > 0:
      failJoin("errJoinAllRequiredFailed", "Required branch failed on '" & $mid & "'", "all_required_aborted")
    if c.p == 0 and tr.branches.len > 0:
      let outE = tr.retainedEnvelopes
      for i in 0 ..< tr.branches.len:
        tr.branches[i].outcome = jboPending
      tr.winnerBranches = @[]
      tr.retainedEnvelopes = @[]
      result = some(outE)
      return
  of jpFirstSuccess:
    if c.s >= 1:
      tr.status = jnsResolved
      cancelPending(coord, tIdx, step, "first_success_cancelled", res)
      res.readyMerges.add((nodeId: mid, envelopes: tr.retainedEnvelopes))
      result = some(tr.retainedEnvelopes)
      return
    if c.p == 0:
      failJoin("errJoinAllBranchesFailed", "All branches failed on '" & $mid & "'", "all_failed")
  of jpQuorum:
    let q = tr.config.quorum
    if c.s >= q:
      tr.status = jnsResolved
      cancelPending(coord, tIdx, step, "quorum_reached_cancelled", res)
      res.readyMerges.add((nodeId: mid, envelopes: tr.retainedEnvelopes))
      result = some(tr.retainedEnvelopes)
      return
    if c.s + c.p < q:
      failJoin("errJoinQuorumUnreachable", "quorum(" & $q & ") unreachable on '" & $mid & "'", "quorum_unreachable_cancelled")
  result = none(seq[Envelope])

proc onDeliveries*(coord: var JoinCoordinator,
                   deliveries: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]],
                   step: int): tuple[filteredDeliveries: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]], resolution: JoinResolutionResult] =
  ## Traite les livraisons d'étape selon les politiques de jointure et rejette les arrivées tardives (C7.2-C7.4).
  var filtered: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
  var res = JoinResolutionResult()
  template addLate(nid: NodeId, env: Envelope, msg: string) =
    res.lateRejections.add(JoinLateRejection(
      mergeNode: nid,
      fromNode: env.fromNode,
      envelope: env,
      step: step,
      error: makeLateErr(nid, env.fromNode, env, step, msg)
    ))
  var readyBatches = newSeq[Option[seq[Envelope]]](deliveries.len)
  var trackerIdx = newSeq[int](deliveries.len)
  for i, item in deliveries:
    let nid = item.nodeId
    let tIdx = findTrackerIdx(coord, nid)
    trackerIdx[i] = tIdx
    if tIdx < 0 or coord.isNodeCancelled(nid):
      continue
    var readyBatch: Option[seq[Envelope]] = none(seq[Envelope])
    for env in item.envelopes:
      template tr: untyped = coord.trackers[tIdx]
      if tr.status != jnsPending:
        addLate(nid, env, "Rejected late arrival after resolution on '" & $nid & "'")
        continue
      var bIdx = -1
      for idx, b in tr.branches:
        if b.producerNode == env.fromNode:
          bIdx = idx
          break
      if env.kind == mkError:
        if bIdx >= 0:
          tr.branches[bIdx].outcome = jboFailed
          tr.branches[bIdx].errorCode = joinStrField(env.payload, "code")
          tr.branches[bIdx].errorMessage = joinStrField(env.payload, "message")
      else:
        if bIdx >= 0 and tr.branches[bIdx].outcome != jboPending:
          addLate(nid, env, "Rejected duplicate/late arrival from '" & $env.fromNode & "'")
          continue
        if bIdx >= 0:
          tr.branches[bIdx].outcome = jboSucceeded
        tr.winnerBranches.add(env.fromNode)
        tr.retainedEnvelopes.add(env)
      let evOut = evalTracker(coord, tIdx, step, res)
      if evOut.isSome:
        readyBatch = evOut
    readyBatches[i] = readyBatch
  for i, item in deliveries:
    let nid = item.nodeId
    if coord.isNodeCancelled(nid):
      for env in item.envelopes:
        addLate(nid, env, "Rejected late delivery to cancelled node '" & $nid & "'")
      continue
    if trackerIdx[i] >= 0:
      if readyBatches[i].isSome:
        filtered.add((nodeId: nid, envelopes: readyBatches[i].get()))
    else:
      filtered.add(item)
  result = (filtered, res)

proc onBranchNodeFailure*(coord: var JoinCoordinator, failedNode: NodeId, step: int,
                          err: RuntimeError): tuple[handled: bool, resolution: JoinResolutionResult] =
  ## Enregistre l'échec d'une branche sans arête mkError vers ncMerge et réévalue la jointure (C7.2, T3-14).
  var handled = false
  var res = JoinResolutionResult()
  for tIdx in 0 ..< coord.trackers.len:
    var bIdx = -1
    for i, b in coord.trackers[tIdx].branches:
      if b.producerNode == failedNode:
        bIdx = i
        break
    if bIdx < 0:
      continue
    handled = true
    if coord.trackers[tIdx].status != jnsPending:
      continue
    if coord.trackers[tIdx].branches[bIdx].outcome == jboPending:
      coord.trackers[tIdx].branches[bIdx].outcome = jboFailed
      coord.trackers[tIdx].branches[bIdx].errorCode = err.code
      coord.trackers[tIdx].branches[bIdx].errorMessage = err.message
      discard evalTracker(coord, tIdx, step, res)
  result = (handled, res)

proc resolveAfterStep*(coord: var JoinCoordinator, step: int): JoinResolutionResult =
  ## Vérifie l'état des jointures après la barrière d'étape (C7.2).
  var res = JoinResolutionResult()
  for tIdx in 0 ..< coord.trackers.len:
    if coord.trackers[tIdx].status == jnsPending:
      discard evalTracker(coord, tIdx, step, res)
  result = res

proc checkLatePublication*(coord: JoinCoordinator, nid: NodeId, step: int): Option[RuntimeError] =
  ## Refuse la publication d'un nœud en vol appartenant à une branche déjà annulée (C2.4, C7.4).
  if coord.isNodeCancelled(nid):
    result = some(makeError(ekContract, "errJoinCancelledLateArrival",
      "Late publication rejected for cancelled node '" & $nid & "'", nid, step, meta = %*{"cancelledNode": $nid}))
  else:
    result = none(RuntimeError)
