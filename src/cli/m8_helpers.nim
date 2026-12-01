## Aides CLI M8 : unification Checkpoint 1.1, reprise C4, comptabilité C5 et injection de fautes (C4, C5, I2, R36, R37).
import std/[json, options, os, strutils]
import ../core/[types, checkpoint, resume, accounting, runtime]
import ../llm/[types as llmTypes, budget, keys]
import ../roles/accounting_bridge
import ./control

export accounting_bridge.makeRoleEstimateMicroUsd

type
  M8RunOptions* = object
    resumePath*: string
    eventsPath*: string
    interruptAt*: string
    transportRetries*: bool
    injectFault*: string
    storeDir*: string
    runId*: string
    leaseTtlMs*: int64
    clockOffsetMs*: int64
    humanInputPath*: string
    hostConfirm*: string
    adapter*: string
    profile*: string
    llmBindingsPath*: string

proc redactM8Json*(node: JsonNode, secrets: openArray[string]): JsonNode =
  ## Caviarde récursivement les chaînes d'un JsonNode de manière canonique (R12, R37).
  if node.isNil:
    result = newJNull()
    return
  case node.kind
  of JString:
    result = newJString(redactSecrets(node.getStr(), secrets))
  of JArray:
    var arr = newJArray()
    for it in node.items:
      arr.add(redactM8Json(it, secrets))
    result = canonicalJson(arr)
  of JObject:
    var obj = newJObject()
    for k, v in node.pairs:
      obj[k] = redactM8Json(v, secrets)
    result = canonicalJson(obj)
  else:
    result = cloneJson(node)

proc extractM8RunOptions*(cmd: ParsedCommand): tuple[ok: bool, opts: M8RunOptions, error: string] =
  ## Extrait et valide les options M8 (reprise, EventSink, interruption, retries, fautes) depuis ParsedCommand (P1, P5).
  let r1 = getFlagStr(cmd, "--resume").strip()
  let r2 = getFlagStr(cmd, "--resume-from").strip()
  if r1.len > 0 and r2.len > 0 and r1 != r2:
    result = (false, M8RunOptions(), "Conflicting --resume and --resume-from paths")
    return
  let resPath = if r1.len > 0: r1 else: r2

  let e1 = getFlagStr(cmd, "--event-sink").strip()
  let e2 = getFlagStr(cmd, "--events-out").strip()
  if e1.len > 0 and e2.len > 0 and e1 != e2:
    result = (false, M8RunOptions(), "Conflicting --event-sink and --events-out paths")
    return
  let evPath = if e1.len > 0: e1 else: e2

  let c1 = int64(getFlagInt(cmd, "--clock-offset-ms", 0))
  let hasC2 = hasFlag(cmd, "--clock-advance-ms")
  let c2 = int64(getFlagInt(cmd, "--clock-advance-ms", 0))
  if hasC2 and c1 != 0'i64 and c1 != c2:
    result = (false, M8RunOptions(), "Conflicting --clock-offset-ms and --clock-advance-ms values")
    return
  let effClock = if hasC2 and c1 == 0'i64: c2 else: c1

  let retriesMode = getFlagStr(cmd, "--transport-retries", "enabled")
  result = (true, M8RunOptions(
    resumePath: resPath,
    eventsPath: evPath,
    interruptAt: getFlagStr(cmd, "--interrupt-at").strip(),
    transportRetries: (retriesMode != "disabled"),
    injectFault: getFlagStr(cmd, "--inject-fault").strip(),
    storeDir: getFlagStr(cmd, "--store-dir").strip(),
    runId: getFlagStr(cmd, "--run-id").strip(),
    leaseTtlMs: int64(getFlagInt(cmd, "--lease-ttl-ms", 30000)),
    clockOffsetMs: effClock,
    humanInputPath: getFlagStr(cmd, "--human-input").strip(),
    hostConfirm: getFlagStr(cmd, "--host-confirm").strip(),
    adapter: getFlagStr(cmd, "--adapter", "none").strip(),
    profile: getFlagStr(cmd, "--profile", "offline").strip(),
    llmBindingsPath: getFlagStr(cmd, "--llm-bindings").strip()
  ), "")

