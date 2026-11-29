## Points de reprise déterministes multi-runs sans closure (C4, C-VER-1, I2, I4, R12, SI-12).
import std/[json, options, algorithm]
import ./[ids, types, lease]

type
  ActivationStateKind* = enum
    askPending = "pending"
    askRunning = "running"
    askCompleted = "completed"
    askUnknown = "unknown"
    askFailed = "failed"

  StagedNodeOutcome* = object
    deltas*: seq[Delta]
    outbound*: seq[Envelope]
    info*: seq[InfoEvent]

  ActivationCheckpoint* = object
    activationId*: ActivationId
    epoch*: int64
    state*: ActivationStateKind
    lease*: Option[Lease]
    stagedOutcome*: Option[StagedNodeOutcome]

  Checkpoint* = object
    schemaVersion*: string
    runId*: RunId
    graphId*: string
    graphHash*: string
    step*: int
    nextSeq*: int64
    state*: JsonNode
    readyNodes*: seq[NodeId]
    completedNodes*: seq[NodeId]
    channelStates*: JsonNode
    activations*: seq[ActivationCheckpoint]
    inTransitEnvelopes*: seq[Envelope]
    completedAttempts*: seq[ActivationId]
    unknownEffects*: seq[ExternalEffectOutcome]
    status*: RunStatus
    meta*: JsonNode

proc issOpt(code, msg: string, clause = "I2"): Option[ValidationIssue] =
  result = some(makeIssue(clause, code, msg))

proc hasStr(n: JsonNode, k: string): bool =
  result = n.hasKey(k) and n[k].kind == JString

proc hasInt(n: JsonNode, k: string): bool =
  result = n.hasKey(k) and n[k].kind == JInt

proc hasArr(n: JsonNode, k: string): bool =
  result = n.hasKey(k) and n[k].kind == JArray

template retVal(v: untyped): untyped =
  result = v
  return

proc parseActivationStateKind*(s: string): Option[ActivationStateKind] =
  ## Parse strictement un ActivationStateKind fermé (C4.1).
  case s
  of "pending": result = some(askPending)
  of "running": result = some(askRunning)
  of "completed": result = some(askCompleted)
  of "unknown": result = some(askUnknown)
  of "failed": result = some(askFailed)
  else: result = none(ActivationStateKind)

proc parseExternalEffectStatus*(s: string): Option[ExternalEffectStatus] =
  ## Parse strictement un ExternalEffectStatus fermé (C4.3, J03).
  case s
  of "unknown": result = some(eesUnknown)
  of "completed": result = some(eesCompleted)
  of "failed": result = some(eesFailed)
  else: result = none(ExternalEffectStatus)

proc cmpActivationId*(a, b: ActivationId): int =
  ## Compare deux ActivationId pour le tri canonique déterministe (R12, C4.1).
  result = cmp(a.runId, b.runId)
  if result == 0: result = cmp(a.nodeId, b.nodeId)
  if result == 0: result = cmp(a.branch, b.branch)
  if result == 0: result = cmp(a.attempt, b.attempt)

proc cmpEnvelopeCanonical*(a, b: Envelope): int =
  ## Compare deux Envelope pour le tri canonique déterministe (R12, C4.1).
  result = cmp(a.step, b.step)
  if result == 0: result = cmp(a.fromNode, b.fromNode)
  if result == 0:
    let aTo = if a.toNode.isSome: $a.toNode.get() else: ""
    let bTo = if b.toNode.isSome: $b.toNode.get() else: ""
    result = cmp(aTo, bTo)
  if result == 0: result = cmp(a.channelId, b.channelId)
  if result == 0: result = cmp(a.id, b.id)

proc stagedNodeOutcomeToJson*(s: StagedNodeOutcome): JsonNode =
  ## Sérialise un StagedNodeOutcome en JSON canonique (R12, C4.4).
  var deltasArr = newJArray()
  for d in s.deltas: deltasArr.add(deltaToJson(d))
  var outArr = newJArray()
  for env in s.outbound: outArr.add(envelopeToJson(env))
  var infoArr = newJArray()
  for ev in s.info: infoArr.add(infoEventToJson(ev))
  var obj = newJObject()
  obj["deltas"] = deltasArr
  obj["info"] = infoArr
  obj["outbound"] = outArr
  result = canonicalJson(obj)

