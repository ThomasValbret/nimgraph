## Codecs requête/réponse OpenAI-compat et accumulateur tool_calls SSE (I1, R36, R37, C11.3, SI-21).
import std/[json, options, strutils]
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
    accountingPort*: Option[LlmAccountingPort]
    retryEnabled*: bool = true
    maxTransportRetries*: int = 1

  StreamToolBuilder* = object
    index*: int64
    id*: string
    name*: string
    argumentsRaw*: string
    hasFunction*: bool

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

proc parseOpenAiUsage*(node: JsonNode): tuple[ok: bool, usage: LlmUsage, err: Option[LlmError]] =
  ## Parse le bloc usage OpenAI (prompt/completion/total tokens).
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

proc mapOpenAiHttpError*(statusCode: int, rawBody: string, secrets: seq[string]): LlmError =
  ## Mappe un code HTTP OpenAI vers LlmError typé (secrets redactés).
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

proc parseToolArgumentsStrict*(rawArgs: string, secrets: seq[string]): tuple[ok: bool, node: JsonNode, err: Option[LlmError]] =
  ## Parse strictement les arguments d'outil JSON (objet requis).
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

proc applyToolFragment*(b: var StreamToolBuilder, tcFrag: JsonNode): Option[LlmError] =
  ## Applique un fragment SSE tool_calls à un StreamToolBuilder (index/id/name/args).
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

