## Moteur d'exécution par barrière de super-étape et rejeu déterministe (D1, D2, D6, I7, R2, R28, R29, R35, SPEC 5.4).
import std/[json, options, algorithm, locks]
import ./[ids, types, delta, state, graph, validate, trace, checkpoint, payload, lease, resume, accounting, events, joins, human]

export types, delta, state, graph, validate, trace, checkpoint, payload, lease, resume, accounting, events, joins, human

import ./[runtime_types, runtime_exec, direct_router, runtime_support, replay]
import ./[run_state, run_events, run_deliver, run_stage_idle, run_stage_prep, run_stage_outcomes, run_stage_commit]
export runtime_types, runtime_exec, direct_router, replay

proc runGraph*(g: GraphDef, registry: NodeRegistry,
               cfg: RunConfig = RunConfig()): RunResult =
  ## Exécute un GraphDef par super-étapes déterministes avec barrière de commit (D1, D2, D6, R29, R35).
  var failed = none(RunResult)
  let rl = newRunLoop(g, registry, cfg, failed)
  if failed.isSome:
    result = failed.get()
    return
  defer: deinitLock(rl.guards.lock)
  startRun(rl)
  while not streamFailed and not j03Aborted and (readyNodes.len > 0 or hasPendingWork(rl)) and step < g.maxSteps:
    var activeReady: seq[NodeId] = @[]
    for nid in readyNodes:
      if not joinCoord.isNodeCancelled(nid):
        activeReady.add(nid)
    readyNodes = activeReady
    sort(readyNodes)
    lockedSetStep(guards, step)
    if readyNodes.len == 0:
      if idleStep(rl) == scBreak:
        break
      continue
    let sc = StepCtx()
    if prepStep(rl, sc) == scBreak:
      break
    if outcomesStep(rl, sc) == scBreak:
      break
    if commitStep(rl, sc) == scBreak:
      break
  if interruptedOnce and not streamFailed:
    finalStatus = rsRunning
  elif not streamFailed and not j03Aborted and finalStatus == rsCompleted and
       (readyNodes.len > 0 or hasPendingWork(rl)) and step >= g.maxSteps:
    let tErr = makeError(ekTimeout, "errMaxStepsExceeded",
      "Execution exceeded maxSteps=" & $g.maxSteps, step = step)
    if addTrace(rl, step, teError, NodeId(""), runtimeErrorToJson(tErr)):
      runErr = some(tErr)
      finalStatus = rsFailed

  if not streamFailed and finalStatus == rsFailed and (lastCp.isNone or lastCp.get().status != rsFailed):
    let rSnap = if not router.snapshot.isNil: router.snapshot() else: newJNull()
    lastCp = some(buildStepCheckpoint(
      g, runId, step, max(guards.nextSeq, guards.nextStreamSeq),
      currentState, readyNodes, completedNodes, pendingInbox, rSnap,
      @[], completedAttempts, unknownEffects, rsFailed,
      meta = buildCheckpointMeta(joinCoord, activeSubgraphCheckpoints, humanWaitStarted, humanResolved)
    ))

  let finalStateJson = stateToJson(currentState)
  if not streamFailed:
    discard addTrace(rl, step, teRunEnd, NodeId(""), %*{"status": $finalStatus},
      %*{"graphId": g.id, "status": $finalStatus}, $finalStatus)

  sort(traceRecords, proc(a, b: TraceRecord): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.seq, b.seq)
  )
  sort(allInfo, proc(a, b: InfoEvent): int = cmp(a.seq, b.seq))

  let traceFile = TraceFile(
    schemaVersion: CurrentSchemaVersion,
    runId: runId,
    graphId: g.id,
    graphHash: computeGraphHash(g),
    initialState: initialStateJson,
    finalState: finalStateJson,
    records: traceRecords,
    infoEvents: allInfo,
    status: finalStatus,
    error: runErr,
    meta: newJNull()
  )

  result = RunResult(
    status: finalStatus,
    finalState: currentState,
    trace: traceFile,
    lastCheckpoint: lastCp,
    error: runErr
  )