proc stagedNodeOutcomeFromJson*(node: JsonNode): tuple[outcome: StagedNodeOutcome, issue: Option[ValidationIssue]] =
  ## Décode un StagedNodeOutcome depuis JSON en mode fermé (D6, C4.4).
  var zeroOut = StagedNodeOutcome()
  if node.isNil or node.kind != JObject or not hasArr(node, "deltas") or not hasArr(node, "outbound"):
    retVal (zeroOut, issOpt("errMalformedCheckpoint", "Invalid StagedNodeOutcome JSON"))
  var deltas: seq[Delta] = @[]
  for item in node["deltas"].items:
    let dRes = deltaFromJson(item)
    if dRes.issue.isSome: retVal (zeroOut, dRes.issue)
    deltas.add(dRes.delta)
  var outbound: seq[Envelope] = @[]
  for item in node["outbound"].items:
    let eRes = envelopeFromJson(item)
    if eRes.issue.isSome: retVal (zeroOut, eRes.issue)
    outbound.add(eRes.env)
  var infoEvs: seq[InfoEvent] = @[]
  if node.hasKey("info"):
    if node["info"].kind != JArray:
      retVal (zeroOut, issOpt("errMalformedCheckpoint", "StagedNodeOutcome.info must be an array"))
    for item in node["info"].items:
      let iRes = infoEventFromJson(item)
      if iRes.issue.isSome: retVal (zeroOut, iRes.issue)
      infoEvs.add(iRes.ev)
  result = (StagedNodeOutcome(deltas: deltas, outbound: outbound, info: infoEvs), none(ValidationIssue))

proc activationCheckpointToJson*(ac: ActivationCheckpoint): JsonNode =
  ## Sérialise une ActivationCheckpoint en JSON canonique (R12, C4.1).
  var obj = newJObject()
  obj["activationId"] = activationIdToJson(ac.activationId)
  obj["epoch"] = %ac.epoch
  if ac.lease.isSome: obj["lease"] = leaseToJson(ac.lease.get())
  if ac.stagedOutcome.isSome: obj["stagedOutcome"] = stagedNodeOutcomeToJson(ac.stagedOutcome.get())
  obj["state"] = %($ac.state)
  result = canonicalJson(obj)

proc activationCheckpointFromJson*(node: JsonNode): tuple[activation: ActivationCheckpoint, issue: Option[ValidationIssue]] =
  ## Décode une ActivationCheckpoint depuis JSON en mode fermé (D6, C4.1).
  var zeroAc = ActivationCheckpoint()
  if node.isNil or node.kind != JObject or
     not node.hasKey("activationId") or not hasInt(node, "epoch") or not hasStr(node, "state"):
    retVal (zeroAc, issOpt("errMalformedCheckpoint", "ActivationCheckpoint missing required fields"))
  let aidRes = activationIdFromJson(node["activationId"])
  if aidRes.issue.isSome: retVal (zeroAc, aidRes.issue)
  let epochVal = node["epoch"].getBiggestInt()
  if epochVal < 0:
    retVal (zeroAc, issOpt("errMalformedCheckpoint", "ActivationCheckpoint.epoch must be >= 0"))
  let stateOpt = parseActivationStateKind(node["state"].getStr())
  if stateOpt.isNone:
    retVal (zeroAc, issOpt("errInvalidActivationState", "Unknown ActivationCheckpoint.state"))
  var leaseOpt = none(Lease)
  if node.hasKey("lease") and node["lease"].kind != JNull:
    let lRes = leaseFromJson(node["lease"])
    if lRes.issue.isSome: retVal (zeroAc, lRes.issue)
    leaseOpt = some(lRes.lease)
  var stagedOpt = none(StagedNodeOutcome)
  if node.hasKey("stagedOutcome") and node["stagedOutcome"].kind != JNull:
    let sRes = stagedNodeOutcomeFromJson(node["stagedOutcome"])
    if sRes.issue.isSome: retVal (zeroAc, sRes.issue)
    stagedOpt = some(sRes.outcome)
  result = (ActivationCheckpoint(
    activationId: aidRes.id, epoch: epochVal, state: stateOpt.get(),
    lease: leaseOpt, stagedOutcome: stagedOpt
  ), none(ValidationIssue))

proc externalEffectOutcomeToJson*(e: ExternalEffectOutcome): JsonNode =
  ## Sérialise un ExternalEffectOutcome en JSON canonique (R12, C4.3).
  var obj = newJObject()
  obj["activationId"] = activationIdToJson(e.activationId)
  obj["effectKind"] = %e.effectKind
  obj["epoch"] = %e.epoch
  obj["reason"] = %e.reason
  obj["status"] = %($e.status)
  result = canonicalJson(obj)

