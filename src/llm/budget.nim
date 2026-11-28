## Garde budgétaire thread-safe strictement inférieure à 10 EUR (R36, SPEC 8.3, SPEC 14 Q4).
import std/[locks, math, options, strutils, json]
import ./types

const
  HardCeilingEur* = 10.0
  DefaultMaxBudgetEur* = 1.0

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
    maxBudgetEur: float
    spentEur: float
    reservedEur: float
    inputTokens: int64
    outputTokens: int64
    requestCount: int

  BudgetTracker* = ref BudgetTrackerObj

  BudgetInitResult* = object
    ok*: bool
    tracker*: BudgetTracker
    error*: Option[LlmError]

  BudgetReserveResult* = object
    ok*: bool
    reservedEur*: float
    error*: Option[LlmError]

proc `=destroy`(b: BudgetTrackerObj) =
  if b.initialized:
    deinitLock(b.lock)

proc isFiniteNonNeg(v: float): bool =
  let c = classify(v)
  result = (c notin {fcNan, fcInf, fcNegInf}) and (v >= 0.0)

proc newBudgetTracker*(maxBudgetEur: float = DefaultMaxBudgetEur): BudgetInitResult =
  ## Crée un BudgetTracker thread-safe avec plafond strict < 10.0 EUR (R36).
  let c = classify(maxBudgetEur)
  if c in {fcNan, fcInf, fcNegInf} or maxBudgetEur <= 0.0 or maxBudgetEur >= HardCeilingEur:
    result = BudgetInitResult(
      ok: false,
      tracker: nil,
      error: some(makeLlmError(
        lekBudget,
        "errInvalidBudgetCap",
        "Budget cap must be > 0.0 and strictly < 10.0 EUR"
      ))
    )
    return

  var t = BudgetTracker(
    maxBudgetEur: maxBudgetEur,
    spentEur: 0.0,
    reservedEur: 0.0,
    inputTokens: 0'i64,
    outputTokens: 0'i64,
    requestCount: 0
  )
  initLock(t.lock)
  t.initialized = true
  result = BudgetInitResult(
    ok: true,
    tracker: t,
    error: none(LlmError)
  )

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
  ## Estime le coût en EUR à partir des compteurs de tokens et de la tarification (échec fermé Inf si dépassement).
  if not isFiniteNonNeg(pricing.inputEurPerMillion) or not isFiniteNonNeg(pricing.outputEurPerMillion):
    result = Inf
    return
  let safeIn = if inputTokens > 0'i64: inputTokens else: 0'i64
  let safeOut = if outputTokens > 0'i64: outputTokens else: 0'i64
  let raw = (float(safeIn) / 1_000_000.0) * pricing.inputEurPerMillion +
            (float(safeOut) / 1_000_000.0) * pricing.outputEurPerMillion
  if isFiniteNonNeg(raw):
    result = raw
  else:
    result = Inf

proc estimateRequestWorstCase*(req: LlmRequest, pricing: ModelPricing): tuple[estInput: int64, estOutput: int64, worstEur: float] =
  ## Calcule une estimation conservatrice pire-cas avant appel réseau (R36).
  var totalChars = req.systemPrompt.len
  for msg in req.messages:
    totalChars = totalChars + msg.content.len + msg.name.len + msg.toolCallId.len
    for tc in msg.toolCalls:
      totalChars = totalChars + tc.id.len + tc.name.len
      if not tc.arguments.isNil:
        totalChars = totalChars + ($tc.arguments).len
  for tool in req.tools:
    totalChars = totalChars + tool.name.len + tool.description.len
    if not tool.parameters.isNil:
      totalChars = totalChars + ($tool.parameters).len
  if not req.responseSchema.isNil:
    totalChars = totalChars + ($req.responseSchema).len

  let estIn = max(1'i64, int64(totalChars div 3) + 64'i64)
  let estOut = if req.maxTokens.isSome and req.maxTokens.get() > 0:
                 int64(req.maxTokens.get())
               else:
                 2048'i64
  let worst = estimateCostEur(estIn, estOut, pricing)
  result = (estInput: estIn, estOutput: estOut, worstEur: worst)

proc canSpend*(tracker: BudgetTracker, additionalEur: float): bool {.gcsafe.} =
  ## Vérifie si un montant additionnel reste sous le plafond budgétaire (R36).
  if tracker.isNil or not isFiniteNonNeg(additionalEur):
    result = false
    return
  acquire(tracker.lock)
  try:
    let projected = tracker.spentEur + tracker.reservedEur
    if projected >= tracker.maxBudgetEur:
      result = false
    else:
      result = (projected + additionalEur) <= tracker.maxBudgetEur
  finally:
    release(tracker.lock)

