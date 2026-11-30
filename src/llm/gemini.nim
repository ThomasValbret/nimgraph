## Façade client LLM Gemini (HTTP + streaming) et réexport codecs (I1, R36, R37, C11.3, SI-21).
import std/[json, options, strutils]
import ./[types, keys, budget, gemini_codec]

export gemini_codec

proc invokeGemini(cfg: GeminiConfig, effectiveModel, effectiveBase: string,
                  effectiveBudget: BudgetTracker, transport: HttpTransport,
                  allSecrets: seq[string], req: LlmRequest, onChunk: LlmChunkProc,
                  streaming: bool): LlmResult {.gcsafe.} =
  let callModel = if req.model.len > 0: req.model else: effectiveModel
  let effectivePricing = if cfg.pricing.isSome: cfg.pricing.get() else: pricingForModel(callModel)
  let bodyJson = buildGeminiRequestBody(req)
  let endpoint = if streaming:
                   effectiveBase & "/models/" & callModel & ":streamGenerateContent?alt=sse"
                 else:
                   effectiveBase & "/models/" & callModel & ":generateContent"
  let reqTimeout = if req.timeoutMs > 0: req.timeoutMs
                   elif cfg.timeoutMs > 0: cfg.timeoutMs
                   else: 60000
  let httpReq = HttpRequest(
    httpMethod: "POST",
    url: endpoint,
    headers: @[
      (key: "Content-Type", value: "application/json"),
      (key: "x-goog-api-key", value: cfg.apiKey.unsafeReveal())
    ],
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
      if cfg.apiKey.isEmpty:
        result = some(makeLlmError(lekAuth, "errMissingGeminiApiKey", "Gemini API key must not be empty"))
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
                  else: makeLlmError(lekNetwork, "errGeminiTransport", "HTTP transport failed")
        err.message = redactSecrets(err.message, allSecrets)
        result = (res: llmErr(err), postSendTimeout: err.kind == lekTimeout)
        return
      if httpRes.response.statusCode < 200 or httpRes.response.statusCode >= 300:
        result = (res: llmErr(mapGeminiHttpError(httpRes.response.statusCode, httpRes.response.body, allSecrets)),
                  postSendTimeout: false)
        return
      let parsedRes = if streaming:
                        parseGeminiSseBody(httpRes.response.body, callModel, onChunk, allSecrets)
                      else:
                        parseGeminiResponse(httpRes.response.body, callModel, allSecrets)
      result = (res: parsedRes, postSendTimeout: false)
  )

proc newGeminiLlmClient*(cfg: GeminiConfig): LlmClient =
  ## Construit un client LLM Gemini v1beta protégé par BudgetTracker < 10 EUR (I1, R36, R37).
  let effectiveModel = if cfg.model.len > 0: cfg.model else: "gemini-3.8-flash"
  let rawBase = if cfg.baseUrl.len > 0:
                  cfg.baseUrl
                else:
                  "https://generativelanguage.googleapis.com/v1beta"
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
    kind: lpGemini,
    model: effectiveModel,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      result = invokeGemini(
        localCfg, effectiveModel, effectiveBase, effectiveBudget,
        effectiveTransport, allSecrets, req, nil, streaming = false
      )
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      result = invokeGemini(
        localCfg, effectiveModel, effectiveBase, effectiveBudget,
        effectiveTransport, allSecrets, req, onChunk, streaming = true
      )
  )