proc externalEffectOutcomeFromJson*(node: JsonNode): tuple[effect: ExternalEffectOutcome, issue: Option[ValidationIssue]] =
  ## Décode un ExternalEffectOutcome depuis JSON en mode fermé (D6, C4.3).
  var zeroEff = ExternalEffectOutcome()
  if node.isNil or node.kind != JObject or not node.hasKey("activationId") or
     not hasInt(node, "epoch") or not hasStr(node, "effectKind") or not hasStr(node, "status"):
    retVal (zeroEff, issOpt("errMalformedCheckpoint", "ExternalEffectOutcome missing required fields"))
  let aidRes = activationIdFromJson(node["activationId"])
  if aidRes.issue.isSome: retVal (zeroEff, aidRes.issue)
  let epochVal = node["epoch"].getBiggestInt()
  if epochVal < 0:
    retVal (zeroEff, issOpt("errMalformedCheckpoint", "ExternalEffectOutcome.epoch must be >= 0"))
  let stOpt = parseExternalEffectStatus(node["status"].getStr())
  if stOpt.isNone:
    retVal (zeroEff, issOpt("errInvalidExternalEffectStatus", "Unknown ExternalEffectOutcome.status"))
  var reasonVal = ""
  if node.hasKey("reason"):
    if node["reason"].kind != JString:
      retVal (zeroEff, issOpt("errMalformedCheckpoint", "ExternalEffectOutcome.reason must be a string"))
    reasonVal = node["reason"].getStr()
  result = (ExternalEffectOutcome(
    activationId: aidRes.id, epoch: epochVal, effectKind: node["effectKind"].getStr(),
    status: stOpt.get(), reason: reasonVal
  ), none(ValidationIssue))

proc checkpointToJson*(cp: Checkpoint): JsonNode =
  ## Sérialise un Checkpoint en JSON canonique trié et versionné (I2, I4, R12, C4.1).
  var sortedReady = cp.readyNodes
  sort(sortedReady)
  var readyArr = newJArray()
  for nid in sortedReady: readyArr.add(nid.toJson())

  var sortedComp = cp.completedNodes
  sort(sortedComp)
  var compArr = newJArray()
  for i, nid in sortedComp:
    if i == 0 or nid != sortedComp[i - 1]: compArr.add(nid.toJson())

  var sortedActs = cp.activations
  sort(sortedActs, proc(a, b: ActivationCheckpoint): int =
    result = cmpActivationId(a.activationId, b.activationId)
    if result == 0: result = cmp(a.epoch, b.epoch)
    if result == 0: result = cmp($a.state, $b.state)
  )
  var actsArr = newJArray()
  for ac in sortedActs: actsArr.add(activationCheckpointToJson(ac))

  var sortedEnvs = cp.inTransitEnvelopes
  sort(sortedEnvs, cmpEnvelopeCanonical)
  var envsArr = newJArray()
  for env in sortedEnvs: envsArr.add(envelopeToJson(env))

  var sortedAttempts = cp.completedAttempts
  sort(sortedAttempts, cmpActivationId)
  var attemptsArr = newJArray()
  for i, aid in sortedAttempts:
    if i == 0 or aid != sortedAttempts[i - 1]: attemptsArr.add(activationIdToJson(aid))

  var sortedUnknowns = cp.unknownEffects
  sort(sortedUnknowns, proc(a, b: ExternalEffectOutcome): int =
    result = cmpActivationId(a.activationId, b.activationId)
    if result == 0: result = cmp(a.epoch, b.epoch)
    if result == 0: result = cmp(a.effectKind, b.effectKind)
    if result == 0: result = cmp($a.status, $b.status)
    if result == 0: result = cmp(a.reason, b.reason)
  )
  var unknownsArr = newJArray()
  for eff in sortedUnknowns: unknownsArr.add(externalEffectOutcomeToJson(eff))

  var obj = newJObject()
  obj["activations"] = actsArr
  obj["channelStates"] = canonicalJson(cp.channelStates)
  obj["completedAttempts"] = attemptsArr
  obj["completedNodes"] = compArr
  obj["graphHash"] = %cp.graphHash
  obj["graphId"] = %cp.graphId
  obj["inTransitEnvelopes"] = envsArr
  obj["meta"] = canonicalJson(cp.meta)
  obj["nextSeq"] = %cp.nextSeq
  obj["readyNodes"] = readyArr
  obj["runId"] = cp.runId.toJson()
  obj["schemaVersion"] = if cp.schemaVersion.len > 0: %cp.schemaVersion else: %CurrentSchemaVersion
  obj["state"] = canonicalJson(cp.state)
  obj["status"] = %($cp.status)
  obj["step"] = %cp.step
  obj["unknownEffects"] = unknownsArr
  result = canonicalJson(obj)