proc resolveResumeTargets*(cmd: ParsedCommand): tuple[ok: bool, graphPath: string, resumePath: string, error: string] =
  ## Résout (graphPath, checkpointPath) pour `orch resume <cp> --graph <gp>` ou `orch resume <gp> <cp>`.
  let gFlag = getFlagStr(cmd, "--graph").strip()
  if gFlag.len > 0:
    if cmd.positionals.len != 1:
      result = (false, "", "", "Usage error: resume --graph <graph.json> requires exactly <checkpoint.json>")
      return
    result = (true, gFlag, cmd.positionals[0], "")
    return
  if cmd.positionals.len != 2:
    result = (false, "", "", "Usage error: resume requires --graph <graph.json> <checkpoint.json> or <graph.json> <checkpoint.json>")
    return
  result = (true, cmd.positionals[0], cmd.positionals[1], "")

proc loadAndValidateResumeCheckpoint*(ckptPath: string, g: GraphDef):
    tuple[ok: bool, cp: Checkpoint, error: string] =
  ## Charge, décode en mode fermé et valide un Checkpoint avant tout appel fournisseur (C4, AC4.3).
  if not fileExists(ckptPath):
    result = (false, Checkpoint(), "Checkpoint file not found: " & ckptPath)
    return
  var raw = ""
  try:
    raw = readFile(ckptPath)
  except CatchableError as e:
    result = (false, Checkpoint(), "Failed reading Checkpoint (" & ckptPath & "): " & e.msg)
    return
  var doc: JsonNode = nil
  try:
    doc = parseJson(raw)
  except CatchableError as e:
    result = (false, Checkpoint(), "Invalid JSON in Checkpoint (" & ckptPath & "): " & e.msg)
    return
  let cpRes = checkpointFromJson(doc)
  if cpRes.issue.isSome:
    result = (false, Checkpoint(), cpRes.issue.get().message)
    return
  let valErr = validateResumeCheckpoint(g, cpRes.checkpoint)
  if valErr.isSome:
    result = (false, Checkpoint(), valErr.get().message)
    return
  result = (true, cpRes.checkpoint, "")

