## Garde budgétaire consommateur sur LlmAccountingPort en micro-USD (C5, AC5.1-AC5.4, SI-15, R36).
import std/[atomics, locks, math, options, strutils, json, tables]
import ./types

export types.LlmAttemptKey, types.LlmAccountingPort, types.LlmAccountingSnapshot, types.newInternalLlmAccountingPort

const
  HardCeilingEur* = 10.0
  DefaultMaxBudgetEur* = 1.0
  DefaultEurToUsdRate* = 1.10 # Taux explicite EUR -> USD documenté (SI-15)
  MicroUsdPerUsd* = 1_000_000'i64
  HardCeilingMicroUsd* = 11_000_000'i64

type
  ModelPricing* = object
    inputEurPerMillion*: float
    outputEurPerMillion*: float

  BudgetSnapshot* = object
    maxBudgetEur*: float
    spentEur*: float
    reservedEur*: float
    remainingEur*: float
    inputTokens*: int64
    outputTokens*: int64
    requestCount*: int

  BudgetTrackerObj = object
    lock: Lock
    initialized: bool
    port: LlmAccountingPort
    eurToUsdRate: float
    configuredMaxMicroUsd: int64
    inputTokens: int64
    outputTokens: int64
    nextSynthAttempt: Atomic[int]
    pendingSynth: Table[int64, seq[LlmAttemptKey]]

  BudgetTracker* = ref BudgetTrackerObj

  BudgetInitResult* = object
    ok*: bool
    tracker*: BudgetTracker
    error*: Option[LlmError]

  BudgetReserveResult* = object
    ok*: bool
    reservedEur*: float
    attemptKey*: LlmAttemptKey
    error*: Option[LlmError]

var gLlmAttemptSeq: Atomic[int]

proc `=destroy`(b: BudgetTrackerObj) =
  if b.initialized: deinitLock(b.lock)

proc isFiniteNonNeg(v: float): bool = classify(v) notin {fcNan, fcInf, fcNegInf} and v >= 0.0
proc isFinitePos(v: float): bool = classify(v) notin {fcNan, fcInf, fcNegInf} and v > 0.0

proc errOpt(k: LlmErrorKind, code, msg: string): Option[LlmError] =
  result = some(makeLlmError(k, code, msg))

proc missPort(): Option[LlmError] =
  result = errOpt(lekBudget, "errMissingBudgetTracker", "BudgetTracker or port must not be nil")

