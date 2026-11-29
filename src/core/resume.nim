## Aides déterministes de reprise multi-runs, validation et points de fragilité (C4, AC4.1-AC4.3, SI-12).
import std/[json, options, algorithm, strutils]
import ./[ids, types, state, graph, checkpoint]

type
  FragilityPoint* = enum
    fpNone = ""
    fpPreBarrier = "pre_barrier"
    fpPostBarrier = "post_barrier"
    fpPrePublish = "pre_publish"
    fpPostPublish = "post_publish"
    fpPreCheckpoint = "pre_checkpoint"
    fpPostCheckpoint = "post_checkpoint"

proc parseFragilityPoint*(s: string): Option[FragilityPoint] =
  ## Parse strictement un nom de point de fragilité C4.4.
  case s
  of "": result = some(fpNone)
  of "pre_barrier": result = some(fpPreBarrier)
  of "post_barrier": result = some(fpPostBarrier)
  of "pre_publish": result = some(fpPrePublish)
  of "post_publish": result = some(fpPostPublish)
  of "pre_checkpoint": result = some(fpPreCheckpoint)
  of "post_checkpoint": result = some(fpPostCheckpoint)
  else: result = none(FragilityPoint)

proc shouldInterruptAtImpl(interruptAt: string, point: string, step: int,
                           hasExecutableWork: bool, activeNodes: seq[NodeId]): bool =
  if interruptAt.len == 0 or not hasExecutableWork or step < 0:
    result = false
    return
  let parsed = parseFragilityPoint(point)
  if parsed.isNone or parsed.get() == fpNone:
    result = false
    return
  let colonIdx = interruptAt.find(':')
  if colonIdx < 0:
    result = interruptAt == point
  else:
    let ptPart = interruptAt[0 ..< colonIdx]
    let nidPart = interruptAt[colonIdx + 1 .. ^1]
    result = (ptPart == point) and (nidPart.len > 0) and (NodeId(nidPart) in activeNodes)

proc shouldInterruptAt*(interruptAt: string, point: string, step: int = 0,
                        hasExecutableWork: bool = true,
                        scopedNodes: seq[NodeId] = @[]): bool =
  ## Indique si l'exécution doit s'interrompre au point de fragilité (ou point:nodeId) donné (C4.4, C8).
  result = shouldInterruptAtImpl(interruptAt, point, step, hasExecutableWork, scopedNodes)

proc shouldInterruptAt*(interruptAt, point: string; activeNodes: seq[NodeId]): bool =
  ## Surcharge vérifiant l'interruption au point de fragilité scopé sur activeNodes (C8).
  result = shouldInterruptAtImpl(interruptAt, point, 0, true, activeNodes)

proc shouldInterruptAt*(interruptAt: string, point: FragilityPoint,
                        hasExecutableWork: bool = true): bool =
  ## Surcharge typée indiquant si l'exécution doit s'interrompre au FragilityPoint donné (C4.4).
  result = shouldInterruptAtImpl(interruptAt, $point, 0, hasExecutableWork, @[])

