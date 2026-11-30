## Codecs requête/réponse/SSE Gemini REST v1beta (I1, R36, R37, C11.3, SI-21).
import std/[json, options, strutils]
import ./[types, keys, budget]

type
  GeminiConfig* = object
    apiKey*: SecretValue
    model*: string
    baseUrl*: string
    timeoutMs*: int
    budget*: BudgetTracker
    pricing*: Option[ModelPricing]
    transport*: Option[HttpTransport]
    extraSecrets*: seq[string]
    accountingPort*: Option[LlmAccountingPort]
    retryEnabled*: bool = true
    maxTransportRetries*: int = 1

proc buildGeminiRequestBody*(req: LlmRequest): JsonNode =
  ## Construit le corps JSON Gemini v1beta avec systemInstruction et regroupement lrTool (SPEC 8.3).
  var body = newJObject()

  var sysParts: seq[string] = @[]
  if req.systemPrompt.len > 0:
    sysParts.add(req.systemPrompt)
  for msg in req.messages:
    if msg.role == lrSystem and msg.content.len > 0:
      sysParts.add(msg.content)
  if sysParts.len > 0:
    var sysPartNodes = newJArray()
    sysPartNodes.add(%*{"text": sysParts.join("\n\n")})
    body["systemInstruction"] = %*{"parts": sysPartNodes}

  var contents = newJArray()
  var i = 0
  while i < req.messages.len:
    let msg = req.messages[i]
    case msg.role
    of lrSystem:
      i = i + 1
    of lrUser:
      contents.add(%*{
        "role": "user",
        "parts": [%*{"text": msg.content}]
      })
      i = i + 1
    of lrAssistant:
      var parts = newJArray()
      if msg.content.len > 0:
        parts.add(%*{"text": msg.content})
      for tc in msg.toolCalls:
        let argsNode = if tc.arguments.isNil or tc.arguments.kind == JNull: newJObject() else: tc.arguments
        parts.add(%*{
          "functionCall": {
            "name": tc.name,
            "args": argsNode
          }
        })
      if parts.len == 0:
        parts.add(%*{"text": ""})
      contents.add(%*{
        "role": "model",
        "parts": parts
      })
      i = i + 1
    of lrTool:
      # Regroupe les réponses lrTool consécutives en un unique tour user (Gemini v1beta)
      var toolParts = newJArray()
      while i < req.messages.len and req.messages[i].role == lrTool:
        let tmsg = req.messages[i]
        let fnName = if tmsg.name.len > 0: tmsg.name else: tmsg.toolCallId
        var respObj: JsonNode = nil
        if tmsg.content.len > 0:
          try:
            let parsed = parseJson(tmsg.content)
            if parsed.kind == JObject:
              respObj = parsed
          except JsonParsingError:
            respObj = nil
        if respObj.isNil:
          respObj = %*{"result": tmsg.content}
        toolParts.add(%*{
          "functionResponse": {
            "name": fnName,
            "response": respObj
          }
        })
        i = i + 1
      contents.add(%*{
        "role": "user",
        "parts": toolParts
      })
  body["contents"] = contents

  if req.tools.len > 0:
    var decls = newJArray()
    for t in req.tools:
      let paramsNode = normalizeRootToolSchema(t.parameters)
      decls.add(%*{
        "name": t.name,
        "description": t.description,
        "parameters": paramsNode
      })
    body["tools"] = %*[{"functionDeclarations": decls}]

  var genCfg = newJObject()
  var hasGenCfg = false
  if req.temperature.isSome:
    genCfg["temperature"] = %req.temperature.get()
    hasGenCfg = true
  if req.maxTokens.isSome:
    genCfg["maxOutputTokens"] = %req.maxTokens.get()
    hasGenCfg = true
  if not req.responseSchema.isNil and req.responseSchema.kind != JNull:
    genCfg["responseMimeType"] = %"application/json"
    genCfg["responseSchema"] = normalizeToolSchema(req.responseSchema)
    hasGenCfg = true
  if hasGenCfg:
    body["generationConfig"] = genCfg

  result = body

