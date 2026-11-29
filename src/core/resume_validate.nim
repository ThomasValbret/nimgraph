## Validation de Checkpoint avant reprise, requêtes d'activations et effets inconnus J03 (C4, AC4.1-AC4.3, SI-12).
import std/[json, options, algorithm]
import ./[ids, types, state, graph, checkpoint, resume_fragility, resume_snapshot]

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
