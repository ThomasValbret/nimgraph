## Aides internes du moteur : clonage, runners par défaut, graines déterministes, tâches de nœud (D1, R35).
import std/[json, options, strutils]
import ./[ids, types, state, graph, checkpoint, resume, joins]

import ./runtime_types

proc cloneNodeDef*(n: NodeDef): NodeDef =
  ## Clone profondément un NodeDef pour isoler le nœud exécuté (D1).
  result = NodeDef(
    id: n.id,
    category: n.category,
    factoryId: n.factoryId,
    roleId: n.roleId,
    toolName: n.toolName,
    interlocutorId: n.interlocutorId,
    reads: n.reads,
    writes: n.writes,
    config: cloneJson(n.config),
    payloadContract: n.payloadContract,
    meta: cloneJson(n.meta)
  )

proc cloneEnvelope*(e: Envelope): Envelope =
  ## Clone profondément une enveloppe pour l'isoler du routeur (D1).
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

proc lookupRunner*(registry: NodeRegistry, factoryId: string): Option[NodeRunner] =
  ## Résout le NodeRunner d'une fabrique dans le registre (I4).
  for entry in registry:
    if entry.factoryId == factoryId:
      result = some(entry.runner)
      return
  result = none(NodeRunner)

proc makeDefaultStartRunner*(g: GraphDef): NodeRunner =
  ## Construit le runner par défaut d'un nœud de départ (SPEC 5.4).
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      var outEnvs: seq[Envelope] = @[]
      var idx = 0
      for edge in g.outgoingEdges(ctx.node.id):
        if edge.kind != mkError and not edge.isErrorEdge:
          outEnvs.add(Envelope(
            schemaVersion: CurrentSchemaVersion,
            id: "start-" & $ctx.step & "-" & $edge.id & "-" & $idx,
            kind: edge.kind,
            channelId: edge.channelId,
            fromNode: ctx.node.id,
            toNode: some(edge.toNode),
            step: ctx.step,
            payload: newJObject(),
            interlocutorId: ctx.node.interlocutorId,
            meta: newJNull()
          ))
          idx = idx + 1
      result = NodeOutcome(outbound: outEnvs)
  )

proc makeDefaultEndRunner*(): NodeRunner =
  ## Construit le runner par défaut d'un nœud de fin ou humain (SPEC 5.4, C9).
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      discard ctx
      result = NodeOutcome()
  )

proc findInboxFor*(inboxList: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]],
                  nid: NodeId): seq[Envelope] =
  ## Retrouve la boîte de réception d'un nœud (D1).
  for item in inboxList:
    if item.nodeId == nid:
      var cloned: seq[Envelope] = @[]
      for e in item.envelopes:
        cloned.add(cloneEnvelope(e))
      result = cloned
      return
  result = @[]

proc makeStagedOutcomeTask*(staged: StagedNodeOutcome): proc(): NodeOutcome {.gcsafe.} =
  ## Rejoue une issue préparée lors d'une reprise sans réexécuter le nœud (C4, J03).
  result = proc(): NodeOutcome {.gcsafe.} =
    result = NodeOutcome(
      deltas: staged.deltas,
      outbound: staged.outbound,
      info: staged.info,
      err: none(RuntimeError)
    )

proc findResumedStagedOutcome*(cpOpt: Option[Checkpoint], nid: NodeId,
                              aid: ActivationId): Option[StagedNodeOutcome] =
  ## Cherche l'issue préparée d'une activation dans le checkpoint de reprise (C4).
  if cpOpt.isNone:
    result = none(StagedNodeOutcome)
    return
  let cp = cpOpt.get()
  let exact = findCompletedActivation(cp, aid)
  if exact.isSome and exact.get().stagedOutcome.isSome:
    result = exact.get().stagedOutcome
    return
  for ac in cp.activations:
    if ac.activationId.nodeId == nid and ac.activationId.branch == aid.branch and
       ac.activationId.attempt == aid.attempt and ac.state == askCompleted and
       ac.stagedOutcome.isSome:
      result = ac.stagedOutcome
      return
  result = none(StagedNodeOutcome)

proc barrierCountsFromSnapshot*(g: GraphDef, snap: JsonNode): seq[tuple[channelId: ChannelId, targetNode: NodeId, received: int, expected: int]] =
  ## Extrait les compteurs de barrière d'un instantané du routeur (C6).
  var res: seq[tuple[channelId: ChannelId, targetNode: NodeId, received: int, expected: int]] = @[]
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
      if b.kind == JObject and b.hasKey("channelId") and b["channelId"].kind == JString and
         b["channelId"].getStr() == $ch.id and b.hasKey("barrierReceived") and
         b["barrierReceived"].kind == JArray:
        recCount = b["barrierReceived"].len
        break
    res.add((channelId: ch.id, targetNode: tgt, received: recCount, expected: expCount))
  result = res

proc mixSeed64*(x: uint64): uint64 =
  ## Mélange une graine 64 bits de façon déterministe (I7, R35).
  var z = x + 0x9e3779b97f4a7c15'u64
  z = (z xor (z shr 30)) * 0xbf58476d1ce4e5b9'u64
  z = (z xor (z shr 27)) * 0x94d049bb133111eb'u64
  result = z xor (z shr 31)