proc computeGraphHash*(g: GraphDef): string =
  ## Calcule un digest déterministe FNV-1a 64 bits sur le JSON canonique du graphe (C4, R12).
  let s = toCanonicalJsonString(graphToJson(g))
  var h = 14695981039346656037'u64
  for ch in s:
    h = h xor uint64(ord(ch))
    h = h * 1099511628211'u64
  var hex = ""
  const digits = "0123456789abcdef"
  for i in countdown(15, 0):
    hex.add(digits[int((h shr (i * 4)) and 0xF'u64)])
  result = hex

proc checkpointIssueToError*(iss: ValidationIssue, step: int = 0): RuntimeError =
  ## Convertit une ValidationIssue de checkpoint en RuntimeError typé (ekVersion ou ekValidation).
  let kind = if iss.clause in ["I2/R9", "V1"]: ekVersion else: ekValidation
  result = makeError(kind, iss.code, iss.message, iss.nodeId, step)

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

proc validateResumeCheckpoint*(g: GraphDef, cp: Checkpoint): Option[RuntimeError] =
  ## Valide fermement un Checkpoint avant reprise : version, graphId, graphHash, état, canaux et nœuds (C4, SI-12, AC4.3).
  if not isSupportedSchemaVersion(cp.schemaVersion):
    result = some(makeError(ekVersion, "errUnsupportedSchemaVersion",
      "Checkpoint schemaVersion must be '1.0' or '1.1'"))
    return
  if cp.graphId != g.id:
    result = some(makeError(ekValidation, "errCheckpointGraphMismatch",
      "Checkpoint graphId '" & cp.graphId & "' does not match '" & g.id & "'"))
    return
  if cp.graphHash.len > 0:
    let expectedHash = computeGraphHash(g)
    if cp.graphHash != expectedHash:
      result = some(makeError(ekValidation, "errCheckpointGraphMismatch",
        "Checkpoint graphHash '" & cp.graphHash & "' does not match '" & expectedHash & "'"))
      return
  if cp.step < 0:
    result = some(makeError(ekValidation, "errInvalidCheckpointStep",
      "Checkpoint step must be >= 0"))
    return
  if cp.nextSeq < 0:
    result = some(makeError(ekValidation, "errInvalidCheckpointSeq",
      "Checkpoint nextSeq must be >= 0"))
    return

  if cp.schemaVersion == "1.0":
    if cp.activations.len > 0 or cp.inTransitEnvelopes.len > 0 or
       cp.completedAttempts.len > 0 or cp.unknownEffects.len > 0:
      result = some(makeError(ekVersion, "errVersionFieldMismatch",
        "Checkpoint 1.0 cannot contain non-empty 1.1 activation/envelope/attempt/unknownEffect fields"))
      return
    let stStrict = checkStrictSchemaVersion(cp.state, "1.0")
    if stStrict.isSome:
      result = some(checkpointIssueToError(stStrict.get(), cp.step))
      return
  else:
    let stVer = checkSchemaVersion(cp.state)
    if stVer.isSome:
      result = some(checkpointIssueToError(stVer.get(), cp.step))
      return

  let stRes = stateFromJson(cp.state, g.slots)
  if stRes.err.isSome:
    result = stRes.err
    return

  if cp.channelStates.isNil or cp.channelStates.kind != JObject:
    result = some(makeError(ekValidation, "errMalformedCheckpointChannels",
      "Checkpoint channelStates must be an object"))
    return
  let hasRouter = cp.channelStates.hasKey("router")
  if cp.schemaVersion != "1.0" and not hasRouter:
    result = some(makeError(ekValidation, "errMalformedCheckpointChannels",
      "Checkpoint channelStates missing 'router'"))
    return
  if hasRouter and cp.channelStates["router"].kind != JObject:
    result = some(makeError(ekValidation, "errMalformedCheckpointChannels",
      "Checkpoint channelStates.router must be an object"))
    return
  if cp.schemaVersion == "1.0":
    if cp.channelStates.hasKey("schemaVersion"):
      let csStrict = checkStrictSchemaVersion(cp.channelStates, "1.0")
      if csStrict.isSome:
        result = some(checkpointIssueToError(csStrict.get(), cp.step))
        return
    if hasRouter and cp.channelStates["router"].hasKey("schemaVersion"):
      let rtStrict = checkStrictSchemaVersion(cp.channelStates["router"], "1.0")
      if rtStrict.isSome:
        result = some(checkpointIssueToError(rtStrict.get(), cp.step))
        return

  if cp.channelStates.hasKey("pendingInbox"):
    let strictEnvVer = if cp.schemaVersion == "1.0": "1.0" else: ""
    let inRes = decodePendingInbox(cp.channelStates["pendingInbox"], strictEnvVer)
    if inRes.err.isSome:
      result = inRes.err
      return
    for item in inRes.inbox:
      if g.findNode(item.nodeId).isNone:
        result = some(makeError(ekValidation, "errUnknownCheckpointNode",
          "Checkpoint pendingInbox references unknown node '" & $item.nodeId & "'",
          item.nodeId, cp.step))
        return

  var seenReady: seq[NodeId] = @[]
  for nid in cp.readyNodes:
    if g.findNode(nid).isNone:
      result = some(makeError(ekValidation, "errUnknownCheckpointNode",
        "Checkpoint readyNodes references unknown node '" & $nid & "'", nid, cp.step))
      return
    if nid in seenReady:
      result = some(makeError(ekValidation, "errDuplicateReadyNode",
        "Checkpoint readyNodes contains duplicate node '" & $nid & "'", nid, cp.step))
      return
    seenReady.add(nid)

  for nid in cp.completedNodes:
    if g.findNode(nid).isNone:
      result = some(makeError(ekValidation, "errUnknownCheckpointNode",
        "Checkpoint completedNodes references unknown node '" & $nid & "'", nid, cp.step))
      return

  for ac in cp.activations:
    if not ac.activationId.nodeId.isEmpty() and g.findNode(ac.activationId.nodeId).isNone:
      result = some(makeError(ekValidation, "errUnknownCheckpointNode",
        "Checkpoint activations references unknown node '" & $ac.activationId.nodeId & "'",
        ac.activationId.nodeId, cp.step))
      return

  for eff in cp.unknownEffects:
    if not eff.activationId.nodeId.isEmpty() and g.findNode(eff.activationId.nodeId).isNone:
      result = some(makeError(ekValidation, "errUnknownCheckpointNode",
        "Checkpoint unknownEffects references unknown node '" & $eff.activationId.nodeId & "'",
        eff.activationId.nodeId, cp.step))
      return

  result = none(RuntimeError)

proc validateResumeCheckpoint*(cp: Checkpoint, g: GraphDef): Option[RuntimeError] =
  ## Surcharge inversée validant un Checkpoint avant reprise pour compatibilité d'appel (C4, SI-12).
  result = validateResumeCheckpoint(g, cp)

proc findCompletedActivation*(cp: Checkpoint, aid: ActivationId): Option[ActivationCheckpoint] =
  ## Recherche une activation déjà validée (askCompleted) pour éviter toute réexécution (C4.2).
  for ac in cp.activations:
    if ac.activationId == aid and ac.state == askCompleted:
      result = some(ac)
      return
  result = none(ActivationCheckpoint)

proc hasCompletedAttempt*(cp: Checkpoint, aid: ActivationId): bool =
  ## Indique si une tentative d'activation a déjà abouti dans le checkpoint (C4.1, C4.2).
  for doneAid in cp.completedAttempts:
    if doneAid == aid:
      result = true
      return
  for ac in cp.activations:
    if ac.activationId == aid and ac.state == askCompleted:
      result = true
      return
  result = false

proc isAttemptCompleted*(cp: Checkpoint, aid: ActivationId): bool =
  ## Alias de compatibilité vérifiant si une tentative d'activation a déjà abouti (C4.1, C4.2).
  result = hasCompletedAttempt(cp, aid)

proc findUnknownEffects*(cp: Checkpoint): seq[ExternalEffectOutcome] =
  ## Retourne les effets externes encore à statut eesUnknown triés canoniquement (C4.3, J03).
  var outList: seq[ExternalEffectOutcome] = @[]
  for eff in cp.unknownEffects:
    if eff.status == eesUnknown:
      outList.add(eff)
  sort(outList, proc(a, b: ExternalEffectOutcome): int =
    result = cmpActivationId(a.activationId, b.activationId)
    if result == 0: result = cmp(a.epoch, b.epoch)
    if result == 0: result = cmp(a.effectKind, b.effectKind)
  )
  result = outList

proc hasUnknownEffects*(cp: Checkpoint): seq[ExternalEffectOutcome] =
  ## Alias retournant les effets externes encore à statut eesUnknown triés canoniquement (C4.3, J03).
  result = findUnknownEffects(cp)

proc unknownEffectsForNode*(cp: Checkpoint, nid: NodeId): seq[ExternalEffectOutcome] =
  ## Retourne les effets externes d'issue inconnue associés à un nœud donné (C4.3, J03).
  var outList: seq[ExternalEffectOutcome] = @[]
  for eff in findUnknownEffects(cp):
    if eff.activationId.nodeId == nid:
      outList.add(eff)
  result = outList

proc makeUnknownEffectError*(eff: ExternalEffectOutcome, step: int = 0): RuntimeError =
  ## Construit l'erreur typée J03 exposant un effet externe d'issue inconnue sans relance ni conversion (C4.3, AC4.2).
  var metaObj = externalEffectOutcomeToJson(eff)
  metaObj["j03"] = %true
  result = makeError(
    ekTimeout,
    "errUnknownExternalEffect",
    "External effect '" & eff.effectKind & "' for activation '" &
      $eff.activationId.nodeId & "' has unknown outcome (J03): " & eff.reason,
    eff.activationId.nodeId,
    step,
    recoverable = false,
    meta = canonicalJson(metaObj)
  )

proc makeUnknownExternalEffectError*(eff: ExternalEffectOutcome, step: int = 0): RuntimeError =
  ## Alias construisant l'erreur typée J03 exposant un effet externe d'issue inconnue (C4.3, AC4.2).
  result = makeUnknownEffectError(eff, step)

proc isTerminalCheckpoint*(cp: Checkpoint): bool =
  ## Indique si le checkpoint représente un run déjà terminé sans nœuds ni effets inconnus restants.
  result = (cp.status in {rsCompleted, rsFailed}) and
    cp.readyNodes.len == 0 and
    findUnknownEffects(cp).len == 0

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