proc createCliAccounting*(hasMaxBudget: bool, maxBudgetEur: float):
    tuple[ok: bool, ledger: MemoryAccountingLedger, sink: AccountingSink, port: LlmAccountingPort, tracker: BudgetTracker, error: string] =
  ## Instancie l'autorité unique MemoryAccountingLedger en micro-USD et son BudgetTracker consommateur (C5, SI-15).
  if hasMaxBudget and maxBudgetEur == 0.0:
    let ledger = newMemoryAccountingLedger(some(0'i64))
    let sink = ledger.asSink()
    let port = toLlmAccountingPort(sink)
    result = (true, ledger, sink, port, nil, "")
    return
  let effectiveCap = if hasMaxBudget: maxBudgetEur else: DefaultMaxBudgetEur
  if effectiveCap <= 0.0 or effectiveCap >= HardCeilingEur:
    result = (false, nil, AccountingSink(), LlmAccountingPort(), nil,
      "Budget cap must be > 0.0 and strictly < 10.0 EUR")
    return
  let conv = eurToMicroUsd(effectiveCap)
  if not conv.ok:
    result = (false, nil, AccountingSink(), LlmAccountingPort(), nil,
      "Invalid budget cap conversion to micro-USD")
    return
  let ledger = newMemoryAccountingLedger(some(conv.microUsd))
  let sink = ledger.asSink()
  let port = toLlmAccountingPort(sink)
  let bRes = newBudgetTracker(effectiveCap, port = some(port))
  if not bRes.ok:
    let msg = if bRes.error.isSome: bRes.error.get().message else: "Invalid budget cap"
    result = (false, nil, AccountingSink(), LlmAccountingPort(), nil, msg)
    return
  result = (true, ledger, sink, port, bRes.tracker, "")

proc parseStalePublishEpochArg*(injectFault: string): int64 =
  ## Extrait l'epoch cible d'un drapeau stale_publish:epoch=<N> (>= 1) ou retourne 0 (C2.3).
  const prefix = "stale_publish:epoch="
  if injectFault.startsWith(prefix):
    let tail = injectFault[prefix.len .. ^1].strip()
    if tail.len > 0:
      try:
        let v = parseBiggestInt(tail)
        if v >= 1'i64:
          result = v
          return
      except ValueError:
        discard
  result = 0'i64

proc makeNoopLlmPort(): LlmAccountingPort =
  result = LlmAccountingPort(
    reserve: proc(id: LlmAttemptKey, subgraphId: string, estMicroUsd: int64): Option[LlmError] {.gcsafe.} =
      discard id; discard subgraphId; discard estMicroUsd
      result = none(LlmError)
    ,
    settle: proc(id: LlmAttemptKey, subgraphId: string, actualMicroUsd: int64, usageJson: JsonNode): Option[LlmError] {.gcsafe.} =
      discard id; discard subgraphId; discard actualMicroUsd; discard usageJson
      result = none(LlmError)
    ,
    markUnknown: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
      discard id; discard subgraphId
      result = none(LlmError)
    ,
    releaseBeforeSend: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
      discard id; discard subgraphId
      result = none(LlmError)
    ,
    snapshotMicroUsd: proc(): LlmAccountingSnapshot {.gcsafe.} =
      result = (capMicroUsd: -1'i64, spentMicroUsd: 0'i64, reservedMicroUsd: 0'i64,
        unknownMicroUsd: 0'i64, settledCount: 0, unknownCount: 0, releasedCount: 0)
  )

proc wrapLlmClientForFaults*(base: LlmClient, transportRetries: bool,
                             injectFault: string, budget: BudgetTracker,
                             port: LlmAccountingPort): LlmClient =
  ## Enveloppe un LlmClient pour simuler les fautes de transport/latence/timeout ciblé (C2, C5.5).
  if injectFault.startsWith("slow_provider:"):
    var delayMs = 0
    try:
      delayMs = max(0, parseInt(injectFault["slow_provider:".len .. ^1].strip()))
    except ValueError:
      delayMs = 0
    let capturedBase = base
    let capturedDelay = delayMs
    result = LlmClient(
      kind: capturedBase.kind,
      model: capturedBase.model,
      generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
        let res = capturedBase.generate(req)
        if capturedDelay > 0:
          sleep(capturedDelay)
        result = res
      ,
      generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
        let res = if not capturedBase.generateStream.isNil:
                    capturedBase.generateStream(req, onChunk)
                  else:
                    capturedBase.generate(req)
        if capturedDelay > 0:
          sleep(capturedDelay)
        result = res
    )
    return

  if injectFault.startsWith("post_send_timeout:"):
    let targetNodeId = injectFault["post_send_timeout:".len .. ^1].strip()
    let capturedBase = base
    let capturedBudget = budget
    let capturedPort = port
    let capturedTarget = targetNodeId

    proc matchesTargetNode(req: LlmRequest, target: string): bool =
      if not req.meta.isNil and req.meta.kind == JObject and
         req.meta.hasKey("nodeId") and req.meta["nodeId"].kind == JString:
        if req.meta["nodeId"].getStr() == target:
          return true
      if req.attemptKey.isSome and req.attemptKey.get().nodeId == target:
        return true
      result = false

    proc runTargetedTimeout(req: LlmRequest, streaming: bool, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      if not matchesTargetNode(req, capturedTarget):
        if streaming and not capturedBase.generateStream.isNil:
          result = capturedBase.generateStream(req, onChunk)
        else:
          result = capturedBase.generate(req)
        return
      let mName = if req.model.len > 0: req.model else: capturedBase.model
      let pricing = pricingForModel(mName)
      result = executeWithAttemptAccounting(
        capturedBudget,
        some(capturedPort),
        req,
        pricing,
        false,
        0,
        preValidate = proc(): Option[LlmError] {.gcsafe.} =
          result = none(LlmError)
        ,
        attemptCall = proc(attemptIdx: int): tuple[res: LlmResult, postSendTimeout: bool] {.gcsafe.} =
          discard attemptIdx
          result = (
            res: llmErr(makeLlmError(lekTimeout, "errMockPostSendTimeout",
              "Simulated post-send timeout for node '" & capturedTarget & "'", retryable = false)),
            postSendTimeout: true
          )
      )

    result = LlmClient(
      kind: capturedBase.kind,
      model: capturedBase.model,
      generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
        result = runTargetedTimeout(req, false, nil)
      ,
      generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
        result = runTargetedTimeout(req, true, onChunk)
    )
    return

  if injectFault != "transport_retry":
    result = base
    return
  let capturedBase = base
  let capturedBudget = budget
  let capturedPort = port
  let retriesOn = transportRetries
  let noopPort = makeNoopLlmPort()

  proc runWithRetryFault(req: LlmRequest, streaming: bool, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
    let mName = if req.model.len > 0: req.model else: capturedBase.model
    let pricing = pricingForModel(mName)
    result = executeWithAttemptAccounting(
      capturedBudget,
      some(capturedPort),
      req,
      pricing,
      retriesOn,
      1,
      preValidate = proc(): Option[LlmError] {.gcsafe.} =
        result = none(LlmError)
      ,
      attemptCall = proc(attemptIdx: int): tuple[res: LlmResult, postSendTimeout: bool] {.gcsafe.} =
        if attemptIdx == 0:
          result = (
            res: llmErr(makeLlmError(lekNetwork, "errSimulatedTransportRetry",
              "Simulated transient pre-send transport failure", retryable = true)),
            postSendTimeout: false
          )
          return
        var subReq = req
        subReq.preReservedAttempt0 = true
        subReq.accountingPort = some(noopPort)
        subReq.retryEnabled = some(false)
        let subRes = if streaming and not capturedBase.generateStream.isNil:
                       capturedBase.generateStream(subReq, onChunk)
                     else:
                       capturedBase.generate(subReq)
        let isTo = (not subRes.ok) and subRes.error.isSome and subRes.error.get().kind == lekTimeout
        result = (res: subRes, postSendTimeout: isTo)
    )

  result = LlmClient(
    kind: capturedBase.kind,
    model: capturedBase.model,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      result = runWithRetryFault(req, false, nil)
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      result = runWithRetryFault(req, true, onChunk)
  )

proc buildUnifiedCheckpointJson*(g: GraphDef, runRes: RunResult,
                                 finalStateWithFails: JsonNode,
                                 hasCapturedFails: bool,
                                 secrets: seq[string]): JsonNode =
  ## Unifie la sérialisation de Checkpoint CLI sur checkpointToJson 1.1 (+ caviardage R37) sans perte de champs C4.
  var cp: Checkpoint
  if runRes.lastCheckpoint.isSome:
    cp = runRes.lastCheckpoint.get()
    if cp.schemaVersion.len == 0:
      cp.schemaVersion = CurrentSchemaVersion
    if cp.graphHash.len == 0:
      cp.graphHash = computeGraphHash(g)
    if hasCapturedFails and cp.status != rsRunning:
      cp.state = canonicalJson(finalStateWithFails)
  else:
    cp = Checkpoint(
      schemaVersion: CurrentSchemaVersion,
      runId: runRes.trace.runId,
      graphId: g.id,
      graphHash: computeGraphHash(g),
      step: 0,
      nextSeq: 1'i64,
      state: canonicalJson(finalStateWithFails),
      readyNodes: @[],
      completedNodes: @[],
      channelStates: newJObject(),
      activations: @[],
      inTransitEnvelopes: @[],
      completedAttempts: @[],
      unknownEffects: @[],
      status: runRes.status,
      meta: newJNull()
    )
  result = redactM8Json(checkpointToJson(cp), secrets)

proc enrichTraceUsageMicroUsd*(traceJson: var JsonNode,
                               ledger: MemoryAccountingLedger,
                               isResume: bool) =
  ## Ajoute les totaux micro-USD de l'autorité unique AccountingSink dans trace.usage (C5, AC5.1).
  if ledger.isNil or traceJson.isNil or traceJson.kind != JObject:
    return
  if not traceJson.hasKey("usage") or traceJson["usage"].kind != JObject:
    return
  let snap = snapshotLedger(ledger)
  if isResume and snap.settledCount == 0:
    return
  var usageObj = traceJson["usage"]
  usageObj["spentMicroUsd"] = %snap.spentMicroUsd
  usageObj["unknownHeldMicroUsd"] = %snap.unknownHeldMicroUsd
  traceJson["usage"] = canonicalJson(usageObj)
