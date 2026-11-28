## Client LLM compatible OpenAI (/v1/chat/completions) avec streaming SSE et garde budgétaire (I1, R36, R37, SPEC 8.3).
import std/[json, options, strutils, algorithm, tables]
import ./[types, keys, budget]

type
  OpenAiCompatConfig* = object
    apiKey*: SecretValue
    model*: string
    baseUrl*: string
    timeoutMs*: int
    allowUnauthenticated*: bool
    budget*: BudgetTracker
    pricing*: Option[ModelPricing]
    transport*: Option[HttpTransport]
    extraSecrets*: seq[string]

  StreamToolBuilder = object
    index: int64
    id: string
    name: string
    argumentsRaw: string
    hasFunction: bool

proc buildOpenAiRequestBody*(req: LlmRequest, effectiveModel: string, streaming: bool): JsonNode =
  ## Construit le corps JSON /chat/completions compatible OpenAI (SPEC 8.3).
  var body = newJObject()
  body["model"] = %effectiveModel
  body["stream"] = %streaming

  var msgs = newJArray()
  if req.systemPrompt.len > 0:
    msgs.add(%*{"role": "system", "content": req.systemPrompt})
  for msg in req.messages:
    case msg.role
    of lrSystem:
      msgs.add(%*{"role": "system", "content": msg.content})
    of lrUser:
      msgs.add(%*{"role": "user", "content": msg.content})
    of lrAssistant:
      var m = newJObject()
      m["role"] = %"assistant"
      m["content"] = %msg.content
      if msg.toolCalls.len > 0:
        var tcs = newJArray()
        for tc in msg.toolCalls:
          let argsStr = if tc.arguments.isNil: "{}" else: $tc.arguments
          tcs.add(%*{
            "id": tc.id,
            "type": "function",
            "function": {
              "name": tc.name,
              "arguments": argsStr
            }
          })
        m["tool_calls"] = tcs
      msgs.add(m)
    of lrTool:
      var m = newJObject()
      m["role"] = %"tool"
      m["content"] = %msg.content
      if msg.toolCallId.len > 0:
        m["tool_call_id"] = %msg.toolCallId
      if msg.name.len > 0:
        m["name"] = %msg.name
      msgs.add(m)
  body["messages"] = msgs

  if req.tools.len > 0:
    var toolsArr = newJArray()
    for t in req.tools:
      let paramsNode = normalizeRootToolSchema(t.parameters)
      toolsArr.add(%*{
        "type": "function",
        "function": {
          "name": t.name,
          "description": t.description,
          "parameters": paramsNode
        }
      })
    body["tools"] = toolsArr

  if req.temperature.isSome:
    body["temperature"] = %req.temperature.get()
  if req.maxTokens.isSome:
    body["max_tokens"] = %req.maxTokens.get()
  if not req.responseSchema.isNil and req.responseSchema.kind != JNull:
    body["response_format"] = %*{
      "type": "json_schema",
      "json_schema": {
        "name": "response",
        "schema": normalizeToolSchema(req.responseSchema)
      }
    }
  result = body

proc parseOpenAiUsage(node: JsonNode): tuple[ok: bool, usage: LlmUsage, err: Option[LlmError]] =
  var u = LlmUsage()
  if not node.isNil and node.kind == JObject and node.hasKey("usage") and
     node["usage"].kind == JObject:
    let un = node["usage"]
    if un.hasKey("prompt_tokens") and un["prompt_tokens"].kind == JInt:
      u.inputTokens = un["prompt_tokens"].getBiggestInt()
      if u.inputTokens < 0'i64:
        result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsageTokens", "OpenAI prompt_tokens must be >= 0")))
        return
    if un.hasKey("completion_tokens") and un["completion_tokens"].kind == JInt:
      u.outputTokens = un["completion_tokens"].getBiggestInt()
      if u.outputTokens < 0'i64:
        result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsageTokens", "OpenAI completion_tokens must be >= 0")))
        return
    if un.hasKey("total_tokens") and un["total_tokens"].kind == JInt:
      u.totalTokens = un["total_tokens"].getBiggestInt()
      if u.totalTokens < 0'i64:
        result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsageTokens", "OpenAI total_tokens must be >= 0")))
        return
    else:
      if u.inputTokens > high(int64) - u.outputTokens:
        result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsageTokens", "OpenAI usage token sum overflowed int64")))
        return
      u.totalTokens = u.inputTokens + u.outputTokens
  result = (true, u, none(LlmError))

