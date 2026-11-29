## Rejeu hors-ligne d'une trace via core/delta.nim (R28, I2, D2).
import std/[json, options, algorithm]
import ./[types, delta, state, trace]
import ./[runtime_types, runtime_exec]

proc replayTrace*(trace: TraceFile, decls: seq[SlotDecl],
                  sink: EventSink = noopEventSink()): ReplayResult =
  ## Rejoue une trace hors-ligne via core/delta.nim et vérifie l'état final (R28, I2, D2, T2-P2-VER-02, T1-P2-C3-05).
  var zeroState: State
  if not isSupportedSchemaVersion(trace.schemaVersion):
    result = ReplayResult(
      ok: false,
      finalState: zeroState,
      infoEvents: @[],
      error: some(makeError(ekVersion, "errUnsupportedSchemaVersion",
        "Trace schemaVersion must be '1.0' or '1.1'"))
    )
    return

  if trace.schemaVersion == "1.0":
    if trace.status == rsWaiting:
      result = ReplayResult(
        ok: false,
        finalState: zeroState,
        infoEvents: @[],
        error: some(makeError(ekVersion, "errVersionFieldMismatch",
          "RunStatus 'waiting' requires schemaVersion '1.1' (rejected on '1.0')"))
      )
      return
    if trace.error.isSome and trace.error.get().kind == ekStale:
      result = ReplayResult(
        ok: false,
        finalState: zeroState,
        infoEvents: @[],
        error: some(makeError(ekVersion, "errVersionFieldMismatch",
          "ErrorKind 'stale' requires schemaVersion '1.1' (rejected on '1.0')"))
      )
      return
    for rec in trace.records:
      if rec.kind == teError and not rec.details.isNil and rec.details.kind == JObject and
         rec.details.hasKey("kind"):
        let dErrRes = runtimeErrorFromJson(rec.details, "1.0")
        if dErrRes.issue.isSome and dErrRes.issue.get().clause == "I2/R9":
          result = ReplayResult(
            ok: false,
            finalState: zeroState,
            infoEvents: @[],
            error: some(makeError(ekVersion, dErrRes.issue.get().code, dErrRes.issue.get().message))
          )
          return
    for stNode in [trace.initialState, trace.finalState]:
      if not stNode.isNil and stNode.kind == JObject and stNode.hasKey("schemaVersion"):
        let stIss = checkStrictSchemaVersion(stNode, "1.0")
        if stIss.isSome:
          result = ReplayResult(
            ok: false,
            finalState: zeroState,
            infoEvents: @[],
            error: some(makeError(ekVersion, stIss.get().code, stIss.get().message))
          )
          return

  let initRes = stateFromJson(trace.initialState, decls)
  if initRes.err.isSome:
    result = ReplayResult(ok: false, finalState: zeroState, infoEvents: @[], error: initRes.err)
    return

  var st = initRes.state
  var sortedRecs = trace.records
  sort(sortedRecs, proc(a, b: TraceRecord): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.seq, b.seq)
  )

  for rec in sortedRecs:
    if rec.kind == teDeltaApplied:
      let dRes = deltaFromJson(rec.details)
      if dRes.issue.isSome:
        let iss = dRes.issue.get()
        result = ReplayResult(ok: false, finalState: st, infoEvents: @[],
                              error: some(makeError(ekValidation, iss.code, iss.message)))
        return
      let applyRes = applyDelta(st, dRes.delta)
      if not applyRes.ok:
        result = ReplayResult(ok: false, finalState: st, infoEvents: @[], error: applyRes.error)
        return

  var sortedInfo = trace.infoEvents
  sort(sortedInfo, proc(a, b: InfoEvent): int = cmp(a.seq, b.seq))
  if not sink.emit.isNil:
    for ev in sortedInfo:
      sink.emit(ev)

  var computedStateNode = stateToJson(st)
  if trace.schemaVersion.len > 0:
    computedStateNode["schemaVersion"] = %trace.schemaVersion
  let computedJson = toCanonicalJsonString(computedStateNode)
  let expectedJson = toCanonicalJsonString(trace.finalState)
  if computedJson != expectedJson:
    result = ReplayResult(
      ok: false,
      finalState: st,
      infoEvents: sortedInfo,
      error: some(makeError(ekContract, "errReplayStateMismatch",
        "Replayed finalState does not match trace.finalState"))
    )
    return

  result = ReplayResult(
    ok: true,
    finalState: st,
    infoEvents: sortedInfo,
    error: none(RuntimeError)
  )