proc checkRouterItemsV10(items: JsonNode): Option[ValidationIssue] =
  if items.kind != JArray:
    retVal none(ValidationIssue)
  for item in items.items:
    if item.kind == JObject and item.hasKey("envelope"):
      let iss = checkStrictSchemaVersion(item["envelope"], "1.0")
      if iss.isSome: retVal iss
  result = none(ValidationIssue)

proc checkV10SubArtifacts*(node: JsonNode): Option[ValidationIssue] =
  ## Vérifie qu'un checkpoint 1.0 ne contient aucun sous-artefact 1.1 ou inconnu (AC4.3, SI-12).
  let stIss = checkStrictSchemaVersion(node["state"], "1.0")
  if stIss.isSome: retVal stIss
  if node.hasKey("channelStates") and node["channelStates"].kind == JObject:
    let cs = node["channelStates"]
    if cs.hasKey("schemaVersion"):
      let csIss = checkStrictSchemaVersion(cs, "1.0")
      if csIss.isSome: retVal csIss
    if cs.hasKey("router"):
      if cs["router"].kind != JObject:
        retVal issOpt("errMalformedCheckpoint", "Checkpoint.channelStates.router must be an object")
      let rt = cs["router"]
      if rt.hasKey("schemaVersion"):
        let rtIss = checkStrictSchemaVersion(rt, "1.0")
        if rtIss.isSome: retVal rtIss
      if rt.hasKey("pending"):
        let pIss = checkRouterItemsV10(rt["pending"])
        if pIss.isSome: retVal pIss
      if hasArr(rt, "buckets"):
        for b in rt["buckets"].items:
          if b.kind == JObject:
            for bf in ["queue", "latestItems", "barrierReceived"]:
              if b.hasKey(bf):
                let bIss = checkRouterItemsV10(b[bf])
                if bIss.isSome: retVal bIss
    if cs.hasKey("pendingInbox"):
      if cs["pendingInbox"].kind != JArray:
        retVal issOpt("errMalformedCheckpoint", "Checkpoint.channelStates.pendingInbox must be an array")
      for item in cs["pendingInbox"].items:
        if item.kind == JObject and item.hasKey("envelopes"):
          if item["envelopes"].kind != JArray:
            retVal issOpt("errMalformedCheckpoint", "pendingInbox.envelopes must be an array")
          for envNode in item["envelopes"].items:
            let eIss = checkStrictSchemaVersion(envNode, "1.0")
            if eIss.isSome: retVal eIss
  result = none(ValidationIssue)