proc mapOpenAiHttpError(statusCode: int, rawBody: string, secrets: seq[string]): LlmError =
  let safeMsg = redactSecrets(rawBody, secrets)
  if statusCode == 401 or statusCode == 403:
    result = makeLlmError(lekAuth, "errOpenAiAuth", safeMsg, statusCode, retryable = false)
  elif statusCode == 429:
    result = makeLlmError(lekRateLimit, "errOpenAiRateLimit", safeMsg, statusCode, retryable = true)
  elif statusCode == 404:
    result = makeLlmError(lekNotFound, "errOpenAiNotFound", safeMsg, statusCode, retryable = false)
  elif statusCode == 400 or statusCode == 422:
    result = makeLlmError(lekInvalidRequest, "errOpenAiBadRequest", safeMsg, statusCode, retryable = false)
  elif statusCode >= 500:
    result = makeLlmError(lekHttp, "errOpenAiServerError", safeMsg, statusCode, retryable = true)
  else:
    result = makeLlmError(lekHttp, "errOpenAiHttpError", safeMsg, statusCode, retryable = false)

proc parseToolArgumentsStrict(rawArgs: string, secrets: seq[string]): tuple[ok: bool, node: JsonNode, err: Option[LlmError]] =
  let trimmed = rawArgs.strip()
  if trimmed.len == 0:
    result = (true, newJObject(), none(LlmError))
    return
  try:
    let parsed = parseJson(trimmed)
    if parsed.kind != JObject:
      result = (false, newJNull(), some(makeLlmError(
        lekParse,
        "errOpenAiInvalidToolArgs",
        "tool_call arguments must decode to a JSON object"
      )))
      return
    result = (true, parsed, none(LlmError))
  except JsonParsingError as e:
    result = (false, newJNull(), some(makeLlmError(
      lekParse,
      "errOpenAiInvalidToolArgs",
      redactSecrets(e.msg, secrets)
    )))

