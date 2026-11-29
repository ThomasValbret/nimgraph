## Exécution du lot et traitement déterministe des issues de nœud (C2.3, C6, C7, R12, R35).
import std/[json, options, algorithm, locks]
import ./[ids, types, state, graph, trace, checkpoint, payload, lease, resume, joins]
import ./[runtime_types, run_state, run_events]

proc outcomesStep*(rl: RunLoop, sc: StepCtx): StageCtl =
  ## Exécute le lot, vide les infos live et trie les issues par NodeId (R12, R35).
  # Remet à zéro la boîte de réception consommée pour ce step
  pendingInbox = @[]
  let liveStartIdx = guards.liveInfo.len
  outcomes = exec.runBatch(tasks)

  # Flush des événements live capturés durant le lot
  var liveBatch: seq[InfoEvent] = @[]
  acquire(guards.lock)
  try:
    if guards.liveInfo.len > liveStartIdx:
      for i in liveStartIdx ..< guards.liveInfo.len:
        liveBatch.add(guards.liveInfo[i])
  finally:
    release(guards.lock)
  for lev in liveBatch:
    if not emitStreamKind(rl, step, sekInfo, lev.nodeId, lev.kind, infoEventToJson(lev)):
      stepFailed = true
      break
    allInfo.add(lev)
    traceRecords.add(TraceRecord(
      seq: lev.seq,
      step: step,
      timestampMs: lev.timestampMs,
      kind: teInfo,
      nodeId: lev.nodeId,
      details: infoEventToJson(lev)
    ))
  if stepFailed:
    for j in 0 ..< acquiredLeases.len:
      if acquiredLeases[j].isSome:
        discard verifyAndReleaseLease(effLeaseStore, acquiredLeases[j].get(), lockedNowMs(guards))
        acquiredLeases[j] = none(Lease)
    return scBreak

  # Traitement déterministe par ordre croissant de NodeId (R12, R35)

  for i in 0 ..< readyNodes.len:
    let nid = readyNodes[i]
    let nOpt = g.findNode(nid)
    if nOpt.isNone:
      let nErr = makeError(ekValidation, "errUnknownNode",
        "Ready node '" & $nid & "' does not exist in graph", nid, step)
      discard addTrace(rl, step, teError, nid, runtimeErrorToJson(nErr))
      runErr = some(nErr)
      finalStatus = rsFailed
      stepFailed = true
      break
    let nodeDef = nOpt.get()
    let aid = stepAids[i]
    var outcome = outcomes[i]
    var leaseEpoch = 0'i64

    if i < acquiredLeases.len and acquiredLeases[i].isSome:
      leaseEpoch = acquiredLeases[i].get().epoch
      var releaseLease = acquiredLeases[i].get()
      if effStaleEpoch > 0'i64:
        releaseLease.epoch = effStaleEpoch
      let leaseRelErr = verifyAndReleaseLease(effLeaseStore, releaseLease, lockedNowMs(guards))
      acquiredLeases[i] = none(Lease)
      if leaseRelErr.isSome:
        # C2.3, C2.4, C2.5 : rejeter le résultat périmé sans muter l'état ni publier d'enveloppe
        outcome = NodeOutcome(err: leaseRelErr)

    let latePubErr = joinCoord.checkLatePublication(nid, step)
    if latePubErr.isSome:
      let lpErr = latePubErr.get()
      if not addTrace(rl, step, teNodeFinish, nid, newJNull(), canonicalJson(%*{
        "activationId": activationIdToJson(aid),
        "attempt": int64(aid.attempt),
        "branch": aid.branch,
        "epoch": leaseEpoch,
        "verdict": "rejected"
      }), "rejected"):
        stepFailed = true
        break
      if not addTrace(rl, step, teError, nid, runtimeErrorToJson(lpErr),
                      runtimeErrorToJson(lpErr), "rejected"):
        stepFailed = true
        break
      if not emitAndRecordInfo(rl, step, InfoEvent(
        nodeId: nid,
        interlocutorId: nodeDef.interlocutorId,
        kind: "error",
        text: lpErr.message,
        meta: runtimeErrorToJson(lpErr)
      )):
        stepFailed = true
        break
      continue

    if outcome.subgraphCheckpoint.isSome:
      activeSubgraphCheckpoints[$nid] = cloneJson(outcome.subgraphCheckpoint.get())
    elif outcome.err.isNone and not outcome.subgraphInterrupted:
      if not activeSubgraphCheckpoints.isNil and activeSubgraphCheckpoints.hasKey($nid):
        activeSubgraphCheckpoints.delete($nid)

    let verdictStr = if outcome.subgraphInterrupted: "interrupted"
                     elif outcome.unknownEffects.len > 0: "unknown"
                     elif outcome.err.isSome: "failed"
                     else: "ok"
    if not addTrace(rl, step, teNodeFinish, nid, newJNull(), canonicalJson(%*{
      "activationId": activationIdToJson(aid),
      "attempt": int64(aid.attempt),
      "branch": aid.branch,
      "epoch": leaseEpoch,
      "verdict": verdictStr
    }), verdictStr):
      stepFailed = true
      break

    for ev in outcome.info:
      var fixedEv = ev
      if fixedEv.nodeId.isEmpty():
        fixedEv.nodeId = nid
      if fixedEv.interlocutorId.isEmpty():
        fixedEv.interlocutorId = nodeDef.interlocutorId
      if not emitAndRecordInfo(rl, step, fixedEv):
        stepFailed = true
        break
    if stepFailed:
      break

    if outcome.subgraphInterrupted:
      anySubgraphInterrupted = true
      continue

    if outcome.unknownEffects.len > 0:
      for eff in outcome.unknownEffects:
        var fixedEff = eff
        if fixedEff.activationId.nodeId.isEmpty():
          fixedEff.activationId = aid
        if fixedEff.epoch <= 0'i64:
          fixedEff.epoch = leaseEpoch
        unknownEffects.add(fixedEff)
      stepActivations.add(ActivationCheckpoint(
        activationId: aid,
        epoch: leaseEpoch,
        state: askUnknown,
        lease: none(Lease),
        stagedOutcome: none(StagedNodeOutcome)
      ))
      if outcome.err.isNone:
        outcome.err = some(makeUnknownEffectError(unknownEffects[^1], step))

    if outcome.err.isSome:
      var nErr = outcome.err.get()
      if nErr.nodeId.isEmpty():
        nErr.nodeId = nid
      nErr.step = step
      if nErr.kind == ekChannel and nErr.code != "errUndeclaredRouteTarget":
        runErr = some(nErr)
        finalStatus = rsFailed
        streamFailed = true
        stepFailed = true
        break
      if nodeDef.category == ncLlm:
        if not emitStreamKind(rl, step, sekLlmCall, nid, verdictStr, canonicalJson(%*{
          "attemptId": activationIdToJson(aid),
          "roleId": nodeDef.roleId,
          "status": verdictStr
        })):
          stepFailed = true
          break
      if not addTrace(rl, step, teError, nid, runtimeErrorToJson(nErr)):
        stepFailed = true
        break
      if not emitAndRecordInfo(rl, step, InfoEvent(
        nodeId: nid,
        interlocutorId: nodeDef.interlocutorId,
        kind: "error",
        text: nErr.message,
        meta: runtimeErrorToJson(nErr)
      )):
        stepFailed = true
        break
      let errEdges = g.errorEdgesFrom(nid)
      if errEdges.len == 0:
        let bfRes = joinCoord.onBranchNodeFailure(nid, step, nErr)
        if not emitJoinResolution(rl, step, bfRes.resolution, failOnFailedMerge = false):
          stepFailed = true
          break
        if bfRes.handled and bfRes.resolution.failedMerges.len == 0:
          continue
        for fm in bfRes.resolution.failedMerges:
          discard addTrace(rl, step, teError, fm.nodeId, runtimeErrorToJson(fm.error))
          discard emitAndRecordInfo(rl, step, InfoEvent(
            nodeId: fm.nodeId,
            kind: "error",
            text: fm.error.message,
            meta: runtimeErrorToJson(fm.error)
          ))
        runErr = some(nErr)
        finalStatus = rsFailed
        stepFailed = true
        break
      var errIdx = 0
      for ee in errEdges:
        stepOutbound.add(Envelope(
          schemaVersion: CurrentSchemaVersion,
          id: "err-" & $step & "-" & $nid & "-" & $ee.id & "-" & $errIdx,
          kind: mkError,
          channelId: ee.channelId,
          fromNode: nid,
          toNode: some(ee.toNode),
          step: step,
          payload: runtimeErrorToJson(nErr),
          interlocutorId: nodeDef.interlocutorId,
          meta: newJNull()
        ))
        errIdx = errIdx + 1
    else:
      var nodeOutbound: seq[Envelope] = @[]
      var nodeContractFailed = false
      for env in outcome.outbound:
        if env.kind == mkInfo:
          let pErr = makeError(ekContract, "errInfoEnvelopeForbidden",
            "Node '" & $nid & "' emitted mkInfo on outbound channel (SPEC 5.4)", nid, step)
          discard addTrace(rl, step, teError, nid, runtimeErrorToJson(pErr))
          runErr = some(pErr)
          finalStatus = rsFailed
          stepFailed = true
          break
        var taggedEnv = env
        taggedEnv.fromNode = nid
        taggedEnv.step = step
        if taggedEnv.interlocutorId.isEmpty():
          taggedEnv.interlocutorId = nodeDef.interlocutorId
        if taggedEnv.kind != mkError:
          var contractErr = none(RuntimeError)
          if nodeDef.payloadContract.isSome:
            contractErr = validatePayloadWithContext(
              nodeDef.payloadContract.get(), taggedEnv.payload, nid, step, EdgeId(""), some(taggedEnv)
            )
          if contractErr.isNone:
            var matching: seq[EdgeDef] = @[]
            for e in g.outgoingEdges(nid):
              if e.channelId == taggedEnv.channelId and e.kind == taggedEnv.kind:
                if taggedEnv.toNode.isNone or e.toNode == taggedEnv.toNode.get():
                  matching.add(e)
            if matching.len > 0:
              sort(matching, proc(a, b: EdgeDef): int =
                result = cmp(a.toNode, b.toNode)
                if result == 0:
                  result = cmp(a.id, b.id)
              )
              contractErr = validateEdgesPayload(matching, taggedEnv)
          if contractErr.isSome:
            let pErr = contractErr.get()
            if not addTrace(rl, step, teError, nid, runtimeErrorToJson(pErr)):
              stepFailed = true
              break
            if not emitAndRecordInfo(rl, step, InfoEvent(
              nodeId: nid,
              interlocutorId: nodeDef.interlocutorId,
              kind: "error",
              text: pErr.message,
              meta: runtimeErrorToJson(pErr)
            )):
              stepFailed = true
              break
            let errEdges = g.errorEdgesFrom(nid)
            if errEdges.len == 0:
              let bfRes = joinCoord.onBranchNodeFailure(nid, step, pErr)
              if not emitJoinResolution(rl, step, bfRes.resolution, failOnFailedMerge = false):
                stepFailed = true
                break
              if bfRes.handled and bfRes.resolution.failedMerges.len == 0:
                nodeContractFailed = true
                break
              for fm in bfRes.resolution.failedMerges:
                discard addTrace(rl, step, teError, fm.nodeId, runtimeErrorToJson(fm.error))
              runErr = some(pErr)
              finalStatus = rsFailed
              stepFailed = true
              break
            var errIdx = 0
            for ee in errEdges:
              stepOutbound.add(Envelope(
                schemaVersion: CurrentSchemaVersion,
                id: "err-" & $step & "-" & $nid & "-" & $ee.id & "-" & $errIdx,
                kind: mkError,
                channelId: ee.channelId,
                fromNode: nid,
                toNode: some(ee.toNode),
                step: step,
                payload: runtimeErrorToJson(pErr),
                interlocutorId: nodeDef.interlocutorId,
                meta: newJNull()
              ))
              errIdx = errIdx + 1
            nodeContractFailed = true
            break
        nodeOutbound.add(taggedEnv)
      if stepFailed:
        break
      if not nodeContractFailed:
        var nodeDeltas: seq[Delta] = @[]
        for dIdx, d in outcome.deltas:
          var tagged = d
          tagged.sourceNode = nid
          tagged.seqInNode = dIdx
          tagged.step = step
          nodeDeltas.add(tagged)
          stepDeltas.add(tagged)
        for te in nodeOutbound:
          stepOutbound.add(te)
        stepCompletedAttempts.add(aid)
        stepActivations.add(ActivationCheckpoint(
          activationId: aid,
          epoch: leaseEpoch,
          state: askCompleted,
          lease: none(Lease),
          stagedOutcome: some(StagedNodeOutcome(
            deltas: nodeDeltas,
            outbound: nodeOutbound,
            info: @[]
          ))
        ))
  result = scNext
