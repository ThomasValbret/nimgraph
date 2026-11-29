## Capture canonique d'inbox, enveloppes en transit et construction de Checkpoint (C4.1, C4.4, R12).
import std/[json, options, algorithm]
import ./[ids, types, state, checkpoint, resume_fragility]

proc encodePendingInbox*(inbox: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]]): JsonNode =
  ## Sérialise la boîte de réception en attente en JSON canonique trié par NodeId (R12).
  var sortedNodes = inbox
  sort(sortedNodes, proc(a, b: tuple[nodeId: NodeId, envelopes: seq[Envelope]]): int =
    cmp(a.nodeId, b.nodeId)
  )
  var arr = newJArray()
  for item in sortedNodes:
    var envsArr = newJArray()
    for e in item.envelopes:
      envsArr.add(envelopeToJson(e))
    var obj = newJObject()
    obj["envelopes"] = envsArr
    obj["nodeId"] = item.nodeId.toJson()
    arr.add(canonicalJson(obj))
  result = arr

proc decodePendingInbox*(node: JsonNode,
                         expectedVersion: string = ""): tuple[inbox: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]], err: Option[RuntimeError]] =
  ## Décode la boîte de réception en attente avec vérification stricte de version optionnelle (I2, AC4.3).
  var outList: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]] = @[]
  if node.isNil or node.kind != JArray:
    result = (outList, some(makeError(ekValidation, "errMalformedCheckpointInbox", "pendingInbox must be array")))
    return
  for item in node.items:
    if item.kind != JObject or not item.hasKey("nodeId") or item["nodeId"].kind != JString or
       not item.hasKey("envelopes") or item["envelopes"].kind != JArray:
      result = (outList, some(makeError(ekValidation, "errMalformedCheckpointInbox", "Invalid pendingInbox item")))
      return
    var envs: seq[Envelope] = @[]
    for eNode in item["envelopes"].items:
      if expectedVersion.len > 0:
        let strictIss = checkStrictSchemaVersion(eNode, expectedVersion)
        if strictIss.isSome:
          result = (outList, some(checkpointIssueToError(strictIss.get())))
          return
      let eRes = envelopeFromJson(eNode)
      if eRes.issue.isSome:
        result = (outList, some(checkpointIssueToError(eRes.issue.get())))
        return
      envs.add(eRes.env)
    outList.add((nodeId: NodeId(item["nodeId"].getStr()), envelopes: envs))
  result = (outList, none(RuntimeError))

proc collectInTransitEnvelopes*(pendingInbox: seq[Envelope],
                                routerEnvelopes: seq[Envelope],
                                stagedOutbound: seq[Envelope] = @[]): seq[Envelope] =
  ## Regroupe, déduplique et trie canoniquement les enveloppes en transit (C4.1, R12).
  var combined: seq[tuple[env: Envelope, key: string]] = @[]
  for e in pendingInbox:
    combined.add((env: e, key: toCanonicalJsonString(envelopeToJson(e))))
  for e in routerEnvelopes:
    combined.add((env: e, key: toCanonicalJsonString(envelopeToJson(e))))
  for e in stagedOutbound:
    combined.add((env: e, key: toCanonicalJsonString(envelopeToJson(e))))
  sort(combined, proc(a, b: tuple[env: Envelope, key: string]): int =
    result = cmpEnvelopeCanonical(a.env, b.env)
    if result == 0:
      result = cmp(a.key, b.key)
  )
  var deduped: seq[Envelope] = @[]
  var prevKey = ""
  var hasPrev = false
  for item in combined:
    if not hasPrev or item.key != prevKey:
      deduped.add(item.env)
      prevKey = item.key
      hasPrev = true
  result = deduped

proc appendDecodedEnvelope(dst: var seq[Envelope], envNode: JsonNode) =
  let eRes = envelopeFromJson(envNode)
  if eRes.issue.isNone:
    dst.add(eRes.env)

