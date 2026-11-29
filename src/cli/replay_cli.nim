## Rejeu déterministe CLI de TraceFile JSON via core/runtime.replayTrace (R28, R38, T5, C11.1).
import std/[algorithm, json, options, os, strutils]
import ../core/[ids, types, trace, runtime]
import ../llm/keys
import ./[renderer, runner]

proc decodeTraceInfoEvents(doc: JsonNode): tuple[ok: bool, events: seq[InfoEvent], error: string] =
  let evNode = if doc.hasKey("events"): doc["events"]
               elif doc.hasKey("infoEvents"): doc["infoEvents"]
               else: nil
  if evNode.isNil or evNode.kind != JArray:
    result = (false, @[], "TraceFile missing 'events' or 'infoEvents' array")
    return
  var events: seq[InfoEvent] = @[]
  for item in evNode.items:
    let evRes = infoEventFromJson(item)
    if evRes.issue.isSome:
      result = (false, @[], evRes.issue.get().message)
      return
    events.add(evRes.ev)
  result = (true, events, "")

proc validateReplayTraceDoc(doc: JsonNode): tuple[ok: bool, error: string] =
  if doc.isNil or doc.kind != JObject:
    result = (false, "TraceFile root must be a JSON object")
    return
  let ver = if doc.hasKey("schemaVersion") and doc["schemaVersion"].kind == JString:
              doc["schemaVersion"].getStr()
            else:
              ""
  if not doc.hasKey("graphId") or doc["graphId"].kind != JString or doc["graphId"].getStr().strip().len == 0:
    result = (false, "TraceFile missing non-empty string field 'graphId'")
    return
  if not doc.hasKey("status") or doc["status"].kind != JString:
    result = (false, "TraceFile missing string field 'status'")
    return
  let statusVal = doc["status"].getStr()
  if statusVal notin ["ok", "error", "completed", "failed", "waiting"]:
    result = (false, "Invalid TraceFile.status '" & statusVal & "'; expected ok|error|completed|failed|waiting")
    return
  if ver == "1.0" and statusVal == "waiting":
    result = (false, "RunStatus 'waiting' requires schemaVersion '1.1' (rejected on '1.0')")
    return
  if doc.hasKey("initialState") and doc["initialState"].kind != JNull:
    if doc["initialState"].kind != JObject:
      result = (false, "TraceFile field 'initialState' must be a JSON object")
      return
    if doc["initialState"].hasKey("schemaVersion"):
      let initVer = if ver == "1.0": checkStrictSchemaVersion(doc["initialState"], "1.0")
                    else: checkSchemaVersion(doc["initialState"])
      if initVer.isSome:
        result = (false, initVer.get().message)
        return
  if not doc.hasKey("finalState") or doc["finalState"].kind != JObject:
    result = (false, "TraceFile missing object field 'finalState'")
    return
  if doc["finalState"].hasKey("schemaVersion"):
    let finVer = if ver == "1.0": checkStrictSchemaVersion(doc["finalState"], "1.0")
                 else: checkSchemaVersion(doc["finalState"])
    if finVer.isSome:
      result = (false, finVer.get().message)
      return
  if doc.hasKey("error") and doc["error"].kind != JNull:
    if doc["error"].kind != JObject:
      result = (false, "TraceFile.error must be an object or null")
      return
    if doc["error"].hasKey("kind"):
      if doc["error"]["kind"].kind != JString:
        result = (false, "TraceFile.error.kind must be a string")
        return
      let ekOpt = parseErrorKind(doc["error"]["kind"].getStr())
      if ekOpt.isNone:
        result = (false, "Unknown ErrorKind '" & doc["error"]["kind"].getStr() & "'")
        return
      if ver == "1.0" and ekOpt.get() == ekStale:
        result = (false, "ErrorKind 'stale' requires schemaVersion '1.1' (rejected on '1.0')")
        return
  result = (true, "")

type
  ReplayCaptureBox = ref object
    events: seq[InfoEvent]