proc checkpointFromJson*(node: JsonNode): tuple[checkpoint: Checkpoint, issue: Option[ValidationIssue]] =
  ## Décode un Checkpoint depuis JSON avec compatibilité ascendante "1.0" et validation stricte "1.1" (I2, R9, SI-12, AC4.3).
  var zeroCp = Checkpoint()
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome: retVal (zeroCp, verIssue)
  let ver = node["schemaVersion"].getStr()
  if not hasStr(node, "runId") or not hasStr(node, "graphId") or not hasInt(node, "step") or
     not hasStr(node, "status") or not node.hasKey("state") or node["state"].kind != JObject or
     not hasArr(node, "readyNodes"):
    retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint missing required fields"))
  let stepVal = node["step"].getInt()
  if stepVal < 0:
    retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint.step must be >= 0"))
  let statusOpt = parseRunStatus(node["status"].getStr())
  if statusOpt.isNone:
    retVal (zeroCp, issOpt("errInvalidRunStatus", "Unknown Checkpoint.status", "D6"))
  if ver == "1.0" and statusOpt.get() == rsWaiting:
    retVal (zeroCp, issOpt("errVersionFieldMismatch",
      "RunStatus 'waiting' requires schemaVersion '1.1' (rejected on '1.0')", "I2/R9"))
  var ready: seq[NodeId] = @[]
  for item in node["readyNodes"].items:
    if item.kind != JString:
      retVal (zeroCp, issOpt("errInvalidReadyNode", "Checkpoint.readyNodes must contain strings", "D6"))
    ready.add(NodeId(item.getStr()))

  var completed: seq[NodeId] = @[]
  if node.hasKey("completedNodes"):
    if node["completedNodes"].kind != JArray:
      retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint.completedNodes must be an array"))
    for item in node["completedNodes"].items:
      if item.kind != JString:
        retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint.completedNodes must contain strings"))
      completed.add(NodeId(item.getStr()))

  var gHash = ""
  if node.hasKey("graphHash"):
    if node["graphHash"].kind != JString:
      retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint.graphHash must be a string"))
    gHash = node["graphHash"].getStr()

  var nextSeqVal = 0'i64
  if node.hasKey("nextSeq"):
    if node["nextSeq"].kind != JInt:
      retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint.nextSeq must be an integer"))
    nextSeqVal = node["nextSeq"].getBiggestInt()
    if nextSeqVal < 0:
      retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint.nextSeq must be >= 0"))

  var chStates = newJNull()
  if node.hasKey("channelStates"):
    if not (node["channelStates"].kind in {JObject, JNull}):
      retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint.channelStates must be an object or null"))
    chStates = canonicalJson(node["channelStates"])

  var acts: seq[ActivationCheckpoint] = @[]
  var transitEnvs: seq[Envelope] = @[]
  var compAtts: seq[ActivationId] = @[]
  var unkEffects: seq[ExternalEffectOutcome] = @[]

  if ver == "1.0":
    let subIss = checkV10SubArtifacts(node)
    if subIss.isSome: retVal (zeroCp, subIss)
    for k in ["activations", "inTransitEnvelopes", "completedAttempts", "unknownEffects"]:
      if node.hasKey(k):
        if node[k].kind != JArray:
          retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint." & k & " must be an array"))
        if node[k].len > 0:
          retVal (zeroCp, issOpt("errVersionFieldMismatch",
            "Checkpoint 1.0 cannot contain non-empty 1.1 field '" & k & "'", "I2/R9"))
  else:
    let stIss = checkSchemaVersion(node["state"])
    if stIss.isSome: retVal (zeroCp, stIss)
    if chStates.kind == JObject:
      if chStates.hasKey("schemaVersion"):
        let csIss = checkSchemaVersion(chStates)
        if csIss.isSome: retVal (zeroCp, csIss)
      if chStates.hasKey("router") and chStates["router"].kind == JObject and
         chStates["router"].hasKey("schemaVersion"):
        let rtIss = checkSchemaVersion(chStates["router"])
        if rtIss.isSome: retVal (zeroCp, rtIss)
    for k in ["activations", "inTransitEnvelopes", "completedAttempts", "unknownEffects"]:
      if not hasArr(node, k):
        retVal (zeroCp, issOpt("errMalformedCheckpoint", "Checkpoint 1.1 missing required array '" & k & "'"))
    for item in node["activations"].items:
      let aRes = activationCheckpointFromJson(item)
      if aRes.issue.isSome: retVal (zeroCp, aRes.issue)
      acts.add(aRes.activation)
    for item in node["inTransitEnvelopes"].items:
      let eRes = envelopeFromJson(item)
      if eRes.issue.isSome: retVal (zeroCp, eRes.issue)
      transitEnvs.add(eRes.env)
    for item in node["completedAttempts"].items:
      let aidRes = activationIdFromJson(item)
      if aidRes.issue.isSome: retVal (zeroCp, aidRes.issue)
      compAtts.add(aidRes.id)
    for item in node["unknownEffects"].items:
      let uRes = externalEffectOutcomeFromJson(item)
      if uRes.issue.isSome: retVal (zeroCp, uRes.issue)
      unkEffects.add(uRes.effect)

  let metaVal = if node.hasKey("meta"): canonicalJson(node["meta"]) else: newJNull()
  result = (Checkpoint(
    schemaVersion: ver, runId: RunId(node["runId"].getStr()), graphId: node["graphId"].getStr(),
    graphHash: gHash, step: stepVal, nextSeq: nextSeqVal, state: canonicalJson(node["state"]),
    readyNodes: ready, completedNodes: completed, channelStates: chStates,
    activations: acts, inTransitEnvelopes: transitEnvs, completedAttempts: compAtts,
    unknownEffects: unkEffects, status: statusOpt.get(), meta: metaVal
  ), none(ValidationIssue))

proc checkpointFromJsonStrict*(node: JsonNode,
                               expectedVersion: string): tuple[checkpoint: Checkpoint, issue: Option[ValidationIssue]] =
  ## Décode un Checkpoint en exigeant exactement expectedVersion (C-VER-1.2, AC4.3).
  var zeroCp = Checkpoint()
  let verIssue = checkStrictSchemaVersion(node, expectedVersion)
  if verIssue.isSome:
    retVal (zeroCp, verIssue)
  result = checkpointFromJson(node)
