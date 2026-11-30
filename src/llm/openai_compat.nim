## Façade client LLM OpenAI-compat (HTTP + streaming) et réexport codecs (I1, R36, R37, C11.3, SI-21).
import std/[json, options, strutils]
import ./[types, keys, budget, openai_codec, openai_sse]

export openai_codec, openai_sse

proc invokeOpenAi(cfg: OpenAiCompatConfig, effectiveModel, effectiveBase: string,
                  effectiveBudget: BudgetTracker, transport: HttpTransport,
                  allSecrets: seq[string], req: LlmRequest, onChunk: LlmChunkProc,
                  streaming: bool): LlmResult {.gcsafe.} =
  let callModel = if req.model.len > 0: req.model else: effectiveModel
  let effectivePricing = if cfg.pricing.isSome: cfg.pricing.get() else: pricingForModel(callModel)
  let bodyJson = buildOpenAiRequestBody(req, callModel, streaming)
  var hdrs: seq[HttpHeaderPair] = @[(key: "Content-Type", value: "application/json")]
  if not cfg.apiKey.isEmpty:
    hdrs.add((key: "Authorization", value: "Bearer " & cfg.apiKey.unsafeReveal()))
  let reqTimeout = if req.timeoutMs > 0: req.timeoutMs
                   elif cfg.timeoutMs > 0: cfg.timeoutMs
                   else: 60000
  let httpReq = HttpRequest(
    httpMethod: "POST",
    url: effectiveBase & "/chat/completions",
    headers: hdrs,
    body: $bodyJson,
    timeoutMs: reqTimeout
  )

  result = executeWithAttemptAccounting(
    effectiveBudget,
    cfg.accountingPort,
    req,
    effectivePricing,
    cfg.retryEnabled,
    cfg.maxTransportRetries,
    preValidate = proc(): Option[LlmError] {.gcsafe.} =
      if (not cfg.allowUnauthenticated) and cfg.apiKey.isEmpty:
        result = some(makeLlmError(lekAuth, "errMissingOpenAiApiKey", "OpenAI-compatible API key must not be empty"))
      elif callModel.len == 0:
        result = some(makeLlmError(lekInvalidRequest, "errMissingModel", "Model name must not be empty"))
      elif effectiveBase.len == 0:
        result = some(makeLlmError(lekInvalidRequest, "errMissingBaseUrl", "Base URL must not be empty"))
      else:
        result = none(LlmError)
    ,
    attemptCall = proc(attemptIdx: int): tuple[res: LlmResult, postSendTimeout: bool] {.gcsafe.} =
      discard attemptIdx
      let httpRes = transport.send(httpReq)
      if not httpRes.ok:
        var err = if httpRes.error.isSome: httpRes.error.get()
                  else: makeLlmError(lekNetwork, "errOpenAiTransport", "HTTP transport failed")
        err.message = redactSecrets(err.message, allSecrets)
        result = (res: llmErr(err), postSendTimeout: err.kind == lekTimeout)
        return
      if httpRes.response.statusCode < 200 or httpRes.response.statusCode >= 300:
        result = (res: llmErr(mapOpenAiHttpError(httpRes.response.statusCode, httpRes.response.body, allSecrets)),
                  postSendTimeout: false)
        return
      let parsedRes = if streaming:
                        parseOpenAiSseBody(httpRes.response.body, callModel, onChunk, allSecrets)
                      else:
                        parseOpenAiResponse(httpRes.response.body, callModel, allSecrets)
      result = (res: parsedRes, postSendTimeout: false)
  )

proc newOpenAiCompatibleLlmClient*(cfg: OpenAiCompatConfig): LlmClient =
  ## Construit un client LLM compatible OpenAI protégé par BudgetTracker < 10 EUR (I1, R36, R37).
  let effectiveModel = if cfg.model.len > 0: cfg.model else: "gpt-4o-mini"
  let rawBase = if cfg.baseUrl.len > 0: cfg.baseUrl else: "https://api.openai.com/v1"
  let effectiveBase = rawBase.strip(leading = false, trailing = true, chars = {'/'})
  let effectiveTransport = if cfg.transport.isSome: cfg.transport.get() else: defaultHttpTransport()
  let effectiveBudget = if not cfg.budget.isNil:
                          cfg.budget
                        else:
                          newBudgetTracker(DefaultMaxBudgetEur).tracker

  var allSecrets: seq[string] = @[]
  if not cfg.apiKey.isEmpty:
    allSecrets.add(cfg.apiKey.unsafeReveal())
  for s in cfg.extraSecrets:
    if s.len > 0:
      allSecrets.add(s)

  let localCfg = cfg
  result = LlmClient(
    kind: lpOpenAiCompat,
    model: effectiveModel,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      result = invokeOpenAi(
        localCfg, effectiveModel, effectiveBase, effectiveBudget,
        effectiveTransport, allSecrets, req, nil, streaming = false
      )
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      result = invokeOpenAi(
        localCfg, effectiveModel, effectiveBase, effectiveBudget,
        effectiveTransport, allSecrets, req, onChunk, streaming = true
      )
  )
