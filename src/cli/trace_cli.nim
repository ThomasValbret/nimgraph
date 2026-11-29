## Construction canonique des traces, checkpoints et capture des échecs ncTool pour la CLI (R12, R37, C4, C11.1).
import std/[algorithm, json, locks, options, strutils, tables]
import ../core/[ids, types, trace, runtime]
import ../llm/[keys, budget]
import ../tools/types as toolTypes
import ./[cli_types, secrets_cli, m8_helpers, m9_helpers]

proc resolveOutSlotForNode(n: NodeDef): string =
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey("outputSlot") and n.config["outputSlot"].kind == JString:
    let s = n.config["outputSlot"].getStr().strip()
    if s.len > 0:
      result = s
      return
  if not n.meta.isNil and n.meta.kind == JObject and n.meta.hasKey("outputSlot") and n.meta["outputSlot"].kind == JString:
    let s = n.meta["outputSlot"].getStr().strip()
    if s.len > 0:
      result = s
      return
  if n.writes.len > 0:
    result = $n.writes[0]
    return
  result = ""

proc wrapToolRunnerWithFailureCapture*(base: NodeRunner, box: FailureCaptureBox): NodeRunner =
  ## Enveloppe un NodeRunner ncTool pour capturer les charges d'échec destinées aux traces E2E (D6).
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let outc = base.run(ctx)
      if outc.err.isSome:
        let outSlot = resolveOutSlotForNode(ctx.node)
        if outSlot.len > 0:
          let errVal = outc.err.get()
          let payload = if not errVal.meta.isNil and errVal.meta.kind == JObject:
                          errVal.meta
                        else:
                          toolResultToJson(toolErr(errVal.message))
          acquire(box.lock)
          try:
            box.items.add(CapturedToolFailure(
              nodeId: $ctx.node.id,
              outputSlot: outSlot,
              step: ctx.step,
              payloadJson: toCanonicalJsonString(payload)
            ))
          finally:
            release(box.lock)
      result = outc
  )

proc filterDisplayAndTraceEvents*(events: seq[InfoEvent], secrets: seq[string]): seq[InfoEvent] =
  ## Filtre les événements affichables et caviarde tout secret avant projection CLI (R37, R38).
  var filtered: seq[InfoEvent] = @[]
  for ev in events:
    if ev.kind == "usage":
      continue
    if ev.kind == "tool" and not ev.meta.isNil and ev.meta.kind == JObject:
      if ev.meta.hasKey("ok") and ev.meta["ok"].kind == JBool and not ev.meta["ok"].getBool():
        continue
    if ev.kind in ["utterance", "tool", "error"]:
      var cleanEv = ev
      cleanEv.text = redactSecrets(ev.text, secrets)
      cleanEv.meta = redactJsonNode(ev.meta, secrets)
      filtered.add(cleanEv)
  result = filtered