proc eurToMicroUsd*(eur: float, rate: float = DefaultEurToUsdRate): tuple[ok: bool, microUsd: int64] =
  ## Convertit un montant EUR en micro-USD entier de façon déterministe et sûre IEEE-754 (SI-15).
  if not isFiniteNonNeg(eur) or not isFinitePos(rate):
    result = (false, 0'i64); return
  if eur == 0.0:
    result = (true, 0'i64); return
  let rawMicroEur = eur * 1_000_000.0
  if not isFiniteNonNeg(rawMicroEur) or rawMicroEur >= float(high(int64) - 1024'i64):
    result = (false, 0'i64); return
  let microEur = max(1'i64, int64(ceil(rawMicroEur - 1e-9)))
  if rate == DefaultEurToUsdRate:
    if microEur > (high(int64) - 9'i64) div 11'i64:
      result = (false, 0'i64); return
    result = (true, (microEur * 11'i64 + 9'i64) div 10'i64)
    return
  let rawMicroUsd = float(microEur) * rate
  if not isFiniteNonNeg(rawMicroUsd) or rawMicroUsd >= float(high(int64) - 1024'i64):
    result = (false, 0'i64); return
  result = (true, max(1'i64, int64(ceil(rawMicroUsd - 1e-9))))

proc microUsdToEur*(microUsd: int64, rate: float = DefaultEurToUsdRate): float =
  ## Convertit un montant micro-USD entier vers EUR selon le taux explicite (SI-15).
  result = if not isFinitePos(rate): 0.0 else: float(microUsd) / (1_000_000.0 * rate)

proc newBudgetTracker*(maxBudgetEur: float = DefaultMaxBudgetEur,
                       port: Option[LlmAccountingPort] = none(LlmAccountingPort),
                       eurToUsdRate: float = DefaultEurToUsdRate): BudgetInitResult =
  ## Crée un BudgetTracker consommateur sur LlmAccountingPort avec plafond strict < 10.0 EUR (C5.3, SI-15, R36).
  let c = classify(maxBudgetEur)
  if c in {fcNan, fcInf, fcNegInf} or maxBudgetEur <= 0.0 or maxBudgetEur >= HardCeilingEur:
    result = BudgetInitResult(ok: false, tracker: nil,
      error: errOpt(lekBudget, "errInvalidBudgetCap", "Budget cap must be > 0.0 and strictly < 10.0 EUR"))
    return
  let conv = eurToMicroUsd(maxBudgetEur, eurToUsdRate)
  if not conv.ok:
    result = BudgetInitResult(ok: false, tracker: nil,
      error: errOpt(lekBudget, "errInvalidBudgetCap", "Invalid EUR-to-USD rate or budget ceiling"))
    return
  let activePort = if port.isSome: port.get() else: newInternalLlmAccountingPort(some(conv.microUsd))
  var t = BudgetTracker(port: activePort, eurToUsdRate: eurToUsdRate, configuredMaxMicroUsd: conv.microUsd,
    pendingSynth: initTable[int64, seq[LlmAttemptKey]]())
  t.nextSynthAttempt.store(1, moRelaxed)
  initLock(t.lock)
  t.initialized = true
  result = BudgetInitResult(ok: true, tracker: t, error: none(LlmError))

proc accountingPort*(tracker: BudgetTracker): LlmAccountingPort {.gcsafe.} =
  ## Retourne le port comptable micro-USD sous-jacent du BudgetTracker (C5.3).
  result = if tracker.isNil: LlmAccountingPort() else: tracker.port

proc pricingForModel*(model: string): ModelPricing =
  ## Retourne une tarification conservatrice en EUR par million de tokens (R36).
  let m = toLowerAscii(model.strip())
  if m.contains("2.5-flash") or m.contains("2.0-flash"):
    result = ModelPricing(inputEurPerMillion: 0.30, outputEurPerMillion: 2.50)
  elif m.contains("2.5-pro"):
    result = ModelPricing(inputEurPerMillion: 1.50, outputEurPerMillion: 10.00)
  elif m.contains("1.5-flash"):
    result = ModelPricing(inputEurPerMillion: 0.10, outputEurPerMillion: 0.40)
  elif m.contains("1.5-pro"):
    result = ModelPricing(inputEurPerMillion: 1.50, outputEurPerMillion: 6.00)
  else:
    result = ModelPricing(inputEurPerMillion: 2.00, outputEurPerMillion: 8.00)

proc estimateCostEur*(inputTokens, outputTokens: int64, pricing: ModelPricing): float =
  ## Estime le coût en EUR à partir des compteurs de tokens et de la tarification (Inf si dépassement).
  if not isFiniteNonNeg(pricing.inputEurPerMillion) or not isFiniteNonNeg(pricing.outputEurPerMillion):
    result = Inf; return
  let safeIn = max(0'i64, inputTokens)
  let safeOut = max(0'i64, outputTokens)
  let raw = (float(safeIn) / 1_000_000.0) * pricing.inputEurPerMillion +
            (float(safeOut) / 1_000_000.0) * pricing.outputEurPerMillion
  result = if isFiniteNonNeg(raw): raw else: Inf

proc estimateRequestWorstCase*(req: LlmRequest, pricing: ModelPricing): tuple[estInput: int64, estOutput: int64, worstEur: float] =
  ## Calcule une estimation conservatrice pire-cas avant appel réseau (R36).
  var totalChars = req.systemPrompt.len
  for msg in req.messages:
    totalChars += msg.content.len + msg.name.len + msg.toolCallId.len
    for tc in msg.toolCalls:
      totalChars += tc.id.len + tc.name.len + (if tc.arguments.isNil: 0 else: ($tc.arguments).len)
  for tool in req.tools:
    totalChars += tool.name.len + tool.description.len + (if tool.parameters.isNil: 0 else: ($tool.parameters).len)
  if not req.responseSchema.isNil: totalChars += ($req.responseSchema).len
  let estIn = max(1'i64, int64(totalChars div 3) + 64'i64)
  let estOut = if req.maxTokens.isSome and req.maxTokens.get() > 0: int64(req.maxTokens.get()) else: 2048'i64
  result = (estInput: estIn, estOutput: estOut, worstEur: estimateCostEur(estIn, estOut, pricing))

proc effectiveCapMicro(tracker: BudgetTracker, snap: LlmAccountingSnapshot): int64 =
  result = if snap.capMicroUsd >= 0'i64: snap.capMicroUsd else: tracker.configuredMaxMicroUsd

proc canSpend*(tracker: BudgetTracker, additionalEur: float): bool {.gcsafe.} =
  ## Vérifie via le port comptable si un montant additionnel reste sous le plafond (C5.3, R36).
  if tracker.isNil or tracker.port.snapshotMicroUsd.isNil:
    result = false; return
  let conv = eurToMicroUsd(additionalEur, tracker.eurToUsdRate)
  if not conv.ok:
    result = false; return
  let snap = tracker.port.snapshotMicroUsd()
  let cap = effectiveCapMicro(tracker, snap)
  let committed = satAddInt64(satAddInt64(snap.spentMicroUsd, snap.reservedMicroUsd), snap.unknownMicroUsd)
  result = (committed < cap) and (conv.microUsd <= cap - committed)

proc reserveAttemptMicroUsd*(tracker: BudgetTracker, key: LlmAttemptKey, subgraphId: string,
                             estMicroUsd: int64): Option[LlmError] {.gcsafe.} =
  ## Réserve un montant en micro-USD sur le port comptable pour un AttemptKey explicite (C5.1, C5.3).
  if tracker.isNil or tracker.port.reserve.isNil: result = missPort(); return
  result = tracker.port.reserve(key, subgraphId, estMicroUsd)

proc reserveAttempt*(tracker: BudgetTracker, key: LlmAttemptKey, subgraphId: string,
                     worstCaseEur: float): Option[LlmError] {.gcsafe.} =
  ## Convertit worstCaseEur en micro-USD et réserve via LlmAccountingPort (C5.3, SI-15).
  if tracker.isNil or tracker.port.reserve.isNil: result = missPort(); return
  let conv = eurToMicroUsd(worstCaseEur, tracker.eurToUsdRate)
  if not conv.ok:
    result = errOpt(lekBudget, "errInvalidEstimate", "Estimated cost must be finite and >= 0"); return
  result = tracker.port.reserve(key, subgraphId, conv.microUsd)

proc releaseAttempt*(tracker: BudgetTracker, key: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
  ## Libère avant émission une réservation identifiée par AttemptKey (C5.4).
  if tracker.isNil or tracker.port.releaseBeforeSend.isNil: result = missPort(); return
  result = tracker.port.releaseBeforeSend(key, subgraphId)

proc markAttemptUnknown*(tracker: BudgetTracker, key: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
  ## Marque une tentative comme issue inconnue après émission (C5.4, AC5.2).
  if tracker.isNil or tracker.port.markUnknown.isNil: result = missPort(); return
  result = tracker.port.markUnknown(key, subgraphId)

proc buildUsageJson(actualMicroUsd: int64, actualEur: float, usage: LlmUsage, model: string): JsonNode =
  result = canonicalLlmJson(%*{"actualMicroUsd": actualMicroUsd, "estimatedCostEur": actualEur,
    "inputTokens": max(0'i64, usage.inputTokens), "model": model,
    "outputTokens": max(0'i64, usage.outputTokens), "totalTokens": max(0'i64, usage.totalTokens)})

proc commitAttempt*(tracker: BudgetTracker, key: LlmAttemptKey, subgraphId: string,
                    usage: LlmUsage, pricing: ModelPricing, model: string = ""): Option[LlmError] {.gcsafe.} =
  ## Règle une tentative réussie via LlmAccountingPort et cumule les compteurs de tokens (C5.3).
  if tracker.isNil or tracker.port.settle.isNil or tracker.port.releaseBeforeSend.isNil:
    result = missPort(); return
  if not isFiniteNonNeg(usage.estimatedCostEur):
    discard tracker.port.releaseBeforeSend(key, subgraphId)
    result = errOpt(lekBudget, "errInvalidUsageCost", "Usage estimatedCostEur must be finite and >= 0"); return
  let actualCost = if usage.estimatedCostEur > 0.0: usage.estimatedCostEur
                   else: estimateCostEur(usage.inputTokens, usage.outputTokens, pricing)
  let conv = eurToMicroUsd(actualCost, tracker.eurToUsdRate)
  if not conv.ok:
    discard tracker.port.releaseBeforeSend(key, subgraphId)
    result = errOpt(lekBudget, "errInvalidUsageCost", "Computed call cost is invalid or overflowed"); return
  let sErr = tracker.port.settle(key, subgraphId, conv.microUsd, buildUsageJson(conv.microUsd, actualCost, usage, model))
  acquire(tracker.lock)
  try:
    tracker.inputTokens = satAddInt64(tracker.inputTokens, max(0'i64, usage.inputTokens))
    tracker.outputTokens = satAddInt64(tracker.outputTokens, max(0'i64, usage.outputTokens))
  finally: release(tracker.lock)
  result = sErr

proc reserveCall*(tracker: BudgetTracker, worstCaseEur: float): BudgetReserveResult {.gcsafe.} =
  ## Compatibilité R36 : réserve un appel sans AttemptKey explicite via LlmAccountingPort (C5.3).
  if tracker.isNil or tracker.port.reserve.isNil:
    result = BudgetReserveResult(ok: false, error: missPort()); return
  let conv = eurToMicroUsd(worstCaseEur, tracker.eurToUsdRate)
  if not conv.ok:
    result = BudgetReserveResult(ok: false, error: errOpt(lekBudget, "errInvalidEstimate", "Estimated cost must be finite and >= 0")); return
  let key = LlmAttemptKey(runId: "_budget", nodeId: "_call", branch: "", attempt: tracker.nextSynthAttempt.fetchAdd(1, moRelaxed))
  let rErr = tracker.port.reserve(key, "", conv.microUsd)
  if rErr.isSome: result = BudgetReserveResult(ok: false, attemptKey: key, error: rErr); return
  acquire(tracker.lock)
  try: tracker.pendingSynth.mgetOrPut(conv.microUsd, @[]).add(key)
  finally: release(tracker.lock)
  result = BudgetReserveResult(ok: true, reservedEur: worstCaseEur, attemptKey: key, error: none(LlmError))

proc popFromBucket(t: BudgetTracker, mk: int64): Option[LlmAttemptKey] =
  if t.pendingSynth.hasKey(mk) and t.pendingSynth[mk].len > 0:
    var ks = t.pendingSynth[mk]
    let k = ks[^1]; ks.setLen(ks.len - 1)
    if ks.len == 0: t.pendingSynth.del(mk) else: t.pendingSynth[mk] = ks
    result = some(k); return
  result = none(LlmAttemptKey)

proc popPendingKey(tracker: BudgetTracker, reservedMicro: int64): Option[LlmAttemptKey] =
  acquire(tracker.lock)
  try:
    let d = popFromBucket(tracker, reservedMicro)
    if d.isSome: result = d; return
    for mk in tracker.pendingSynth.keys:
      let f = popFromBucket(tracker, mk)
      if f.isSome: result = f; return
    result = none(LlmAttemptKey)
  finally: release(tracker.lock)

proc releaseReservation*(tracker: BudgetTracker, reservedEur: float) {.gcsafe.} =
  ## Compatibilité R36 : libère une réservation créée par reserveCall via LlmAccountingPort.
  if tracker.isNil or tracker.port.releaseBeforeSend.isNil: return
  let conv = eurToMicroUsd(reservedEur, tracker.eurToUsdRate)
  if not conv.ok: return
  let kOpt = popPendingKey(tracker, conv.microUsd)
  if kOpt.isSome: discard tracker.port.releaseBeforeSend(kOpt.get(), "")

proc commitCall*(tracker: BudgetTracker, reservedEur: float, usage: LlmUsage,
                 pricing: ModelPricing): Option[LlmError] {.gcsafe.} =
  ## Compatibilité R36 : règle une réservation créée par reserveCall via LlmAccountingPort (C5.3).
  if tracker.isNil or tracker.port.settle.isNil: result = missPort(); return
  let conv = eurToMicroUsd(reservedEur, tracker.eurToUsdRate)
  let kOpt = popPendingKey(tracker, if conv.ok: conv.microUsd else: 0'i64)
  if kOpt.isNone:
    result = errOpt(lekInvalidRequest, "errAccountingMissingReservation", "No matching reservation to commit"); return
  result = commitAttempt(tracker, kOpt.get(), "", usage, pricing)

proc snapshot*(tracker: BudgetTracker): BudgetSnapshot {.gcsafe.} =
  ## Retourne une photographie atomique lue exclusivement depuis LlmAccountingPort (C5.3).
  if tracker.isNil or tracker.port.snapshotMicroUsd.isNil:
    result = BudgetSnapshot(); return
  let snap = tracker.port.snapshotMicroUsd()
  let cap = effectiveCapMicro(tracker, snap)
  let committed = satAddInt64(satAddInt64(snap.spentMicroUsd, snap.reservedMicroUsd), snap.unknownMicroUsd)
  var inTok, outTok: int64
  acquire(tracker.lock)
  try:
    inTok = tracker.inputTokens; outTok = tracker.outputTokens
  finally: release(tracker.lock)
  result = BudgetSnapshot(maxBudgetEur: microUsdToEur(cap, tracker.eurToUsdRate),
    spentEur: microUsdToEur(snap.spentMicroUsd, tracker.eurToUsdRate),
    reservedEur: microUsdToEur(snap.reservedMicroUsd, tracker.eurToUsdRate),
    remainingEur: microUsdToEur(max(0'i64, cap - committed), tracker.eurToUsdRate),
    inputTokens: inTok, outputTokens: outTok, requestCount: snap.settledCount)

proc relPreErr(p: LlmAccountingPort, k: LlmAttemptKey, s: string): Option[LlmError] {.gcsafe.} =
  if p.releaseBeforeSend.isNil: result = none(LlmError); return
  let e = p.releaseBeforeSend(k, s)
  if e.isSome:
    let x = e.get()
    let m = x.meta
    if x.code.startsWith("errEventSink") or x.code.startsWith("errNdjson") or
      (not m.isNil and m.kind == JObject and m.hasKey("runtimeErrorKind") and
       m["runtimeErrorKind"].kind == JString and m["runtimeErrorKind"].getStr() == "channel"):
      result = e; return
  result = none(LlmError)

proc executeWithAttemptAccounting*(
  budget: BudgetTracker, cfgPort: Option[LlmAccountingPort], req: LlmRequest, pricing: ModelPricing,
  cfgRetryEnabled: bool, cfgMaxRetries: int, preValidate: proc(): Option[LlmError] {.gcsafe.},
  attemptCall: proc(attemptIdx: int): tuple[res: LlmResult, postSendTimeout: bool] {.gcsafe.}
): LlmResult {.gcsafe.} =
  ## Orchestre réserve, exécution par tentative, retries de transport, markUnknown et règlement (C5.4, C5.5).
  var activePort: LlmAccountingPort
  if req.accountingPort.isSome: activePort = req.accountingPort.get()
  elif cfgPort.isSome: activePort = cfgPort.get()
  elif not budget.isNil: activePort = budget.port
  let hasPort = not activePort.reserve.isNil

  let preErr = preValidate()
  if preErr.isSome:
    if hasPort and req.preReservedAttempt0 and req.attemptKey.isSome:
      let sErr = relPreErr(activePort, req.attemptKey.get(), req.subgraphId)
      if sErr.isSome: result = llmErr(sErr.get()); return
    result = llmErr(preErr.get()); return

  let rate = if not budget.isNil: budget.eurToUsdRate else: DefaultEurToUsdRate
  var estMicro = 0'i64
  if hasPort:
    let estConv = eurToMicroUsd(estimateRequestWorstCase(req, pricing).worstEur, rate)
    if not estConv.ok:
      if req.preReservedAttempt0 and req.attemptKey.isSome:
        let sErr = relPreErr(activePort, req.attemptKey.get(), req.subgraphId)
        if sErr.isSome: result = llmErr(sErr.get()); return
      result = llmErr(makeLlmError(lekBudget, "errInvalidEstimate", "Estimated cost must be finite and >= 0")); return
    estMicro = estConv.microUsd

  let baseKey = if req.attemptKey.isSome: req.attemptKey.get()
                else: LlmAttemptKey(runId: "_llm", nodeId: "_call", branch: "", attempt: gLlmAttemptSeq.fetchAdd(1, moRelaxed))
  let retryOn = if req.retryEnabled.isSome: req.retryEnabled.get() else: cfgRetryEnabled
  let maxRetries = if retryOn: max(0, cfgMaxRetries) else: 0

  for retryIdx in 0 .. maxRetries:
    let attKey = LlmAttemptKey(runId: baseKey.runId, nodeId: baseKey.nodeId, branch: baseKey.branch, attempt: baseKey.attempt + retryIdx)
    if hasPort and not (retryIdx == 0 and req.preReservedAttempt0):
      let rErr = activePort.reserve(attKey, req.subgraphId, estMicro)
      if rErr.isSome: result = llmErr(rErr.get()); return

    var callOut: tuple[res: LlmResult, postSendTimeout: bool]
    try: callOut = attemptCall(retryIdx)
    except CatchableError as e:
      if not activePort.releaseBeforeSend.isNil: discard activePort.releaseBeforeSend(attKey, req.subgraphId)
      raise e
    if callOut.res.ok:
      var resp = callOut.res.response
      if hasPort:
        let rawEur = resp.usage.estimatedCostEur
        let actualEur = if rawEur > 0.0: rawEur else: estimateCostEur(resp.usage.inputTokens, resp.usage.outputTokens, pricing)
        let actConv = if isFiniteNonNeg(rawEur) and isFiniteNonNeg(actualEur): eurToMicroUsd(actualEur, rate) else: (false, 0'i64)
        if not actConv.ok:
          let sErr = relPreErr(activePort, attKey, req.subgraphId)
          if sErr.isSome: result = llmErr(sErr.get()); return
          result = llmErr(makeLlmError(lekBudget, "errInvalidUsageCost", "Computed call cost is invalid or overflowed")); return
        resp.usage.estimatedCostEur = actualEur
        if not activePort.settle.isNil:
          let sErr = activePort.settle(attKey, req.subgraphId, actConv.microUsd, buildUsageJson(actConv.microUsd, actualEur, resp.usage, resp.model))
          if not budget.isNil:
            acquire(budget.lock)
            try:
              budget.inputTokens = satAddInt64(budget.inputTokens, max(0'i64, resp.usage.inputTokens))
              budget.outputTokens = satAddInt64(budget.outputTokens, max(0'i64, resp.usage.outputTokens))
            finally: release(budget.lock)
          if sErr.isSome: result = llmErr(sErr.get()); return
      result = llmOk(resp); return

    let err = if callOut.res.error.isSome: callOut.res.error.get()
              else: makeLlmError(lekProvider, "errLlmFailed", "LLM call failed")
    if hasPort:
      let pErr = if callOut.postSendTimeout and not activePort.markUnknown.isNil: activePort.markUnknown(attKey, req.subgraphId)
                 elif not activePort.releaseBeforeSend.isNil: activePort.releaseBeforeSend(attKey, req.subgraphId)
                 else: none(LlmError)
      if pErr.isSome: result = llmErr(pErr.get()); return
    # J03/C4.3
    let canRetry = (not callOut.postSendTimeout) and (err.retryable or (err.kind in {lekTimeout, lekNetwork, lekRateLimit}) or (err.kind == lekHttp and err.httpStatus >= 500))
    if canRetry and retryIdx < maxRetries: continue
    result = llmErr(err); return