proc extractGeminiUsage*(node: JsonNode): tuple[ok: bool, usage: LlmUsage,
                                             hasInput: bool, hasOutput: bool, hasTotal: bool,
                                             err: Option[LlmError]] =
  ## Extrait LlmUsage depuis usageMetadata Gemini.
  var u = LlmUsage()
  var hasIn = false
  var hasOut = false
  var hasTot = false
  if not node.isNil and node.kind == JObject and node.hasKey("usageMetadata") and
     node["usageMetadata"].kind != JNull:
    if node["usageMetadata"].kind != JObject:
      result = (false, LlmUsage(), false, false, false,
        some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini usageMetadata must be a JSON object")))
      return
    let um = node["usageMetadata"]
    if um.hasKey("promptTokenCount") and um["promptTokenCount"].kind != JNull:
      if um["promptTokenCount"].kind != JInt:
        result = (false, LlmUsage(), false, false, false,
          some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini promptTokenCount must be an integer")))
        return
      u.inputTokens = um["promptTokenCount"].getBiggestInt()
      if u.inputTokens < 0'i64:
        result = (false, LlmUsage(), false, false, false,
          some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini promptTokenCount must be >= 0")))
        return
      hasIn = true
    if um.hasKey("candidatesTokenCount") and um["candidatesTokenCount"].kind != JNull:
      if um["candidatesTokenCount"].kind != JInt:
        result = (false, LlmUsage(), false, false, false,
          some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini candidatesTokenCount must be an integer")))
        return
      u.outputTokens = um["candidatesTokenCount"].getBiggestInt()
      if u.outputTokens < 0'i64:
        result = (false, LlmUsage(), false, false, false,
          some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini candidatesTokenCount must be >= 0")))
        return
      hasOut = true
    if um.hasKey("totalTokenCount") and um["totalTokenCount"].kind != JNull:
      if um["totalTokenCount"].kind != JInt:
        result = (false, LlmUsage(), false, false, false,
          some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini totalTokenCount must be an integer")))
        return
      u.totalTokens = um["totalTokenCount"].getBiggestInt()
      if u.totalTokens < 0'i64:
        result = (false, LlmUsage(), false, false, false,
          some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini totalTokenCount must be >= 0")))
        return
      hasTot = true
    elif hasIn or hasOut:
      if u.inputTokens > high(int64) - u.outputTokens:
        result = (false, LlmUsage(), false, false, false,
          some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini usage token sum overflowed int64")))
        return
      u.totalTokens = u.inputTokens + u.outputTokens
  result = (true, u, hasIn, hasOut, hasTot, none(LlmError))

proc mapGeminiHttpError*(statusCode: int, rawBody: string, secrets: seq[string]): LlmError =
  ## Mappe un code HTTP Gemini vers LlmError typé (secrets redactés).
  let safeMsg = redactSecrets(rawBody, secrets)
  if statusCode == 401 or statusCode == 403:
    result = makeLlmError(lekAuth, "errGeminiAuth", safeMsg, statusCode, retryable = false)
  elif statusCode == 429:
    result = makeLlmError(lekRateLimit, "errGeminiRateLimit", safeMsg, statusCode, retryable = true)
  elif statusCode == 404:
    result = makeLlmError(lekNotFound, "errGeminiNotFound", safeMsg, statusCode, retryable = false)
  elif statusCode == 400 or statusCode == 422:
    result = makeLlmError(lekInvalidRequest, "errGeminiBadRequest", safeMsg, statusCode, retryable = false)
  elif statusCode >= 500:
    result = makeLlmError(lekHttp, "errGeminiServerError", safeMsg, statusCode, retryable = true)
  else:
    result = makeLlmError(lekHttp, "errGeminiHttpError", safeMsg, statusCode, retryable = false)

proc parseGeminiEventObject(root: JsonNode, effectiveModel: string, secrets: seq[string],
                            callOffset: int): tuple[ok: bool, text: string, toolCalls: seq[LlmToolCall],
                                                    finishReason: string, usage: LlmUsage,
                                                    hasCandidate: bool, hasInput: bool,
                                                    hasOutput: bool, hasTotal: bool,
                                                    err: Option[LlmError]] =
  if root.isNil or root.kind != JObject:
    result = (false, "", @[], "", LlmUsage(), false, false, false, false,
      some(makeLlmError(lekParse, "errGeminiInvalidJson", "Gemini response must be a JSON object")))
    return
  if root.hasKey("error"):
    let errText = redactSecrets($root["error"], secrets)
    result = (false, "", @[], "", LlmUsage(), false, false, false, false,
      some(makeLlmError(lekProvider, "errGeminiApiError", errText)))
    return
  if root.hasKey("promptFeedback") and root["promptFeedback"].kind == JObject:
    let pf = root["promptFeedback"]
    if pf.hasKey("blockReason") and pf["blockReason"].kind != JNull:
      let brText = if pf["blockReason"].kind == JString: pf["blockReason"].getStr() else: $pf["blockReason"]
      if brText.len > 0:
        result = (false, "", @[], "", LlmUsage(), false, false, false, false,
          some(makeLlmError(lekProvider, "errGeminiBlocked", redactSecrets("Gemini prompt blocked: " & $pf, secrets))))
        return

  var textParts: seq[string] = @[]
  var calls: seq[LlmToolCall] = @[]
  var finishReason = ""
  var hasCandidate = false
  if root.hasKey("candidates"):
    if root["candidates"].kind != JArray:
      result = (false, "", @[], "", LlmUsage(), false, false, false, false,
        some(makeLlmError(lekParse, "errGeminiInvalidCandidates", "Gemini candidates must be a JSON array")))
      return
    if root["candidates"].len > 0:
      let cand = root["candidates"][0]
      if cand.kind != JObject:
        result = (false, "", @[], "", LlmUsage(), false, false, false, false,
          some(makeLlmError(lekParse, "errGeminiInvalidCandidates", "Gemini candidate must be a JSON object")))
        return
      hasCandidate = true
      if cand.hasKey("finishReason") and cand["finishReason"].kind == JString:
        finishReason = cand["finishReason"].getStr()
      if cand.hasKey("content") and cand["content"].kind == JObject and
         cand["content"].hasKey("parts") and cand["content"]["parts"].kind == JArray:
        for p in cand["content"]["parts"].items:
          if p.kind != JObject:
            continue
          if p.hasKey("text") and p["text"].kind == JString:
            textParts.add(p["text"].getStr())
          if p.hasKey("functionCall") and p["functionCall"].kind != JNull:
            if p["functionCall"].kind != JObject:
              result = (false, "", @[], "", LlmUsage(), false, false, false, false,
                some(makeLlmError(lekParse, "errGeminiInvalidToolCall", "Gemini functionCall must be a JSON object")))
              return
            let fc = p["functionCall"]
            if not fc.hasKey("name") or fc["name"].kind != JString or fc["name"].getStr().len == 0:
              result = (false, "", @[], "", LlmUsage(), false, false, false, false,
                some(makeLlmError(lekParse, "errGeminiInvalidToolCall", "Gemini functionCall requires non-empty string name")))
              return
            let fnName = fc["name"].getStr()
            var fnArgs = newJObject()
            if fc.hasKey("args") and fc["args"].kind != JNull:
              if fc["args"].kind != JObject:
                result = (false, "", @[], "", LlmUsage(), false, false, false, false,
                  some(makeLlmError(lekParse, "errGeminiInvalidToolArgs", "Gemini functionCall args must be a JSON object")))
                return
              fnArgs = fc["args"]
            let callId = "gemini_call_" & $(callOffset + calls.len)
            calls.add(LlmToolCall(id: callId, name: fnName, arguments: fnArgs))

  let usageRes = extractGeminiUsage(root)
  if not usageRes.ok:
    result = (false, "", @[], "", LlmUsage(), false, false, false, false, usageRes.err)
    return
  result = (true, textParts.join(""), calls, finishReason, usageRes.usage, hasCandidate,
    usageRes.hasInput, usageRes.hasOutput, usageRes.hasTotal, none(LlmError))

proc parseGeminiResponse*(rawBody, effectiveModel: string,
                          secrets: openArray[string] = []): LlmResult =
  ## Parse une réponse JSON Gemini v1beta non-streaming en caviardant les secrets (R37, SPEC 8.3).
  let secList = @secrets
  var parsed: JsonNode = nil
  try:
    parsed = parseJson(rawBody)
  except JsonParsingError as e:
    result = llmErr(makeLlmError(
      lekParse,
      "errGeminiJsonParse",
      redactSecrets(e.msg, secList)
    ))
    return

  let ev = parseGeminiEventObject(parsed, effectiveModel, secList, 0)
  if not ev.ok:
    result = llmErr(ev.err.get())
    return
  if not ev.hasCandidate:
    result = llmErr(makeLlmError(lekProvider, "errGeminiNoCandidates", "Gemini response contained no candidates"))
    return

  result = llmOk(LlmResponse(
    model: effectiveModel,
    content: ev.text,
    toolCalls: ev.toolCalls,
    finishReason: if ev.finishReason.len > 0: ev.finishReason else: "STOP",
    usage: ev.usage,
    rawMeta: parsed
  ))

proc parseGeminiSseBody*(rawBody, effectiveModel: string, onChunk: LlmChunkProc,
                         secrets: openArray[string] = []): LlmResult =
  ## Parse un flux SSE Gemini v1beta en émettant les chunks et cumulant usageMetadata (R37, SPEC 8.3).
  let secList = @secrets
  var fullText = ""
  var allToolCalls: seq[LlmToolCall] = @[]
  var lastFinishReason = ""
  var lastUsage = LlmUsage()
  var lastRaw: JsonNode = newJNull()
  var dataLines: seq[string] = @[]
  var eventCount = 0
  var sawCandidate = false

  proc flushEvent(): Option[LlmError] =
    if dataLines.len == 0:
      result = none(LlmError)
      return
    let payloadStr = dataLines.join("\n").strip()
    dataLines.setLen(0)
    if payloadStr.len == 0 or payloadStr == "[DONE]":
      result = none(LlmError)
      return
    var parsed: JsonNode = nil
    try:
      parsed = parseJson(payloadStr)
    except JsonParsingError as e:
      result = some(makeLlmError(lekParse, "errGeminiSseParse", redactSecrets(e.msg, secList)))
      return

    let ev = parseGeminiEventObject(parsed, effectiveModel, secList, allToolCalls.len)
    if not ev.ok:
      result = ev.err
      return
    eventCount = eventCount + 1
    if ev.hasCandidate:
      sawCandidate = true
    lastRaw = parsed
    if ev.text.len > 0:
      fullText.add(ev.text)
      if not onChunk.isNil:
        onChunk(ev.text)
    for tc in ev.toolCalls:
      allToolCalls.add(tc)
    if ev.finishReason.len > 0:
      lastFinishReason = ev.finishReason
    if ev.hasInput:
      lastUsage.inputTokens = ev.usage.inputTokens
    if ev.hasOutput:
      lastUsage.outputTokens = ev.usage.outputTokens
    if ev.hasTotal:
      lastUsage.totalTokens = ev.usage.totalTokens
    elif ev.hasInput or ev.hasOutput:
      if lastUsage.inputTokens > high(int64) - lastUsage.outputTokens:
        result = some(makeLlmError(lekParse, "errInvalidUsageTokens", "Gemini usage token sum overflowed int64"))
        return
      lastUsage.totalTokens = lastUsage.inputTokens + lastUsage.outputTokens
    result = none(LlmError)

  for rawLine in rawBody.splitLines():
    let line = rawLine.strip(leading = false, trailing = true, chars = {'\r'})
    if line.len == 0:
      let errOpt = flushEvent()
      if errOpt.isSome:
        result = llmErr(errOpt.get())
        return
    elif line.startsWith("data:"):
      dataLines.add(line[5 .. ^1].strip(leading = true, trailing = false))
    elif line.startsWith(":"):
      continue

  let tailErr = flushEvent()
  if tailErr.isSome:
    result = llmErr(tailErr.get())
    return

  if eventCount == 0:
    result = llmErr(makeLlmError(lekParse, "errGeminiEmptySse", "Empty Gemini SSE response"))
    return
  if not sawCandidate:
    result = llmErr(makeLlmError(lekProvider, "errGeminiNoCandidates", "Gemini SSE stream contained no candidates"))
    return

  result = llmOk(LlmResponse(
    model: effectiveModel,
    content: fullText,
    toolCalls: allToolCalls,
    finishReason: if lastFinishReason.len > 0: lastFinishReason else: "STOP",
    usage: lastUsage,
    rawMeta: lastRaw
  ))

