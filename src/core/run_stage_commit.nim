## Barrière de commit, admission des enveloppes, livraison et checkpoint de fin de step (D2, R7-R10, C4.1).
import std/[json, options, algorithm]
import ./[ids, types, delta, state, graph, trace, checkpoint, lease, resume]
import ./[runtime_types, runtime_support, run_state, run_events, run_deliver]

proc commitStep*(rl: RunLoop, sc: StepCtx): StageCtl =
  ## Commit atomique des deltas, admission, livraison et checkpoint de fin de step (D2, R7-R10, C4.1).
  if stepFailed:
    for j in 0 ..< acquiredLeases.len:
      if acquiredLeases[j].isSome:
        discard verifyAndReleaseLease(effLeaseStore, acquiredLeases[j].get(), lockedNowMs(guards))
        acquiredLeases[j] = none(Lease)
    pendingInbox = stepInbox
    return scBreak

  if anySubgraphInterrupted:
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    lastCp = some(buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, readyNodes, completedNodes, stepInbox, rSnap,
      stepActivations, mergeCompletedAttempts(completedAttempts, stepCompletedAttempts),
      unknownEffects, rsRunning, stagedOutbound = stepOutbound,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
    ))
    if not addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step, "point": "subgraph_interrupted"}):
      return scBreak
    interruptedOnce = true
    return scBreak

  if shouldInterruptAt(effInterruptAt, "pre_barrier", step, canInterrupt, scopedNodes = stepNodes):
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    lastCp = some(buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, readyNodes, completedNodes, pendingInbox, rSnap,
      stepActivations, mergeCompletedAttempts(completedAttempts, stepCompletedAttempts),
      unknownEffects, rsRunning, stagedOutbound = stepOutbound,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
    ))
    if not addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step, "point": "pre_barrier"}):
      return scBreak
    interruptedOnce = true
    return scBreak

  # Barrière de commit atomique des Deltas dans core/delta.nim (D2, R35)
  if stepDeltas.len > 0:
    let deltaRes = applyDeltas(currentState, stepDeltas, g.conflictPolicy)
    if not deltaRes.ok:
      let dErr = deltaRes.error.get()
      discard addTrace(rl, step, teError, dErr.nodeId, runtimeErrorToJson(dErr))
      discard emitAndRecordInfo(rl, step, InfoEvent(
        nodeId: dErr.nodeId,
        kind: "error",
        text: dErr.message,
        meta: runtimeErrorToJson(dErr)
      ))
      runErr = some(dErr)
      finalStatus = rsFailed
      return scBreak
    for c in detectResolvedConflicts(stepDeltas, currentState.declaredSlots(), g.conflictPolicy):
      var ovrArr = newJArray()
      for ov in c.overridden:
        ovrArr.add(ov.toJson())
      if not emitStreamKind(rl, step, sekConflictResolved, c.winner, "resolved", canonicalJson(%*{
        "overridden": ovrArr,
        "slotId": $c.slotId,
        "winner": $c.winner
      })):
        stepFailed = true
        break
    if stepFailed:
      return scBreak
    var sortedApplied = stepDeltas
    sort(sortedApplied, proc(a, b: Delta): int =
      result = cmp(a.sourceNode, b.sourceNode)
      if result == 0:
        result = cmp(a.seqInNode, b.seqInNode)
    )
    for d in sortedApplied:
      if not addTrace(rl, step, teDeltaApplied, d.sourceNode, deltaToJson(d)):
        stepFailed = true
        break
    if stepFailed:
      return scBreak

  completedNodes = mergeCompletedNodes(completedNodes, readyNodes)
  completedAttempts = mergeCompletedAttempts(completedAttempts, stepCompletedAttempts)
  for idx in 0 ..< stepActivations.len:
    if stepActivations[idx].stagedOutcome.isSome:
      var stOut = stepActivations[idx].stagedOutcome.get()
      stOut.deltas = @[]
      stepActivations[idx].stagedOutcome = some(stOut)

  if shouldInterruptAt(effInterruptAt, "pre_publish", step, canInterrupt, scopedNodes = stepNodes):
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    lastCp = some(buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, readyNodes, completedNodes, @[], rSnap,
      stepActivations, completedAttempts, unknownEffects, rsRunning,
      stagedOutbound = stepOutbound,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
    ))
    if not addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step, "point": "pre_publish"}):
      return scBreak
    interruptedOnce = true
    return scBreak

  # Admission des enveloppes sur les canaux (R7-R10)
  for env in stepOutbound:
    let adm = router.admit(env)
    if not adm.ok:
      let aErr = adm.error.get()
      if not addTrace(rl, step, teError, env.fromNode, runtimeErrorToJson(aErr)):
        stepFailed = true
        break
      let errEdges = if env.kind != mkError: g.errorEdgesFrom(env.fromNode) else: @[]
      if errEdges.len == 0:
        runErr = some(aErr)
        finalStatus = rsFailed
        stepFailed = true
        break
      var errIdx = 0
      for ee in errEdges:
        let errEnv = Envelope(
          schemaVersion: CurrentSchemaVersion,
          id: "admit-err-" & $step & "-" & $env.fromNode & "-" & $ee.id & "-" & $errIdx,
          kind: mkError,
          channelId: ee.channelId,
          fromNode: env.fromNode,
          toNode: some(ee.toNode),
          step: step,
          payload: runtimeErrorToJson(aErr),
          interlocutorId: env.interlocutorId,
          meta: newJNull()
        )
        let errAdm = router.admit(errEnv)
        if not errAdm.ok:
          runErr = errAdm.error
          finalStatus = rsFailed
          stepFailed = true
          break
        if not addTrace(rl, step, teEnvelopeSent, env.fromNode, envelopeToJson(errEnv)):
          stepFailed = true
          break
        errIdx = errIdx + 1
      if stepFailed:
        break
    else:
      if not addTrace(rl, step, teEnvelopeSent, env.fromNode, envelopeToJson(env)):
        stepFailed = true
        break

  if stepFailed:
    return scBreak

  if shouldInterruptAt(effInterruptAt, "post_barrier", step, canInterrupt, scopedNodes = stepNodes):
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    lastCp = some(buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, @[], completedNodes, @[], rSnap,
      @[], completedAttempts, unknownEffects, rsRunning,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
    ))
    if not addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step, "point": "post_barrier"}):
      return scBreak
    interruptedOnce = true
    return scBreak

  # Livraison pour la super-étape suivante
  let curStepForEvent = step
  if not deliverAndAdvance(rl, step):
    return scBreak

  if shouldInterruptAt(effInterruptAt, "post_publish", step, canInterrupt, scopedNodes = stepNodes):
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    lastCp = some(buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, readyNodes, completedNodes, pendingInbox, rSnap,
      @[], completedAttempts, unknownEffects, rsRunning,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
    ))
    if not addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step, "point": "post_publish"}):
      return scBreak
    interruptedOnce = true
    return scBreak

  if shouldInterruptAt(effInterruptAt, "pre_checkpoint", step, canInterrupt, scopedNodes = stepNodes):
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    lastCp = some(buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, readyNodes, completedNodes, pendingInbox, rSnap,
      @[], completedAttempts, unknownEffects, rsRunning,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
    ))
    interruptedOnce = true
    return scBreak

  # Capture de Checkpoint en fin de step (C4.1)
  let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
  let cpStatus = if readyNodes.len > 0 or hasPendingWork(rl): rsRunning else: rsCompleted
  let cp = buildStepCheckpoint(
    g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
    currentState, readyNodes, completedNodes, pendingInbox, rSnap,
    @[], completedAttempts, unknownEffects, cpStatus,
    meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
  )
  lastCp = some(cp)
  var cpTraced = false
  if cfg.checkpointInterval > 0 and (step mod cfg.checkpointInterval == 0):
    if not addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step}):
      return scBreak
    cpTraced = true
  if not emitStreamKind(rl, curStepForEvent, sekStepEnd, NodeId(""), "completed", %*{"step": curStepForEvent}):
    return scBreak
  if shouldInterruptAt(effInterruptAt, "post_checkpoint", step, canInterrupt, scopedNodes = stepNodes):
    if not cpTraced:
      if not addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step, "point": "post_checkpoint"}):
        return scBreak
    interruptedOnce = true
    return scBreak
  result = scNext