proc reserveCall*(tracker: BudgetTracker, worstCaseEur: float): BudgetReserveResult {.gcsafe.} =
  ## Réserve atomiquement le budget pire-cas avant exécution d'un appel LLM (R36).
  if tracker.isNil:
    result = BudgetReserveResult(
      ok: false,
      reservedEur: 0.0,
      error: some(makeLlmError(lekBudget, "errMissingBudgetTracker", "BudgetTracker must not be nil"))
    )
    return
  if not isFiniteNonNeg(worstCaseEur):
    result = BudgetReserveResult(
      ok: false,
      reservedEur: 0.0,
      error: some(makeLlmError(lekBudget, "errInvalidEstimate", "Estimated cost must be finite and >= 0"))
    )
    return

  acquire(tracker.lock)
  try:
    let committed = tracker.spentEur + tracker.reservedEur
    if committed >= tracker.maxBudgetEur or (committed + worstCaseEur) > tracker.maxBudgetEur:
      result = BudgetReserveResult(
        ok: false,
        reservedEur: 0.0,
        error: some(makeLlmError(
          lekBudget,
          "errBudgetExceeded",
          "LLM budget cap exceeded (" & $committed & " + " & $worstCaseEur & " > " & $tracker.maxBudgetEur & " EUR)"
        ))
      )
    else:
      tracker.reservedEur = tracker.reservedEur + worstCaseEur
      result = BudgetReserveResult(
        ok: true,
        reservedEur: worstCaseEur,
        error: none(LlmError)
      )
  finally:
    release(tracker.lock)

proc releaseReservation*(tracker: BudgetTracker, reservedEur: float) {.gcsafe.} =
  ## Libère une réservation après un appel échoué ou annulé.
  if tracker.isNil or not isFiniteNonNeg(reservedEur):
    return
  acquire(tracker.lock)
  try:
    tracker.reservedEur = max(0.0, tracker.reservedEur - reservedEur)
  finally:
    release(tracker.lock)

proc commitCall*(tracker: BudgetTracker, reservedEur: float, usage: LlmUsage,
                 pricing: ModelPricing): Option[LlmError] {.gcsafe.} =
  ## Réconcilie une réservation avec la consommation réelle d'un appel réussi (R36).
  if tracker.isNil:
    result = some(makeLlmError(lekBudget, "errMissingBudgetTracker", "BudgetTracker must not be nil"))
    return
  if not isFiniteNonNeg(usage.estimatedCostEur):
    releaseReservation(tracker, reservedEur)
    result = some(makeLlmError(lekBudget, "errInvalidUsageCost", "Usage estimatedCostEur must be finite and >= 0"))
    return
  let actualCost = if usage.estimatedCostEur > 0.0:
                     usage.estimatedCostEur
                   else:
                     estimateCostEur(usage.inputTokens, usage.outputTokens, pricing)
  if not isFiniteNonNeg(actualCost):
    releaseReservation(tracker, reservedEur)
    result = some(makeLlmError(lekBudget, "errInvalidUsageCost", "Computed call cost is invalid or overflowed"))
    return

  acquire(tracker.lock)
  try:
    let releaseAmt = if isFiniteNonNeg(reservedEur): reservedEur else: 0.0
    tracker.reservedEur = max(0.0, tracker.reservedEur - releaseAmt)
    let nextSpent = tracker.spentEur + actualCost
    if not isFiniteNonNeg(nextSpent):
      result = some(makeLlmError(lekBudget, "errInvalidUsageCost", "Accumulated spend overflowed"))
      return
    tracker.spentEur = nextSpent
    tracker.inputTokens = satAddInt64(tracker.inputTokens, max(0'i64, usage.inputTokens))
    tracker.outputTokens = satAddInt64(tracker.outputTokens, max(0'i64, usage.outputTokens))
    if tracker.requestCount < high(int):
      tracker.requestCount = tracker.requestCount + 1
    if tracker.spentEur > tracker.maxBudgetEur:
      result = some(makeLlmError(
        lekBudget,
        "errBudgetExceeded",
        "Actual spend exceeded budget cap (" & $tracker.spentEur & " > " & $tracker.maxBudgetEur & " EUR)"
      ))
    else:
      result = none(LlmError)
  finally:
    release(tracker.lock)

proc snapshot*(tracker: BudgetTracker): BudgetSnapshot {.gcsafe.} =
  ## Retourne une photographie atomique des compteurs budgétaires (R36).
  if tracker.isNil:
    result = BudgetSnapshot()
    return
  acquire(tracker.lock)
  try:
    let remaining = max(0.0, tracker.maxBudgetEur - (tracker.spentEur + tracker.reservedEur))
    result = BudgetSnapshot(
      maxBudgetEur: tracker.maxBudgetEur,
      spentEur: tracker.spentEur,
      reservedEur: tracker.reservedEur,
      remainingEur: remaining,
      inputTokens: tracker.inputTokens,
      outputTokens: tracker.outputTokens,
      requestCount: tracker.requestCount
    )
  finally:
    release(tracker.lock)
