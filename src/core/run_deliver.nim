## Livraison inter-super-étape, reprise J03 et détection de travail en attente (D1, C4, J03, R35).
import std/[json, options, algorithm]
import ./[ids, types, graph, trace, checkpoint, resume, joins]
import ./[runtime_types, run_state, run_events]

proc deliverAndAdvance*(rl: RunLoop, stepVal: int): bool =
  ## Livre les enveloppes, applique les jointures et prépare le step suivant (D1, C7, R35).
  let beforeSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
  let deliv = router.deliver(stepVal)
  if deliv.error.isSome:
    let dErr = deliv.error.get()
    let errEdges = if not dErr.nodeId.isEmpty(): g.errorEdgesFrom(dErr.nodeId) else: @[]
    if errEdges.len == 0:
      discard addTrace(rl, stepVal, teError, dErr.nodeId, runtimeErrorToJson(dErr))
      discard emitAndRecordInfo(rl, stepVal, InfoEvent(
        nodeId: dErr.nodeId,
        kind: "error",
        text: dErr.message,
        meta: runtimeErrorToJson(dErr)
      ))
      runErr = some(dErr)
      finalStatus = rsFailed
      result = false
      return
    if not addTrace(rl, stepVal, teError, dErr.nodeId, runtimeErrorToJson(dErr)):
      result = false
      return
    var errIdx = 0
    for ee in errEdges:
      let errEnv = Envelope(
        schemaVersion: CurrentSchemaVersion,
        id: "deliv-err-" & $stepVal & "-" & $dErr.nodeId & "-" & $ee.id & "-" & $errIdx,
        kind: mkError,
        channelId: ee.channelId,
        fromNode: dErr.nodeId,
        toNode: some(ee.toNode),
        step: stepVal,
        payload: runtimeErrorToJson(dErr),
        meta: newJNull()
      )
      let adm = router.admit(errEnv)
      if not adm.ok:
        runErr = adm.error
        finalStatus = rsFailed
        result = false
        return
      if not addTrace(rl, stepVal, teEnvelopeSent, dErr.nodeId, envelopeToJson(errEnv)):
        result = false
        return
      errIdx = errIdx + 1
    pendingInbox = @[]
    readyNodes = @[]
    step = step + 1
    result = true
    return
  let afterSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
  if not emitBarrierUpdates(rl, stepVal, beforeSnap, afterSnap):
    result = false
    return
  let joinStep = joinCoord.onDeliveries(deliv.deliveries, stepVal)
  let afterRes = joinCoord.resolveAfterStep(stepVal)
  if not emitJoinResolution(rl, stepVal, joinStep.resolution, failOnFailedMerge = true):
    if not streamFailed and joinStep.resolution.failedMerges.len > 0:
      runErr = some(joinStep.resolution.failedMerges[0].error)
      finalStatus = rsFailed
    result = false
    return
  if not emitJoinResolution(rl, stepVal, afterRes, failOnFailedMerge = true):
    if not streamFailed and afterRes.failedMerges.len > 0:
      runErr = some(afterRes.failedMerges[0].error)
      finalStatus = rsFailed
    result = false
    return
  var deliveriesToDispatch = joinStep.filteredDeliveries
  for rm in afterRes.readyMerges:
    var found = false
    for item in deliveriesToDispatch:
      if item.nodeId == rm.nodeId:
        found = true
        break
    if not found:
      deliveriesToDispatch.add((nodeId: rm.nodeId, envelopes: rm.envelopes))
  var nextReady: seq[NodeId] = @[]
  for item in deliveriesToDispatch:
    if item.envelopes.len > 0:
      if g.findNode(item.nodeId).isNone:
        let dErr = makeError(ekChannel, "errUnknownDeliveryNode",
          "Channel router delivered to unknown node '" & $item.nodeId & "'", item.nodeId, stepVal)
        discard addTrace(rl, stepVal, teError, item.nodeId, runtimeErrorToJson(dErr))
        runErr = some(dErr)
        finalStatus = rsFailed
        result = false
        return
      if not (item.nodeId in nextReady):
        nextReady.add(item.nodeId)
      for e in item.envelopes:
        if not addTrace(rl, stepVal, teEnvelopeDelivered, item.nodeId, envelopeToJson(e)):
          result = false
          return
  sort(nextReady)
  pendingInbox = deliveriesToDispatch
  readyNodes = nextReady
  step = step + 1
  result = true