proc extractInTransitEnvelopes*(channelStates: JsonNode,
                                extraOutbound: seq[Envelope] = @[]): seq[Envelope] =
  ## Extrait les enveloppes en transit depuis channelStates et sorties en attente (C4.1, R12).
  var inboxEnvs: seq[Envelope] = @[]
  var routerEnvs: seq[Envelope] = @[]
  if not channelStates.isNil and channelStates.kind == JObject:
    if channelStates.hasKey("pendingInbox") and channelStates["pendingInbox"].kind == JArray:
      for item in channelStates["pendingInbox"].items:
        if item.kind == JObject and item.hasKey("envelopes") and item["envelopes"].kind == JArray:
          for eNode in item["envelopes"].items:
            appendDecodedEnvelope(inboxEnvs, eNode)
    if channelStates.hasKey("router") and channelStates["router"].kind == JObject:
      let rt = channelStates["router"]
      if rt.hasKey("pending") and rt["pending"].kind == JArray:
        for item in rt["pending"].items:
          if item.kind == JObject and item.hasKey("envelope"):
            appendDecodedEnvelope(routerEnvs, item["envelope"])
      if rt.hasKey("buckets") and rt["buckets"].kind == JArray:
        for b in rt["buckets"].items:
          if b.kind == JObject:
            for field in ["queue", "latestItems", "barrierReceived"]:
              if b.hasKey(field) and b[field].kind == JArray:
                for qItem in b[field].items:
                  if qItem.kind == JObject and qItem.hasKey("envelope"):
                    appendDecodedEnvelope(routerEnvs, qItem["envelope"])
  result = collectInTransitEnvelopes(inboxEnvs, routerEnvs, extraOutbound)

proc mergeCompletedNodes*(existing, newlyCompleted: seq[NodeId]): seq[NodeId] =
  ## Fusionne, déduplique et trie les NodeId complétés (R12).
  var merged: seq[NodeId] = @[]
  for nid in existing:
    if not (nid in merged):
      merged.add(nid)
  for nid in newlyCompleted:
    if not (nid in merged):
      merged.add(nid)
  sort(merged)
  result = merged

proc mergeCompletedAttempts*(existing, newlyCompleted: seq[ActivationId]): seq[ActivationId] =
  ## Fusionne, déduplique et trie les ActivationId aboutis (R12, C4.1).
  var merged: seq[ActivationId] = @[]
  for aid in existing:
    if not (aid in merged):
      merged.add(aid)
  for aid in newlyCompleted:
    if not (aid in merged):
      merged.add(aid)
  sort(merged, cmpActivationId)
  result = merged

proc buildStepCheckpoint*(g: GraphDef,
                          runId: RunId,
                          step: int,
                          nextSeq: int64,
                          currentState: State,
                          readyNodes: seq[NodeId],
                          completedNodes: seq[NodeId],
                          pendingInbox: seq[tuple[nodeId: NodeId, envelopes: seq[Envelope]]],
                          routerSnapshot: JsonNode,
                          activations: seq[ActivationCheckpoint],
                          completedAttempts: seq[ActivationId],
                          unknownEffects: seq[ExternalEffectOutcome],
                          status: RunStatus,
                          stagedOutbound: seq[Envelope] = @[],
                          meta: JsonNode = newJNull()): Checkpoint =
  ## Construit un Checkpoint "1.1" canonique à tout point de fragilité ou fin d'étape (C4.1, C4.4, R12).
  var chWrap = newJObject()
  chWrap["pendingInbox"] = encodePendingInbox(pendingInbox)
  chWrap["router"] = if routerSnapshot.isNil: newJNull() else: canonicalJson(routerSnapshot)
  chWrap["schemaVersion"] = %CurrentSchemaVersion
  let canonChannels = canonicalJson(chWrap)

  var sortedReady = readyNodes
  sort(sortedReady)

  var sortedActs = activations
  sort(sortedActs, proc(a, b: ActivationCheckpoint): int =
    result = cmpActivationId(a.activationId, b.activationId)
    if result == 0:
      result = cmp(a.epoch, b.epoch)
  )

  var sortedUnknowns = unknownEffects
  sort(sortedUnknowns, proc(a, b: ExternalEffectOutcome): int =
    result = cmpActivationId(a.activationId, b.activationId)
    if result == 0:
      result = cmp(a.epoch, b.epoch)
    if result == 0:
      result = cmp(a.effectKind, b.effectKind)
  )

  result = Checkpoint(
    schemaVersion: CurrentSchemaVersion,
    runId: runId,
    graphId: g.id,
    graphHash: computeGraphHash(g),
    step: step,
    nextSeq: nextSeq,
    state: stateToJson(currentState),
    readyNodes: sortedReady,
    completedNodes: mergeCompletedNodes(@[], completedNodes),
    channelStates: canonChannels,
    activations: sortedActs,
    inTransitEnvelopes: extractInTransitEnvelopes(canonChannels, stagedOutbound),
    completedAttempts: mergeCompletedAttempts(@[], completedAttempts),
    unknownEffects: sortedUnknowns,
    status: status,
    meta: if meta.isNil: newJNull() else: canonicalJson(meta)
  )
