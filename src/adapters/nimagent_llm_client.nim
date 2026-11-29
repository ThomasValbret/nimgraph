## Adaptateur nimagentLlmClient : un agent nimagent derrière un LlmClient/ncLlm, comptabilité par le mécanisme standard (C12.1, C12.3, C12.4, C12.5, C12.6, C5.4).
import std/[json, options, strutils]
import ../llm/[types, budget]
import ./nimagent_ports

type
  NimagentRunStatus* = enum
    nrsCompleted = "completed"
    nrsPartial = "partial"
    nrsBlocked = "blocked"
    nrsSuspended = "suspended"
    nrsFailed = "failed"

  NimagentRunRequest* = object
    model*: string
    systemPrompt*: string
    prompt*: string
    messages*: seq[LlmMessage]
    maxTokens*: Option[int]
    timeoutMs*: int
    attemptKey*: Option[LlmAttemptKey]  ## permet de corréler l'usage au registre nimFactory (AC12.3)
    confirm*: ConfirmationHook

  NimagentRunOutcome* = object
    status*: NimagentRunStatus
    text*: string
    code*: string
    message*: string
    model*: string
    usage*: NimagentUsage
    denial*: Option[NimagentDenial]
    outcomeUnknown*: bool  ## effet émis, issue inconnue (J03, C5.4)

  NimagentAgentPort* = object
    run*: proc(req: NimagentRunRequest): NimagentRunOutcome {.gcsafe.}

  NimagentLlmConfig* = object
    agent*: NimagentAgentPort
    model*: string
    confirm*: ConfirmationHook
    budget*: BudgetTracker
    accountingPort*: Option[LlmAccountingPort]
    retryEnabled*: bool = false  ## C5.5 : retries de transport désactivés par défaut, l'agent gère les siens
    maxTransportRetries*: int = 0

proc promptOf(req: LlmRequest): string =
  for i in countdown(req.messages.high, 0):
    if req.messages[i].role == lrUser and req.messages[i].content.strip().len > 0:
      return req.messages[i].content
  for i in countdown(req.messages.high, 0):
    if req.messages[i].content.strip().len > 0:
      return req.messages[i].content
  result = ""

proc nimagentMeta(o: NimagentRunOutcome): JsonNode =
  var inner = %*{"status": $o.status, "sourceCode": o.code}
  if o.denial.isSome:
    inner["denial"] = denialToJson(o.denial.get())
  result = %*{"nimagent": inner}

proc usedProvider(o: NimagentRunOutcome): bool =
  result = o.outcomeUnknown or (o.status != nrsBlocked and o.usage.reported and
    (o.usage.inputTokens > 0 or o.usage.outputTokens > 0))

proc outcomeToResult(o: NimagentRunOutcome, effModel: string,
                     accountingActive: bool): tuple[res: LlmResult, postSendTimeout: bool] =
  let post = usedProvider(o)
  let meta = nimagentMeta(o)
  if o.denial.isSome:
    let d = o.denial.get()
    result = (llmErr(makeLlmError(lekInvalidRequest, denialCode(d.kind), d.reason, meta = meta)), post)
    return
  case o.status
  of nrsBlocked:
    let msg = if o.message.len > 0: o.message else: "Inference blocked by nimagent policy"
    result = (llmErr(makeLlmError(lekInvalidRequest, "errNimagentBlocked", msg, meta = meta)), false)
  of nrsSuspended:
    let msg = if o.message.len > 0: o.message else: "nimagent run suspended"
    result = (llmErr(makeLlmError(lekProvider, "errNimagentSuspended", msg, meta = meta)), post)
  of nrsFailed:
    let msg = if o.message.len > 0: o.message else: "nimagent run failed"
    if o.outcomeUnknown:
      result = (llmErr(makeLlmError(lekTimeout, "errNimagentOutcomeUnknown", msg, meta = meta)), true)
    else:
      result = (llmErr(makeLlmError(lekProvider, "errNimagentFailed", msg, meta = meta)), post)
  of nrsCompleted, nrsPartial:
    if accountingActive and not o.usage.reported:
      # C5.2 : un usage non rapporté n'est pas un zéro ; pas d'estimation devinée, issue laissée inconnue
      result = (llmErr(makeLlmError(lekBudget, "errNimagentUsageUnreported",
        "nimagent run completed without reported usage", meta = meta)), true)
      return
    let inTok = max(0'i64, o.usage.inputTokens)
    let outTok = max(0'i64, o.usage.outputTokens)
    let cost = if o.usage.costEur.isSome: o.usage.costEur.get() else: 0.0
    result = (llmOk(LlmResponse(
      model: if o.model.len > 0: o.model else: effModel,
      content: o.text,
      finishReason: if o.status == nrsPartial: "length" else: "stop",
      usage: LlmUsage(inputTokens: inTok, outputTokens: outTok,
                      totalTokens: satAddInt64(inTok, outTok), estimatedCostEur: cost),
      rawMeta: meta
    )), false)

proc generateVia(cfg: NimagentLlmConfig, hook: ConfirmationHook, req: LlmRequest): LlmResult =
  let effModel = if req.model.len > 0: req.model else: cfg.model
  let pricing = pricingForModel(effModel)
  let accountingActive = req.accountingPort.isSome or cfg.accountingPort.isSome or not cfg.budget.isNil
  result = executeWithAttemptAccounting(
    cfg.budget, cfg.accountingPort, req, pricing, cfg.retryEnabled, cfg.maxTransportRetries,
    preValidate = proc(): Option[LlmError] {.gcsafe.} =
      if cfg.agent.run.isNil:
        result = some(makeLlmError(lekInvalidRequest, "errNimagentNoAgent", "nimagent agent port is not configured"))
      elif promptOf(req).len == 0:
        result = some(makeLlmError(lekInvalidRequest, "errNimagentEmptyPrompt", "Request carries no prompt text"))
      else:
        result = none(LlmError)
    ,
    attemptCall = proc(attemptIdx: int): tuple[res: LlmResult, postSendTimeout: bool] {.gcsafe.} =
      var key = none(LlmAttemptKey)
      if req.attemptKey.isSome:
        var k = req.attemptKey.get()
        k.attempt = k.attempt + attemptIdx
        key = some(k)
      let runReq = NimagentRunRequest(
        model: effModel, systemPrompt: req.systemPrompt, prompt: promptOf(req),
        messages: req.messages, maxTokens: req.maxTokens, timeoutMs: req.timeoutMs,
        attemptKey: key, confirm: hook)
      try:
        result = outcomeToResult(cfg.agent.run(runReq), effModel, accountingActive)
      except CatchableError as e:
        # issue opaque après émission possible : inconnue plutôt que nulle (J03)
        result = (llmErr(makeLlmError(lekProvider, "errNimagentAgentException",
          "nimagent agent raised: " & e.msg)), true)
  )

proc newNimagentLlmClient*(cfg: NimagentLlmConfig): LlmClient =
  ## Construit un LlmClient adossé à un agent nimagent ; usages vers l'AccountingSink via le port standard (C12.1, C12.4).
  let captured = cfg
  let hook = wrapConfirmation(cfg.confirm)
  result = LlmClient(
    kind: lpOpenAiCompat,
    model: cfg.model,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      result = generateVia(captured, hook, req)
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      result = generateVia(captured, hook, req)
      if result.ok and not onChunk.isNil and result.response.content.len > 0:
        onChunk(result.response.content)
  )