proc parseOpenAiResponse*(rawBody, effectiveModel: string,
                          secrets: openArray[string] = []): LlmResult =
  ## Parse une réponse JSON OpenAI-compatible en mode fermé avec caviardage (R37, SPEC 8.3).
  let secList = @secrets
  var parsed: JsonNode = nil
  try:
    parsed = parseJson(rawBody)
  except JsonParsingError as e:
    result = llmErr(makeLlmError(lekParse, "errOpenAiJsonParse", redactSecrets(e.msg, secList)))
    return

  if parsed.isNil or parsed.kind != JObject:
    result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidJson", "Response must be a JSON object"))
    return
  if parsed.hasKey("error"):
    result = llmErr(makeLlmError(lekProvider, "errOpenAiApiError", redactSecrets($parsed["error"], secList)))
    return
  if not parsed.hasKey("choices") or parsed["choices"].kind != JArray or parsed["choices"].len == 0:
    result = llmErr(makeLlmError(lekParse, "errOpenAiMissingChoices", "Response missing non-empty choices array"))
    return

  let choice = parsed["choices"][0]
  if choice.kind != JObject or not choice.hasKey("message") or choice["message"].kind != JObject:
    result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidChoice", "Choice missing message object"))
    return

  let msg = choice["message"]
  var content = ""
  if msg.hasKey("content"):
    if msg["content"].kind == JString:
      content = msg["content"].getStr()
    elif msg["content"].kind == JArray:
      var parts: seq[string] = @[]
      for part in msg["content"].items:
        if part.kind == JObject and part.hasKey("text") and part["text"].kind == JString:
          parts.add(part["text"].getStr())
      content = parts.join("")
  let finishReason = if choice.hasKey("finish_reason") and choice["finish_reason"].kind == JString:
                       choice["finish_reason"].getStr()
                     else:
                       "stop"

  var calls: seq[LlmToolCall] = @[]
  if msg.hasKey("tool_calls") and msg["tool_calls"].kind != JNull:
    if msg["tool_calls"].kind != JArray:
      result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidToolCall", "OpenAI tool_calls must be a JSON array"))
      return
    for tcNode in msg["tool_calls"].items:
      if tcNode.kind != JObject or not tcNode.hasKey("function") or tcNode["function"].kind != JObject:
        result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidToolCall", "Malformed tool_call object"))
        return
      let fn = tcNode["function"]
      if tcNode.hasKey("id") and tcNode["id"].kind != JNull and tcNode["id"].kind != JString:
        result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidToolCall", "tool_call id must be a string"))
        return
      if fn.hasKey("name") and fn["name"].kind != JNull and fn["name"].kind != JString:
        result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidToolCall", "tool_call function.name must be a string"))
        return
      let tcId = if tcNode.hasKey("id") and tcNode["id"].kind == JString: tcNode["id"].getStr() else: ""
      let tcName = if fn.hasKey("name") and fn["name"].kind == JString: fn["name"].getStr() else: ""
      var argsNode = newJObject()
      if fn.hasKey("arguments") and fn["arguments"].kind != JNull:
        if fn["arguments"].kind == JString:
          let argRes = parseToolArgumentsStrict(fn["arguments"].getStr(), secList)
          if not argRes.ok:
            result = llmErr(argRes.err.get())
            return
          argsNode = argRes.node
        elif fn["arguments"].kind == JObject:
          argsNode = fn["arguments"]
        else:
          result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidToolArgs", "tool_call arguments must be JSON string or object"))
          return
      calls.add(LlmToolCall(id: tcId, name: tcName, arguments: argsNode))

  let respModel = if parsed.hasKey("model") and parsed["model"].kind == JString:
                    parsed["model"].getStr()
                  else:
                    effectiveModel

  let usageRes = parseOpenAiUsage(parsed)
  if not usageRes.ok:
    result = llmErr(usageRes.err.get())
    return

  result = llmOk(LlmResponse(
    model: respModel,
    content: content,
    toolCalls: calls,
    finishReason: finishReason,
    usage: usageRes.usage,
    rawMeta: parsed
  ))

proc applyToolFragment(b: var StreamToolBuilder, tcFrag: JsonNode): Option[LlmError] =
  if tcFrag.hasKey("id") and tcFrag["id"].kind != JNull:
    if tcFrag["id"].kind != JString:
      result = some(makeLlmError(lekParse, "errOpenAiInvalidToolCall",
        "OpenAI SSE tool_call id must be a string"))
      return
    let fragId = tcFrag["id"].getStr()
    if fragId.len > 0:
      if b.id.len == 0:
        b.id = fragId
      elif b.id != fragId:
        b.id.add(fragId)
  if tcFrag.hasKey("function") and tcFrag["function"].kind != JNull:
    if tcFrag["function"].kind != JObject:
      result = some(makeLlmError(lekParse, "errOpenAiInvalidToolCall",
        "OpenAI SSE tool_call function must be a JSON object"))
      return
    b.hasFunction = true
    let fn = tcFrag["function"]
    if fn.hasKey("name") and fn["name"].kind != JNull:
      if fn["name"].kind != JString:
        result = some(makeLlmError(lekParse, "errOpenAiInvalidToolCall",
          "OpenAI SSE tool_call function.name must be a string"))
        return
      let fragName = fn["name"].getStr()
      if fragName.len > 0:
        if b.name.len == 0:
          b.name = fragName
        elif b.name != fragName:
          b.name.add(fragName)
    if fn.hasKey("arguments") and fn["arguments"].kind != JNull:
      if fn["arguments"].kind == JString:
        b.argumentsRaw.add(fn["arguments"].getStr())
      elif fn["arguments"].kind == JObject:
        if b.argumentsRaw.len == 0:
          b.argumentsRaw = $fn["arguments"]
        else:
          result = some(makeLlmError(lekParse, "errOpenAiInvalidToolArgs",
            "OpenAI SSE tool_call arguments object cannot append to non-empty arguments"))
          return
      else:
        result = some(makeLlmError(lekParse, "errOpenAiInvalidToolArgs",
          "OpenAI SSE tool_call arguments must be JSON string or object"))
        return
  result = none(LlmError)