proc buildE2eTraceJson*(g: GraphDef, mode, prompt: string, runRes: RunResult,
                        tracker: BudgetTracker, displayEvents: seq[InfoEvent],
                        capturedFails: seq[CapturedToolFailure],
                        secrets: seq[string]): JsonNode =
  ## Construit le TraceFile JSON canonique CLI avec usage, deltas et caviardage (I2, R12, R37).
  let snap = if tracker.isNil: BudgetSnapshot() else: snapshot(tracker)
  var usageEvents: seq[InfoEvent] = @[]
  for ev in runRes.trace.infoEvents:
    if ev.kind == "usage":
      usageEvents.add(ev)

  var inTok = 0'i64
  var outTok = 0'i64
  var reqCount = 0
  var spent = 0.0
  # Sommation déterministe dans l'ordre figé (step, nodeId, seq) de trace.infoEvents (R12)
  if usageEvents.len > 0 and (snap.requestCount == 0 or usageEvents.len == snap.requestCount):
    reqCount = usageEvents.len
    for ev in usageEvents:
      if not ev.meta.isNil and ev.meta.kind == JObject:
        var evIn = 0'i64
        var evOut = 0'i64
        if ev.meta.hasKey("inputTokens") and ev.meta["inputTokens"].kind == JInt:
          evIn = max(0'i64, ev.meta["inputTokens"].getBiggestInt())
          inTok = inTok + evIn
        if ev.meta.hasKey("outputTokens") and ev.meta["outputTokens"].kind == JInt:
          evOut = max(0'i64, ev.meta["outputTokens"].getBiggestInt())
          outTok = outTok + evOut
        var evCost = 0.0
        if ev.meta.hasKey("estimatedCostEur") and ev.meta["estimatedCostEur"].kind in {JFloat, JInt}:
          evCost = ev.meta["estimatedCostEur"].getFloat()
        if evCost <= 0.0 and (evIn > 0 or evOut > 0) and snap.requestCount > 0:
          let mName = if ev.meta.hasKey("model") and ev.meta["model"].kind == JString: ev.meta["model"].getStr() else: ""
          evCost = estimateCostEur(evIn, evOut, pricingForModel(mName))
        spent = spent + max(0.0, evCost)
  else:
    inTok = snap.inputTokens
    outTok = snap.outputTokens
    reqCount = snap.requestCount
    spent = snap.spentEur

  var usageObj = newJObject()
  usageObj["inputTokens"] = %inTok
  usageObj["outputTokens"] = %outTok
  usageObj["requestCount"] = %reqCount
  usageObj["spentEur"] = %spent

  var evArr = newJArray()
  for ev in displayEvents:
    evArr.add(infoEventToJson(ev))

  type
    ProjectedDelta = object
      step: int
      isReal: bool
      nodeId: string
      seqInNode: int
      slot: string
      value: JsonNode

  var projectedDeltas: seq[ProjectedDelta] = @[]
  var committedDeltas: seq[tuple[nodeId: string, slot: string, step: int]] = @[]
  var latestCommittedStep = initTable[string, int]()
  for rec in runRes.trace.records:
    if rec.kind == teDeltaApplied and not rec.details.isNil and rec.details.kind == JObject:
      let slotStr = if rec.details.hasKey("slotId") and rec.details["slotId"].kind == JString:
                      rec.details["slotId"].getStr()
                    else:
                      ""
      let seqInNodeVal = if rec.details.hasKey("seqInNode") and rec.details["seqInNode"].kind == JInt:
                           rec.details["seqInNode"].getInt()
                         else:
                           0
      let valNode = if rec.details.hasKey("value"): redactJsonNode(rec.details["value"], secrets) else: newJNull()
      if slotStr.len > 0:
        committedDeltas.add((nodeId: $rec.nodeId, slot: slotStr, step: rec.step))
        if not latestCommittedStep.hasKey(slotStr) or rec.step > latestCommittedStep[slotStr]:
          latestCommittedStep[slotStr] = rec.step
      projectedDeltas.add(ProjectedDelta(
        step: rec.step,
        isReal: true,
        nodeId: $rec.nodeId,
        seqInNode: seqInNodeVal,
        slot: slotStr,
        value: valNode
      ))

  var finalStateObj = redactJsonNode(runRes.trace.finalState, secrets)
  if finalStateObj.kind != JObject:
    finalStateObj = newJObject()
  if not finalStateObj.hasKey("slots") or finalStateObj["slots"].kind != JObject:
    finalStateObj["slots"] = newJObject()
  var slotsObj = finalStateObj["slots"]
  var verVal = if finalStateObj.hasKey("version") and finalStateObj["version"].kind == JInt:
                 finalStateObj["version"].getInt()
               else:
                 0

  var sortedFails = capturedFails
  sort(sortedFails, proc(a, b: CapturedToolFailure): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.nodeId, b.nodeId)
    if result == 0:
      result = cmp(a.outputSlot, b.outputSlot)
  )
  for cf in sortedFails:
    if cf.outputSlot.len > 0 and not ((cf.nodeId, cf.outputSlot, cf.step) in committedDeltas) and
       not isMergeOwnedSlot(g, cf.nodeId, cf.outputSlot):
      var parsedPayload = newJNull()
      try:
        parsedPayload = redactJsonNode(parseJson(cf.payloadJson), secrets)
      except CatchableError:
        parsedPayload = newJNull()
      let dominatedByCommit = latestCommittedStep.hasKey(cf.outputSlot) and
                              latestCommittedStep[cf.outputSlot] >= cf.step
      if not dominatedByCommit:
        slotsObj[cf.outputSlot] = parsedPayload
      verVal = verVal + 1
      projectedDeltas.add(ProjectedDelta(
        step: cf.step,
        isReal: false,
        nodeId: cf.nodeId,
        seqInNode: 0,
        slot: cf.outputSlot,
        value: parsedPayload
      ))

  sort(projectedDeltas, proc(a, b: ProjectedDelta): int =
    result = cmp(a.step, b.step)
    if result == 0:
      result = cmp(a.isReal, b.isReal)
    if result == 0:
      result = cmp(a.nodeId, b.nodeId)
    if result == 0:
      result = cmp(a.seqInNode, b.seqInNode)
    if result == 0:
      result = cmp(a.slot, b.slot)
  )

  var deltasArr = newJArray()
  for pd in projectedDeltas:
    var dObj = newJObject()
    dObj["nodeId"] = %pd.nodeId
    dObj["slot"] = %pd.slot
    dObj["step"] = %pd.step
    dObj["value"] = pd.value
    deltasArr.add(canonicalJson(dObj))

  finalStateObj["slots"] = canonicalJson(slotsObj)
  finalStateObj["version"] = %verVal

  var traceObj = newJObject()
  traceObj["deltas"] = deltasArr
  traceObj["events"] = evArr
  traceObj["finalState"] = canonicalJson(finalStateObj)
  traceObj["graphHash"] = %runRes.trace.graphHash
  traceObj["graphId"] = %g.id
  traceObj["initialState"] = redactJsonNode(runRes.trace.initialState, secrets)
  traceObj["mode"] = %mode
  traceObj["prompt"] = %redactSecrets(prompt, secrets)
  traceObj["runId"] = %($runRes.trace.runId)
  traceObj["schemaVersion"] = %CurrentSchemaVersion
  traceObj["status"] = %(if runRes.status == rsCompleted: "ok" elif runRes.status == rsWaiting: "waiting" else: "error")
  traceObj["usage"] = canonicalJson(usageObj)
  if runRes.error.isSome:
    traceObj["error"] = redactJsonNode(runtimeErrorToJson(runRes.error.get()), secrets)
  else:
    traceObj["error"] = newJNull()
  result = canonicalJson(traceObj)

proc buildE2eCheckpointJson*(g: GraphDef, runRes: RunResult,
                             finalStateWithFails: JsonNode,
                             hasCapturedFails: bool,
                             secrets: seq[string]): JsonNode =
  ## Délègue la construction du Checkpoint JSON unifié à buildUnifiedCheckpointJson (C4).
  result = buildUnifiedCheckpointJson(g, runRes, finalStateWithFails, hasCapturedFails, secrets)
