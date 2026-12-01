## Préparation d'une super-étape : portes humaines, baux et tâches de nœud (C2, C5, C9, R35).
import std/[json, options]
import ./[ids, types, state, graph, trace, lease, resume, human]
import ./[runtime_types, runtime_support, run_state, run_events]

proc prepStep*(rl: RunLoop, sc: StepCtx): StageCtl =
  ## Prépare les tâches du step : pré-passe humaine, réservation, bail (C2.1, C5, C9).
  if not addTrace(rl, step, teStepStart, NodeId(""), %*{"readyCount": readyNodes.len}):
    return scBreak
  stepNodes = readyNodes
  stepInbox = pendingInbox

  # C9 / SI-35 : pré-passe des portes humaines (attente, échéance, stale) avant exécution du step
  var humanHalt = false
  for hnid in readyNodes:
    let hOpt = g.findNode(hnid)
    if hOpt.isNone or hOpt.get().category != ncHuman:
      continue
    let already = humanResolved.hasKey($hnid)
    var waitStart = none(int64)
    if humanWaitStarted.hasKey($hnid) and humanWaitStarted[$hnid].kind == JInt:
      waitStart = some(humanWaitStarted[$hnid].getBiggestInt())
    let dec = evaluateHumanGate(g, hOpt.get(), runId, step, cfg.humanPort,
      lockedClock, waitStart, already)
    if dec.waitStartedMs.isSome:
      humanWaitStarted[$hnid] = %dec.waitStartedMs.get()
    if dec.state == hgsReady:
      humanResolved[$hnid] = canonicalJson(%*{
        "step": step, "reason": dec.reason, "timedOut": dec.timedOut
      })
      if humanWaitStarted.hasKey($hnid):
        humanWaitStarted.delete($hnid)
      if dec.confirmed:
        if not emitAndRecordInfo(rl, step, InfoEvent(
          nodeId: hnid, interlocutorId: hOpt.get().interlocutorId, kind: "human_confirm",
          text: "human confirmation approved for node '" & $hnid & "'",
          meta: canonicalJson(%*{"approved": true}))):
          humanHalt = true
          break
      if dec.timedOut:
        discard emitAndRecordInfo(rl, step, InfoEvent(
          nodeId: hnid, interlocutorId: hOpt.get().interlocutorId, kind: "human_timeout",
          text: "human gate timed out with default payload on node '" & $hnid & "'",
          meta: canonicalJson(%*{"reason": "human_timeout", "onTimeout": "default"})))
      humanOutcomes.add((nodeId: hnid, outcome: buildHumanOutcome(
        g, hOpt.get(), step, dec.payload, dec.reason, dec.timedOut)))
      continue
    if dec.state == hgsStale:
      discard addTrace(rl, step, teError, hnid, runtimeErrorToJson(dec.error.get()))
      discard emitAndRecordInfo(rl, step, InfoEvent(
        nodeId: hnid, kind: "error", text: dec.error.get().message,
        meta: runtimeErrorToJson(dec.error.get())))
      # Entrée tardive : événement tracé, aucun effet sur l'état (SI-35 AC35.4)
      continue
    if dec.error.isSome:
      discard addTrace(rl, step, teError, hnid, runtimeErrorToJson(dec.error.get()))
      discard emitAndRecordInfo(rl, step, InfoEvent(
        nodeId: hnid, kind: "error", text: dec.error.get().message,
        meta: runtimeErrorToJson(dec.error.get())))
      runErr = dec.error
    else:
      discard emitAndRecordInfo(rl, step, InfoEvent(
        nodeId: hnid, interlocutorId: hOpt.get().interlocutorId, kind: "human_waiting",
        text: "waiting for external input on human node '" & $hnid & "'",
        meta: canonicalJson(%*{
          "runId": $runId, "nodeId": $hnid,
          "waitStartedMs": if dec.waitStartedMs.isSome: %dec.waitStartedMs.get() else: newJNull()
        })))
    if dec.state == hgsDenied:
      finalStatus = rsFailed
    elif dec.timedOut and dec.error.isSome and dec.error.get().kind == ekTimeout:
      # SI-35 onTimeout=fail
      humanResolved[$hnid] = canonicalJson(%*{
        "step": step, "reason": "human_timeout", "timedOut": true, "onTimeout": "fail"
      })
      finalStatus = rsFailed
    else:
      finalStatus = rsWaiting
      let hSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
      lastCp = some(buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, readyNodes, completedNodes, pendingInbox, hSnap,
        @[], completedAttempts, unknownEffects, rsWaiting,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)))
      discard addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step, "point": "human_waiting"})
    humanHalt = true
    break
  if humanHalt:
    return scBreak

  var hasNonStartWork = step > 0
  if not hasNonStartWork:
    for nid in readyNodes:
      let nOpt = g.findNode(nid)
      if nOpt.isSome and nOpt.get().category != ncStart:
        hasNonStartWork = true
        break
  canInterrupt = (not interruptedOnce) and hasNonStartWork


  for nid in readyNodes:
    let nOpt = g.findNode(nid)
    if nOpt.isNone:
      let nErr = makeError(ekValidation, "errUnknownNode",
        "Ready node '" & $nid & "' does not exist in graph", nid, step)
      discard addTrace(rl, step, teError, nid, runtimeErrorToJson(nErr))
      runErr = some(nErr)
      finalStatus = rsFailed
      stepFailed = true
      break
    let nodeDef = cloneNodeDef(nOpt.get())
    var runner: NodeRunner
    for entry in resolvedRunners:
      if entry.nodeId == nid:
        runner = entry.runner
        break
    let aid = ActivationId(
      runId: runId,
      nodeId: nid,
      branch: "step-" & $step,
      attempt: cfg.activationAttempt
    )
    stepAids.add(aid)

    let stagedOpt = findResumedStagedOutcome(cfg.resumeFrom, nid, aid)
    if stagedOpt.isSome:
      let aidJson = canonicalJson(%*{
        "activationId": activationIdToJson(aid),
        "attempt": int64(aid.attempt),
        "branch": aid.branch,
        "epoch": 0'i64,
        "reused": true
      })
      if not addTrace(rl, step, teNodeStart, nid, newJNull(), aidJson, "started"):
        stepFailed = true
        break
      acquiredLeases.add(none(Lease))
      skippedReused.add(true)
      tasks.add(makeStagedOutcomeTask(stagedOpt.get()))
      continue

    if nodeDef.category == ncHuman:
      # C9 : issue préparée par la pré-passe, sans bail ni comptabilité (aucun effet externe)
      if not addTrace(rl, step, teNodeStart, nid, newJNull(), canonicalJson(%*{
        "activationId": activationIdToJson(aid),
        "attempt": int64(aid.attempt),
        "branch": aid.branch,
        "epoch": 0'i64
      }), "started"):
        stepFailed = true
        break
      skippedReused.add(false)
      acquiredLeases.add(none(Lease))
      var humanOut = NodeOutcome()
      for ho in humanOutcomes:
        if ho.nodeId == nid:
          humanOut = ho.outcome
          break
      tasks.add(makePrebuiltTask(humanOut))
      continue

    skippedReused.add(false)
    let nodeSnap = snapshotState(currentState)
    let nodeInbox = findInboxFor(pendingInbox, nid)
    let nodeRng = deriveNodeRng(guards.rng, step, nid)
    let subCkptOpt =
      if not activeSubgraphCheckpoints.isNil and activeSubgraphCheckpoints.kind == JObject and
         activeSubgraphCheckpoints.hasKey($nid):
        some(cloneJson(activeSubgraphCheckpoints[$nid]))
      else:
        none(JsonNode)
    var ctx = NodeContext(
      runId: runId,
      step: step,
      node: nodeDef,
      stateSnapshot: nodeSnap,
      inbox: nodeInbox,
      rng: nodeRng,
      clock: lockedClock,
      emitInfo: lockedEmitInfo,
      activationId: aid,
      accountingScope: effScope,
      accounting: effAccounting,
      preReservedMicroUsd: 0'i64,
      emitStream: lockedEmitStream,
      resumeSubgraphCheckpoint: subCkptOpt,
      interruptAt: cfg.interruptAt,
      injectFault: cfg.injectFault
    )

    var reservedAttempt0 = false
    if hasAccounting and nodeDef.category == ncLlm:
      let estMicro = if not cfg.estimateMicroUsd.isNil: cfg.estimateMicroUsd(ctx) else: 1000'i64
      let resErr = effAccounting.reserve(aid, effScope, estMicro)
      if resErr.isSome:
        let bErr = resErr.get()
        if bErr.kind == ekChannel:
          runErr = some(bErr)
          finalStatus = rsFailed
          streamFailed = true
          stepFailed = true
          break
        if not addTrace(rl, step, teNodeStart, nid, newJNull(), canonicalJson(%*{
          "activationId": activationIdToJson(aid),
          "attempt": int64(aid.attempt),
          "branch": aid.branch
        }), "started"):
          stepFailed = true
          break
        acquiredLeases.add(none(Lease))
        tasks.add(makeLeaseDeniedTask(bErr))
        continue
      reservedAttempt0 = true
      ctx.preReservedMicroUsd = estMicro

    if nodeDef.category in {ncStart, ncEnd}:
      if not addTrace(rl, step, teNodeStart, nid, newJNull(), canonicalJson(%*{
        "activationId": activationIdToJson(aid),
        "attempt": int64(aid.attempt),
        "branch": aid.branch,
        "epoch": 0'i64
      }), "started"):
        if reservedAttempt0:
          discard effAccounting.releaseBeforeSend(aid, effScope)
        stepFailed = true
        break
      acquiredLeases.add(none(Lease))
      tasks.add(makeNodeTask(runner, ctx))
      continue

    let leaseRes = if cfg.injectFault == "lease_refused" and nodeDef.category == ncLlm:
                     (ok: false, lease: Lease(),
                      err: some(makeError(ekContract, "errLeaseRefused", "Simulated lease refusal", nid, step)))
                   else:
                     acquireActivationLease(effLeaseStore, aid, lockedNowMs(guards), effLeaseTtlMs)
    let leaseEpoch = if leaseRes.ok: leaseRes.lease.epoch else: 0'i64
    if not addTrace(rl, step, teNodeStart, nid, newJNull(), canonicalJson(%*{
      "activationId": activationIdToJson(aid),
      "attempt": int64(aid.attempt),
      "branch": aid.branch,
      "epoch": leaseEpoch
    }), "started"):
      if leaseRes.ok:
        discard verifyAndReleaseLease(effLeaseStore, leaseRes.lease, lockedNowMs(guards))
      if reservedAttempt0:
        discard effAccounting.releaseBeforeSend(aid, effScope)
      stepFailed = true
      break

    if not leaseRes.ok:
      if reservedAttempt0:
        let relErr = effAccounting.releaseBeforeSend(aid, effScope)
        if relErr.isSome and relErr.get().kind == ekChannel:
          runErr = relErr
          finalStatus = rsFailed
          streamFailed = true
          stepFailed = true
          break
      let lErr = if leaseRes.err.isSome: leaseRes.err.get()
                 else: makeError(ekContract, "errLeaseRefused", "Activation lease refused", nid, step)
      acquiredLeases.add(none(Lease))
      tasks.add(makeLeaseDeniedTask(lErr))
    else:
      acquiredLeases.add(some(leaseRes.lease))
      tasks.add(makeNodeTask(runner, ctx))

  if stepFailed:
    for j in 0 ..< acquiredLeases.len:
      if acquiredLeases[j].isSome:
        discard verifyAndReleaseLease(effLeaseStore, acquiredLeases[j].get(), lockedNowMs(guards))
        acquiredLeases[j] = none(Lease)
    return scBreak
  result = scNext