proc parseOpenAiSseBody*(rawBody, effectiveModel: string, onChunk: LlmChunkProc,
                         secrets: openArray[string] = []): LlmResult =
  ## Parse un flux SSE OpenAI (/chat/completions) jusqu'à [DONE] en assemblant les fragments tool_calls (R12, R37).
  let secList = @secrets
  var fullContent = ""
  var finishReason = ""
  var respModel = effectiveModel
  var usage = LlmUsage()
  var lastRaw: JsonNode = newJNull()
  var explicitBuilders = initTable[int64, StreamToolBuilder]()
  var implicitBuilders: seq[StreamToolBuilder] = @[]
  var prevChunkImplicitTargets: seq[int] = @[]
  var sawChunk = false
  var dataLines: seq[string] = @[]
  var doneSeen = false

  proc flushEvent(): Option[LlmError] =
    if dataLines.len == 0:
      result = none(LlmError)
      return
    let payload = dataLines.join("\n").strip()
    dataLines.setLen(0)
    if payload.len == 0:
      result = none(LlmError)
      return
    if payload == "[DONE]":
      doneSeen = true
      result = none(LlmError)
      return

    var parsed: JsonNode = nil
    try:
      parsed = parseJson(payload)
    except JsonParsingError as e:
      result = some(makeLlmError(lekParse, "errOpenAiSseParse", redactSecrets(e.msg, secList)))
      return

    if parsed.isNil or parsed.kind != JObject:
      result = some(makeLlmError(lekParse, "errOpenAiInvalidSseChunk", "SSE chunk must be a JSON object"))
      return
    if parsed.hasKey("error"):
      result = some(makeLlmError(lekProvider, "errOpenAiApiError", redactSecrets($parsed["error"], secList)))
      return

    sawChunk = true
    lastRaw = parsed
    if parsed.hasKey("model") and parsed["model"].kind == JString and parsed["model"].getStr().len > 0:
      respModel = parsed["model"].getStr()
    if parsed.hasKey("usage") and parsed["usage"].kind == JObject:
      let usageRes = parseOpenAiUsage(parsed)
      if not usageRes.ok:
        result = usageRes.err
        return
      usage = usageRes.usage

    if parsed.hasKey("choices") and parsed["choices"].kind == JArray and parsed["choices"].len > 0:
      let ch = parsed["choices"][0]
      if ch.kind == JObject:
        if ch.hasKey("finish_reason") and ch["finish_reason"].kind == JString and
           ch["finish_reason"].getStr().len > 0:
          finishReason = ch["finish_reason"].getStr()
        if ch.hasKey("delta") and ch["delta"].kind == JObject:
          let delta = ch["delta"]
          if delta.hasKey("content") and delta["content"].kind == JString:
            let piece = delta["content"].getStr()
            if piece.len > 0:
              fullContent.add(piece)
              if not onChunk.isNil:
                onChunk(piece)
          if delta.hasKey("tool_calls") and delta["tool_calls"].kind != JNull:
            if delta["tool_calls"].kind != JArray:
              result = some(makeLlmError(lekParse, "errOpenAiInvalidToolCall",
                "OpenAI SSE delta.tool_calls must be a JSON array"))
              return
            let tcArr = delta["tool_calls"]
            var currChunkImplicitTargets: seq[int] = @[]
            for tcFrag in tcArr.items:
              if tcFrag.kind != JObject:
                result = some(makeLlmError(lekParse, "errOpenAiInvalidToolCall",
                  "OpenAI SSE tool_call fragment must be a JSON object"))
                return
              if tcFrag.hasKey("index") and tcFrag["index"].kind != JNull:
                if tcFrag["index"].kind != JInt:
                  result = some(makeLlmError(lekParse, "errOpenAiInvalidToolCallIndex",
                    "OpenAI SSE tool_call index must be a non-negative integer"))
                  return
                let idx = tcFrag["index"].getBiggestInt()
                if idx < 0'i64:
                  result = some(makeLlmError(lekParse, "errOpenAiInvalidToolCallIndex",
                    "OpenAI SSE tool_call index must be >= 0"))
                  return
                var b = if explicitBuilders.hasKey(idx):
                          explicitBuilders[idx]
                        else:
                          StreamToolBuilder(index: idx)
                let fragErr = applyToolFragment(b, tcFrag)
                if fragErr.isSome:
                  result = fragErr
                  return
                explicitBuilders[idx] = b
              else:
                if tcFrag.hasKey("id") and tcFrag["id"].kind != JNull and tcFrag["id"].kind != JString:
                  result = some(makeLlmError(lekParse, "errOpenAiInvalidToolCall",
                    "OpenAI SSE tool_call id must be a string"))
                  return
                let tcId = if tcFrag.hasKey("id") and tcFrag["id"].kind == JString:
                             tcFrag["id"].getStr()
                           else:
                             ""
                var targetIdx = -1
                if tcId.len > 0:
                  for k in 0 ..< implicitBuilders.len:
                    if implicitBuilders[k].id == tcId:
                      targetIdx = k
                      break
                  if targetIdx < 0:
                    implicitBuilders.add(StreamToolBuilder(index: int64(implicitBuilders.len), id: tcId))
                    targetIdx = implicitBuilders.len - 1
                else:
                  let implicitOrdinal = currChunkImplicitTargets.len
                  if implicitOrdinal < prevChunkImplicitTargets.len:
                    targetIdx = prevChunkImplicitTargets[implicitOrdinal]
                  else:
                    implicitBuilders.add(StreamToolBuilder(index: int64(implicitBuilders.len)))
                    targetIdx = implicitBuilders.len - 1
                let fragErr = applyToolFragment(implicitBuilders[targetIdx], tcFrag)
                if fragErr.isSome:
                  result = fragErr
                  return
                if targetIdx notin currChunkImplicitTargets:
                  currChunkImplicitTargets.add(targetIdx)
            if currChunkImplicitTargets.len > 0:
              prevChunkImplicitTargets = currChunkImplicitTargets
    result = none(LlmError)

  for rawLine in rawBody.splitLines():
    let line = rawLine.strip(leading = false, trailing = true, chars = {'\r'})
    if line.len == 0:
      let errOpt = flushEvent()
      if errOpt.isSome:
        result = llmErr(errOpt.get())
        return
      if doneSeen:
        break
    elif line.startsWith("data:"):
      dataLines.add(line[5 .. ^1].strip(leading = true, trailing = false))
    elif line.startsWith(":"):
      continue

  if not doneSeen:
    let tailErr = flushEvent()
    if tailErr.isSome:
      result = llmErr(tailErr.get())
      return

  if not sawChunk:
    result = llmErr(makeLlmError(lekParse, "errOpenAiEmptySse", "Empty OpenAI SSE stream"))
    return

  var indices: seq[int64] = @[]
  for idx in explicitBuilders.keys:
    indices.add(idx)
  sort(indices)

  var assembledCalls: seq[LlmToolCall] = @[]
  for idx in indices:
    let b = explicitBuilders[idx]
    if not b.hasFunction:
      result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidToolCall",
        "OpenAI SSE tool_call missing function object"))
      return
    let argRes = parseToolArgumentsStrict(b.argumentsRaw, secList)
    if not argRes.ok:
      result = llmErr(argRes.err.get())
      return
    assembledCalls.add(LlmToolCall(id: b.id, name: b.name, arguments: argRes.node))
  for b in implicitBuilders:
    if not b.hasFunction:
      result = llmErr(makeLlmError(lekParse, "errOpenAiInvalidToolCall",
        "OpenAI SSE tool_call missing function object"))
      return
    let argRes = parseToolArgumentsStrict(b.argumentsRaw, secList)
    if not argRes.ok:
      result = llmErr(argRes.err.get())
      return
    assembledCalls.add(LlmToolCall(id: b.id, name: b.name, arguments: argRes.node))

  result = llmOk(LlmResponse(
    model: respModel,
    content: fullContent,
    toolCalls: assembledCalls,
    finishReason: if finishReason.len > 0: finishReason else: "stop",
    usage: usage,
    rawMeta: lastRaw
  ))