proc buildReplaySlotDecls(initState, finalState: JsonNode,
                          records: seq[TraceRecord]): seq[SlotDecl] =
  var slotNames: seq[string] = @[]
  proc addSlotName(name: string) =
    if name.len > 0 and not (name in slotNames):
      slotNames.add(name)

  if not initState.isNil and initState.kind == JObject and
     initState.hasKey("slots") and initState["slots"].kind == JObject:
    for k in initState["slots"].keys:
      addSlotName(k)
  if not finalState.isNil and finalState.kind == JObject and
     finalState.hasKey("slots") and finalState["slots"].kind == JObject:
    for k in finalState["slots"].keys:
      addSlotName(k)
  for rec in records:
    if rec.kind == teDeltaApplied and not rec.details.isNil and rec.details.kind == JObject:
      if rec.details.hasKey("slotId") and rec.details["slotId"].kind == JString:
        addSlotName(rec.details["slotId"].getStr())
  sort(slotNames)
  var decls: seq[SlotDecl] = @[]
  for k in slotNames:
    decls.add(SlotDecl(
      id: SlotId(k),
      slotType: stAny,
      required: false,
      defaultValue: newJNull(),
      conflictPolicy: none(ConflictPolicy)
    ))
  result = decls

proc ensureStateSchemaVersion(stateNode: JsonNode, fallbackVersion: string): JsonNode =
  if not stateNode.isNil and stateNode.kind == JObject and not stateNode.hasKey("schemaVersion"):
    var cloned = cloneJson(stateNode)
    cloned["schemaVersion"] = %fallbackVersion
    result = cloned
  else:
    result = stateNode

proc replayCoreTraceDoc(doc: JsonNode): tuple[ok: bool, events: seq[InfoEvent], error: string] =
  let tfRes = traceFromJson(doc)
  if tfRes.issue.isSome:
    result = (false, @[], tfRes.issue.get().message)
    return
  let tf = tfRes.trace
  let decls = buildReplaySlotDecls(tf.initialState, tf.finalState, tf.records)
  let box = ReplayCaptureBox(events: @[])
  let sink = EventSink(emit: proc(ev: InfoEvent) {.gcsafe.} =
    box.events.add(ev)
  )
  let rep = replayTrace(tf, decls, sink)
  if not rep.ok:
    let msg = if rep.error.isSome: rep.error.get().message else: "Trace replay failed"
    result = (false, @[], msg)
    return
  result = (true, box.events, "")

