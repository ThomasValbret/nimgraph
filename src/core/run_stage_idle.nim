## Super-étape sans nœud prêt : livraison et détection d'interblocage (D6, C7, C4.1).
import std/[json, options]
import ./[ids, types, trace, resume, joins]
import ./[runtime_types, runtime_support, run_state, run_events, run_deliver]

proc idleStep*(rl: RunLoop): StageCtl =
  ## Livre les enveloppes en attente quand aucun nœud n'est prêt et détecte l'interblocage (D6, C7).
  if not hasPendingWork(rl):
    return scBreak
  if not addTrace(rl, step, teStepStart, NodeId(""), %*{"readyCount": 0}):
    return scBreak
  let beforeSnap = if not router.snapshot.isNil: toCanonicalJsonString(router.snapshot()) else: ""
  let beforeJoin = toCanonicalJsonString(joinCoordinatorToJson(joinCoord))
  let curStepForEvent = step
  if not deliverAndAdvance(rl, step):
    return scBreak
  let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
  let afterSnap = toCanonicalJsonString(rSnap)
  let afterJoin = toCanonicalJsonString(joinCoordinatorToJson(joinCoord))
  if readyNodes.len == 0 and hasPendingWork(rl) and (not hasAnyWaitQueue(rSnap)) and
     beforeSnap == afterSnap and beforeJoin == afterJoin:
    if hasCompletedEndNode(g, completedNodes):
      let cpDone = buildStepCheckpoint(
        g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
        currentState, readyNodes, completedNodes, pendingInbox, rSnap,
        @[], completedAttempts, unknownEffects, rsCompleted,
        meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
      )
      lastCp = some(cpDone)
      if not emitStreamKind(rl, curStepForEvent, sekStepEnd, NodeId(""), "completed", %*{"step": curStepForEvent}):
        return scBreak
      return scBreak
    let dErr = makeError(ekChannel, "errDeadlockUnresolvedJoin",
      "Execution stalled with unresolved join or pending barrier", step = curStepForEvent)
    discard addTrace(rl, curStepForEvent, teError, NodeId(""), runtimeErrorToJson(dErr))
    discard emitAndRecordInfo(rl, curStepForEvent, InfoEvent(
      kind: "error",
      text: dErr.message,
      meta: runtimeErrorToJson(dErr)
    ))
    runErr = some(dErr)
    finalStatus = rsFailed
    return scBreak
  let cpStatus = if readyNodes.len > 0 or hasPendingWork(rl): rsRunning else: rsCompleted
  let cp = buildStepCheckpoint(
    g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
    currentState, readyNodes, completedNodes, pendingInbox, rSnap,
    @[], completedAttempts, unknownEffects, cpStatus,
    meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
  )
  lastCp = some(cp)
  if cfg.checkpointInterval > 0 and (step mod cfg.checkpointInterval == 0):
    if not addTrace(rl, step, teCheckpoint, NodeId(""), %*{"step": step}):
      return scBreak
  if not emitStreamKind(rl, curStepForEvent, sekStepEnd, NodeId(""), "completed", %*{"step": curStepForEvent}):
    return scBreak
  return scContinue