proc invokeOpenAi(cfg: OpenAiCompatConfig, effectiveModel, effectiveBase: string,
                  effectiveBudget: BudgetTracker, transport: HttpTransport,
                  allSecrets: seq[string], req: LlmRequest, onChunk: LlmChunkProc,
                  streaming: bool): LlmResult {.gcsafe.} =
  if (not cfg.allowUnauthenticated) and cfg.apiKey.isEmpty:
    result = llmErr(makeLlmError(lekAuth, "errMissingOpenAiApiKey", "OpenAI-compatible API key must not be empty"))
    return
  let callModel = if req.model.len > 0: req.model else: effectiveModel
  if callModel.len == 0:
    result = llmErr(makeLlmError(lekInvalidRequest, "errMissingModel", "Model name must not be empty"))
    return
  if effectiveBase.len == 0:
    result = llmErr(makeLlmError(lekInvalidRequest, "errMissingBaseUrl", "Base URL must not be empty"))
    return

  let effectivePricing = if cfg.pricing.isSome: cfg.pricing.get() else: pricingForModel(callModel)
  let est = estimateRequestWorstCase(req, effectivePricing)
  let resv = reserveCall(effectiveBudget, est.worstEur)
  if not resv.ok:
    result = llmErr(resv.error.get())
    return
  let reservedEur = resv.reservedEur

  let bodyJson = buildOpenAiRequestBody(req, callModel, streaming)
  var hdrs: seq[HttpHeaderPair] = @[(key: "Content-Type", value: "application/json")]
  if not cfg.apiKey.isEmpty:
    hdrs.add((key: "Authorization", value: "Bearer " & cfg.apiKey.unsafeReveal()))

  let reqTimeout = if req.timeoutMs > 0:
                     req.timeoutMs
                   elif cfg.timeoutMs > 0:
                     cfg.timeoutMs
                   else:
                     60000

  let httpReq = HttpRequest(
    httpMethod: "POST",
    url: effectiveBase & "/chat/completions",
    headers: hdrs,
    body: $bodyJson,
    timeoutMs: reqTimeout
  )

  let httpRes = transport.send(httpReq)
  if not httpRes.ok:
    releaseReservation(effectiveBudget, reservedEur)
    var err = if httpRes.error.isSome:
                httpRes.error.get()
              else:
                makeLlmError(lekNetwork, "errOpenAiTransport", "HTTP transport failed")
    err.message = redactSecrets(err.message, allSecrets)
    result = llmErr(err)
    return

  if httpRes.response.statusCode < 200 or httpRes.response.statusCode >= 300:
    releaseReservation(effectiveBudget, reservedEur)
    result = llmErr(mapOpenAiHttpError(httpRes.response.statusCode, httpRes.response.body, allSecrets))
    return

  var parsedRes = if streaming:
                    parseOpenAiSseBody(httpRes.response.body, callModel, onChunk, allSecrets)
                  else:
                    parseOpenAiResponse(httpRes.response.body, callModel, allSecrets)
  if not parsedRes.ok:
    releaseReservation(effectiveBudget, reservedEur)
    result = parsedRes
    return

  var resp = parsedRes.response
  let actualEur = estimateCostEur(resp.usage.inputTokens, resp.usage.outputTokens, effectivePricing)
  resp.usage.estimatedCostEur = actualEur
  let commitErr = commitCall(effectiveBudget, reservedEur, resp.usage, effectivePricing)
  if commitErr.isSome:
    result = llmErr(commitErr.get())
    return

  result = llmOk(resp)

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