proc startRun*(rl: RunLoop) =
  ## Trace le démarrage, rejoue les effets inconnus J03 et livre les enveloppes en attente à la reprise (C4, J03).
  if addTrace(rl, startStep, teRunStart, NodeId(""), %*{"runId": $runId, "graphId": g.id}):
    if cfg.resumeFrom.isSome:
      let cp = cfg.resumeFrom.get()
      let hasRouterPending = not router.hasPending.isNil and router.hasPending()
      if isTerminalCheckpoint(cp) and not hasRouterPending:
        lastCp = some(cp)
        if cp.status == rsFailed:
          let tErr = makeError(ekContract, "errResumeTerminalFailedCheckpoint",
            "Cannot resume terminal failed checkpoint", step = cp.step)
          discard addTrace(rl, startStep, teError, NodeId(""), runtimeErrorToJson(tErr))
          runErr = some(tErr)
          finalStatus = rsFailed
        else:
          finalStatus = rsCompleted
        j03Aborted = true
      else:
        let unkList = findUnknownEffects(cp)
        if unkList.len > 0:
          var routedAnyErr = false
          for eff in unkList:
            let uErr = makeUnknownEffectError(eff, startStep)
            if not addTrace(rl, startStep, teError, eff.activationId.nodeId, runtimeErrorToJson(uErr)):
              j03Aborted = true
              break
            if not emitAndRecordInfo(rl, startStep, InfoEvent(
              nodeId: eff.activationId.nodeId,
              kind: "error",
              text: uErr.message,
              meta: runtimeErrorToJson(uErr)
            )):
              j03Aborted = true
              break
            let errEdges = g.errorEdgesFrom(eff.activationId.nodeId)
            if errEdges.len == 0:
              runErr = some(uErr)
              finalStatus = rsFailed
              j03Aborted = true
              break
            var errIdx = 0
            for ee in errEdges:
              let errEnv = Envelope(
                schemaVersion: CurrentSchemaVersion,
                id: "j03-err-" & $startStep & "-" & $eff.activationId.nodeId & "-" & $ee.id & "-" & $errIdx,
                kind: mkError,
                channelId: ee.channelId,
                fromNode: eff.activationId.nodeId,
                toNode: some(ee.toNode),
                step: startStep,
                payload: runtimeErrorToJson(uErr),
                meta: newJNull()
              )
              let adm = router.admit(errEnv)
              if not adm.ok:
                runErr = adm.error
                finalStatus = rsFailed
                j03Aborted = true
                break
              if not addTrace(rl, startStep, teEnvelopeSent, eff.activationId.nodeId, envelopeToJson(errEnv)):
                j03Aborted = true
                break
              errIdx = errIdx + 1
            if j03Aborted:
              break
            var filteredReady: seq[NodeId] = @[]
            for rn in readyNodes:
              if rn != eff.activationId.nodeId:
                filteredReady.add(rn)
            readyNodes = filteredReady
            routedAnyErr = true
          if not j03Aborted and not streamFailed and routedAnyErr and readyNodes.len == 0 and
             not router.hasPending.isNil and router.hasPending():
            if not deliverAndAdvance(rl, startStep):
              j03Aborted = true
        if not j03Aborted and not streamFailed and readyNodes.len == 0 and
           not router.hasPending.isNil and router.hasPending():
          if not deliverAndAdvance(rl, step):
            j03Aborted = true

proc hasPendingWork*(rl: RunLoop): bool =
  ## Indique si le routeur ou une jointure a encore du travail en attente (C7).
  result = (not router.hasPending.isNil and router.hasPending()) or joinCoord.hasUnresolvedJoin()