proc verifyE2eTraceDeltas(doc: JsonNode,
                          decodedEvents: seq[InfoEvent]): tuple[ok: bool, error: string] =
  if doc.hasKey("initialState") and doc["initialState"].kind != JObject:
    result = (false, "TraceFile field 'initialState' must be a JSON object")
    return
  if doc.hasKey("deltas") and doc["deltas"].kind != JArray:
    result = (false, "TraceFile field 'deltas' must be a JSON array")
    return
  if not (doc.hasKey("initialState") and doc["initialState"].kind == JObject and
          doc.hasKey("deltas") and doc["deltas"].kind == JArray):
    result = (true, "")
    return

  let sv = doc["schemaVersion"].getStr()
  var recs: seq[TraceRecord] = @[]
  var idx = 0
  for dNode in doc["deltas"].items:
    if dNode.isNil or dNode.kind != JObject:
      result = (false, "TraceFile delta at index " & $idx & " must be a JSON object")
      return
    if not dNode.hasKey("nodeId") or dNode["nodeId"].kind != JString or
       not dNode.hasKey("slot") or dNode["slot"].kind != JString or
       not dNode.hasKey("step") or dNode["step"].kind != JInt:
      result = (false, "TraceFile delta at index " & $idx & " missing nodeId, slot, or step")
      return
    let slotStr = dNode["slot"].getStr()
    if slotStr.len == 0:
      result = (false, "TraceFile delta at index " & $idx & " has empty slot")
      return
    var opVal = doSet
    if dNode.hasKey("op"):
      if dNode["op"].kind != JString:
        result = (false, "TraceFile delta.op at index " & $idx & " must be a string")
        return
      let opOpt = parseDeltaOp(dNode["op"].getStr())
      if opOpt.isNone:
        result = (false, "Unknown TraceFile delta.op at index " & $idx & ": " & dNode["op"].getStr())
        return
      opVal = opOpt.get()
    let valNode = if dNode.hasKey("value"): cloneJson(dNode["value"]) else: newJNull()
    let stepVal = dNode["step"].getInt()
    let nid = NodeId(dNode["nodeId"].getStr())
    let d = Delta(
      sourceNode: nid,
      seqInNode: idx,
      slotId: SlotId(slotStr),
      op: opVal,
      value: valNode,
      step: stepVal,
      reason: "e2e_replay",
      meta: newJNull()
    )
    recs.add(TraceRecord(
      seq: int64(idx),
      step: stepVal,
      timestampMs: int64(idx),
      kind: teDeltaApplied,
      nodeId: nid,
      details: deltaToJson(d)
    ))
    idx = idx + 1

  let runIdStr = if doc.hasKey("runId") and doc["runId"].kind == JString and
                    doc["runId"].getStr().len > 0:
                   doc["runId"].getStr()
                 else:
                   "e2e-replay"
  let stStr = doc["status"].getStr()
  let runSt = if stStr in ["ok", "completed"]: rsCompleted
              elif stStr == "waiting": rsWaiting
              else: rsFailed
  let initState = ensureStateSchemaVersion(doc["initialState"], sv)
  let finalState = ensureStateSchemaVersion(doc["finalState"], sv)
  let tf = TraceFile(
    schemaVersion: sv,
    runId: RunId(runIdStr),
    graphId: doc["graphId"].getStr(),
    graphHash: (if doc.hasKey("graphHash") and doc["graphHash"].kind == JString: doc["graphHash"].getStr() else: ""),
    initialState: initState,
    finalState: finalState,
    records: recs,
    infoEvents: decodedEvents,
    status: runSt,
    error: none(RuntimeError),
    meta: newJNull()
  )
  let decls = buildReplaySlotDecls(initState, finalState, recs)
  let rep = replayTrace(tf, decls)
  if not rep.ok:
    let msg = if rep.error.isSome: rep.error.get().message else: "E2E trace delta replay mismatch"
    result = (false, msg)
    return
  result = (true, "")

proc executeReplayCommand*(tracePath: string, layout: string, width: int,
                           noColor: bool, jsonOutput: bool = false,
                           noColorEnv: string = "",
                           extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `replay` sur un TraceFile JSON versionné (R28, R38).
  let secrets = mergeSecretLists(collectRedactionSecrets(getCurrentDir()), extraSecrets)
  let loadRes = loadAndParseJson(tracePath, "TraceFile")
  if not loadRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))
    return

  var replayEvents: seq[InfoEvent] = @[]
  if loadRes.doc.hasKey("records"):
    let coreRes = replayCoreTraceDoc(loadRes.doc)
    if not coreRes.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(coreRes.error, secrets))
      return
    replayEvents = coreRes.events
  else:
    let valRes = validateReplayTraceDoc(loadRes.doc)
    if not valRes.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(valRes.error, secrets))
      return

    let decRes = decodeTraceInfoEvents(loadRes.doc)
    if not decRes.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(decRes.error, secrets))
      return

    let deltaRes = verifyE2eTraceDeltas(loadRes.doc, decRes.events)
    if not deltaRes.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(deltaRes.error, secrets))
      return
    replayEvents = decRes.events

  let displayEvents = filterDisplayAndTraceEvents(replayEvents, secrets)
  if jsonOutput:
    result = CliExecResult(
      exitCode: 0,
      stdoutText: toCanonicalJsonString(redactJsonNode(loadRes.doc, secrets), prettyMode = true)
    )
    return

  let rendered = redactSecrets(
    renderEvents(displayEvents, layout = layout, width = width,
                 noColor = noColor, noColorEnv = noColorEnv),
    secrets
  )
  result = CliExecResult(exitCode: 0, stdoutText: rendered)
