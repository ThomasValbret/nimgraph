## Parseur SSE OpenAI (/v1/chat/completions stream) avec fragments tool_calls (I1, R36, R37, C11.3, SI-21).
import std/[json, options, strutils, algorithm, tables]
import ./[types, keys, openai_codec]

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