proc makeDeterministicNodeRng*(seed: uint64): Rng =
  ## Construit un Rng déterministe à partir d'une graine (I7, R35).
  var s = if seed == 0'u64: 0x9e3779b97f4a7c15'u64 else: seed
  result = Rng(
    nextInt: proc(bound: int): int {.gcsafe.} =
      if bound <= 0:
        result = 0
      else:
        s = s + 0x9e3779b97f4a7c15'u64
        let z = mixSeed64(s)
        result = int(z mod uint64(bound)),
    nextFloat: proc(): float {.gcsafe.} =
      s = s + 0x9e3779b97f4a7c15'u64
      let z = mixSeed64(s)
      result = float((z shr 11) and 0x1FFFFFFFFFFFFF'u64) / float(0x20000000000000'u64)
  )

proc deriveNodeRng*(baseRng: Rng, step: int, nid: NodeId): Rng =
  ## Dérive le Rng d'un nœud pour un step donné (I7, R35).
  let hi = uint64(baseRng.nextInt(0x3FFFFFFF))
  let lo = uint64(baseRng.nextInt(0x3FFFFFFF))
  var nidHash = 14695981039346656037'u64
  for ch in $nid:
    nidHash = (nidHash xor uint64(ord(ch))) * 1099511628211'u64
  let nodeSeed = mixSeed64((hi shl 30) xor lo xor (uint64(step) * 0x9e3779b97f4a7c15'u64) xor nidHash)
  result = makeDeterministicNodeRng(nodeSeed)

proc makeNodeTask*(runner: NodeRunner, ctx: NodeContext): proc(): NodeOutcome {.gcsafe.} =
  ## Enveloppe un NodeRunner en tâche exécutable par l'Executor (R29).
  result = proc(): NodeOutcome {.gcsafe.} =
    try:
      result = runner.run(ctx)
    except CatchableError as e:
      result = NodeOutcome(
        err: some(makeError(ekNode, "errUnhandledNodeException", e.msg, ctx.node.id, ctx.step))
      )

proc makePrebuiltTask*(outcome: NodeOutcome): proc(): NodeOutcome {.gcsafe.} =
  ## Enveloppe une issue déjà calculée en tâche (C9).
  result = proc(): NodeOutcome {.gcsafe.} =
    result = outcome

proc makeLeaseDeniedTask*(err: RuntimeError): proc(): NodeOutcome {.gcsafe.} =
  ## Produit une tâche dont l'issue est le refus de bail ou de budget (C2.2).
  result = proc(): NodeOutcome {.gcsafe.} =
    result = NodeOutcome(err: some(err))

proc fixJoinJsonArrays*(j: JsonNode): JsonNode =
  ## Normalise les tableaux vides d'un état de jointure sérialisé (R12).
  result = canonicalJson(j)
  if result.kind == JObject:
    if result.hasKey("cancelledNodes") and result["cancelledNodes"].kind == JNull:
      result["cancelledNodes"] = newJArray()
    if result.hasKey("trackers") and result["trackers"].kind == JArray:
      for i in 0 ..< result["trackers"].len:
        let tr = result["trackers"][i]
        if tr.kind == JObject:
          if tr.hasKey("cancelledNodes") and tr["cancelledNodes"].kind == JNull:
            tr["cancelledNodes"] = newJArray()
          if tr.hasKey("winnerBranches") and tr["winnerBranches"].kind == JNull:
            tr["winnerBranches"] = newJArray()

proc buildCheckpointMeta*(coord: JoinCoordinator, subCps: JsonNode,
                          humanWaitStarted: JsonNode = nil,
                          humanResolved: JsonNode = nil): JsonNode =
  ## Construit les méta du checkpoint : jointures, sous-graphes et échéances humaines (C4, C7, C8, SI-35).
  var obj = newJObject()
  if coord.trackers.len > 0:
    obj["joinState"] = fixJoinJsonArrays(joinCoordinatorToJson(coord))
  if not subCps.isNil and subCps.kind == JObject and subCps.len > 0:
    obj["subgraphCheckpoints"] = canonicalJson(subCps)
  if not humanWaitStarted.isNil and humanWaitStarted.kind == JObject and humanWaitStarted.len > 0:
    obj["humanWaitStarted"] = canonicalJson(humanWaitStarted)
  if not humanResolved.isNil and humanResolved.kind == JObject and humanResolved.len > 0:
    obj["humanResolved"] = canonicalJson(humanResolved)
  result = if obj.len > 0: canonicalJson(obj) else: newJNull()

proc hasAnyWaitQueue*(snap: JsonNode): bool =
  ## Indique si un instantané du routeur contient une file en attente bornée (C7.5).
  if snap.isNil or snap.kind != JObject or not snap.hasKey("buckets") or snap["buckets"].kind != JArray:
    result = false
    return
  for b in snap["buckets"].items:
    if b.kind == JObject and b.hasKey("waitQueue") and b["waitQueue"].kind == JArray and b["waitQueue"].len > 0:
      result = true
      return
  result = false

proc hasCompletedEndNode*(g: GraphDef, completedNodes: seq[NodeId]): bool =
  ## Indique si un nœud de fin a été exécuté (D6).
  for nid in completedNodes:
    let nOpt = g.findNode(nid)
    if nOpt.isSome and nOpt.get().category == ncEnd:
      result = true
      return
  result = false

proc parseStalePublishEpoch*(cfg: RunConfig): int64 =
  ## Lit l'epoch périmé injecté par la configuration de faute (C2.3).
  if cfg.injectedStaleEpoch > 0'i64:
    result = cfg.injectedStaleEpoch
    return
  const prefix = "stale_publish:epoch="
  if cfg.injectFault.startsWith(prefix):
    let tail = cfg.injectFault[prefix.len .. ^1].strip()
    if tail.len > 0:
      try:
        let v = parseBiggestInt(tail)
        if v > 0'i64:
          result = v
          return
      except ValueError:
        discard
  result = 0'i64
