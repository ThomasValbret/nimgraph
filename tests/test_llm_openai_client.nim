## Suite de tests hors-ligne du client OpenAI-compatible (T9, R36, R37).
import std/[unittest, json, options, strutils]
import llm/llm
import llm_test_support

suite "LLM OpenAI-Compatible Client (T9, R36, R37)":
  test "OpenAiCompatibleLlmClient request/response, SSE tool fragments, redaction, and budget gate":
    let fakeKey = "sk-test-openai-compat-secret-999"
    let box = CapturedTransport(
      nextResult: HttpTransportResult(
        ok: true,
        response: HttpResponse(
          statusCode: 200,
          body: $(%*{
            "model": "gpt-4o-mini",
            "choices": [{
              "message": {
                "role": "assistant",
                "content": "Running tool",
                "tool_calls": [{
                  "id": "call_1",
                  "type": "function",
                  "function": {
                    "name": "sql_check",
                    "arguments": "{\"db\":\"test.sqlite\"}"
                  }
                }]
              },
              "finish_reason": "tool_calls"
            }],
            "usage": {"prompt_tokens": 40, "completion_tokens": 15, "total_tokens": 55}
          })
        )
      )
    )
    let client = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
      apiKey: initSecret(fakeKey),
      model: "gpt-4o-mini",
      baseUrl: "https://api.openai.com/v1",
      transport: some(makeMockTransport(box))
    ))

    let res = client.generate(LlmRequest(
      systemPrompt: "Audit SQL",
      messages: @[LlmMessage(role: lrUser, content: "Check DB")],
      tools: @[LlmToolSpec(name: "sql_check", description: "SQL check", parameters: %*{"type": "object"})]
    ))
    check(res.ok)
    check(res.response.content == "Running tool")
    check(res.response.toolCalls.len == 1)
    check(res.response.toolCalls[0].arguments["db"].getStr() == "test.sqlite")
    check(box.requests[0].url == "https://api.openai.com/v1/chat/completions")
    check((key: "Authorization", value: "Bearer " & fakeKey) in box.requests[0].headers)

    # SSE streaming with fragmented tool_calls and [DONE]
    box.nextResult = HttpTransportResult(
      ok: true,
      response: HttpResponse(
        statusCode: 200,
        body: "data: {\"model\":\"gpt-4o-mini\",\"choices\":[{\"delta\":{\"content\":\"Hi \"}}]}\n\n" &
              "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"tc_0\",\"function\":{\"name\":\"dev_\",\"arguments\":\"{\\\"k\\\":\"}}]}}]}\n\n" &
              "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"read\",\"arguments\":\"1}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":8,\"total_tokens\":18}}\n\n" &
              "data: [DONE]\n\n"
      )
    )
    let col = ChunkCollector()
    let sRes = client.generateStream(
      LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Stream")]),
      makeChunkCollector(col)
    )
    check(sRes.ok)
    check(col.chunks == @["Hi "])
    check(sRes.response.toolCalls.len == 1)
    check(sRes.response.toolCalls[0].id == "tc_0")
    check(sRes.response.toolCalls[0].name == "dev_read")
    check(sRes.response.toolCalls[0].arguments["k"].getInt() == 1)
    check(sRes.response.usage.totalTokens == 18)

    # Error redaction + missing key fail-closed by default
    box.nextResult = HttpTransportResult(
      ok: true,
      response: HttpResponse(statusCode: 429, body: "Rate limit hit with token " & fakeKey)
    )
    let errRes = client.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Fail")]))
    check(not errRes.ok)
    check(errRes.error.get().kind == lekRateLimit)
    check(errRes.error.get().retryable)
    check(not errRes.error.get().message.contains(fakeKey))
    check(errRes.error.get().message.contains("[REDACTED]"))

    let noKeyClient = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
      model: "gpt-4o-mini",
      transport: some(makeMockTransport(box))
    ))
    let noKeyRes = noKeyClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "NoKey")]))
    check(not noKeyRes.ok)
    check(noKeyRes.error.get().kind == lekAuth)

    # allowUnauthenticated=true skips Authorization header and allows empty key
    let anonBox = CapturedTransport(
      nextResult: HttpTransportResult(
        ok: true,
        response: HttpResponse(
          statusCode: 200,
          body: $(%*{
            "choices": [{"message": {"role": "assistant", "content": "local ok"}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 5, "completion_tokens": 2, "total_tokens": 7}
          })
        )
      )
    )
    let anonClient = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
      model: "local-llm",
      baseUrl: "http://localhost:11434/v1",
      allowUnauthenticated: true,
      transport: some(makeMockTransport(anonBox))
    ))
    let anonRes = anonClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Local")]))
    check(anonRes.ok)
    check(anonRes.response.content == "local ok")
    for h in anonBox.requests[0].headers:
      check(h.key != "Authorization")

    # Budget exhaustion blocks OpenAiCompatibleLlmClient pre-flight without calling transport
    let tinyBt = newBudgetTracker(0.000001)
    check(tinyBt.ok)
    let gatedBox = CapturedTransport()
    let gatedClient = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(
      apiKey: initSecret(fakeKey),
      budget: tinyBt.tracker,
      transport: some(makeMockTransport(gatedBox))
    ))
    let gatedRes = gatedClient.generate(LlmRequest(
      messages: @[LlmMessage(role: lrUser, content: "Blocked")],
      maxTokens: some(4096)
    ))
    check(not gatedRes.ok)
    check(gatedRes.error.get().kind == lekBudget)
    check(gatedBox.callCount == 0)

    # Multi-line SSE data: frames (both LF and CRLF) and EOF [DONE] without trailing newline
    let multiLineCol = ChunkCollector()
    let multiLineSse = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":\r\n" &
      "data: {\"content\":\"multi_oai\"}}]}\r\n" &
      "\r\n" &
      "data: [DONE]",
      "gpt-4o-mini",
      makeChunkCollector(multiLineCol)
    )
    check(multiLineSse.ok)
    check(multiLineSse.response.content == "multi_oai")
    check(multiLineCol.chunks == @["multi_oai"])

    # Multiple streamed delta.tool_calls omitting "index" must use array position (not merge into 0)
    let multiToolNoIdx = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"c1\",\"function\":{\"name\":\"tool_a\",\"arguments\":\"{\\\"a\\\":1}\"}}," &
      "{\"id\":\"c2\",\"function\":{\"name\":\"tool_b\",\"arguments\":\"{\\\"b\\\":2}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(multiToolNoIdx.ok)
    check(multiToolNoIdx.response.toolCalls.len == 2)
    check(multiToolNoIdx.response.toolCalls[0].id == "c1")
    check(multiToolNoIdx.response.toolCalls[0].name == "tool_a")
    check(multiToolNoIdx.response.toolCalls[0].arguments["a"].getInt() == 1)
    check(multiToolNoIdx.response.toolCalls[1].id == "c2")
    check(multiToolNoIdx.response.toolCalls[1].name == "tool_b")
    check(multiToolNoIdx.response.toolCalls[1].arguments["b"].getInt() == 2)

    # Trailing multi-line data: frame flushed cleanly at EOF without [DONE] or trailing blank line
    let eofFlushSse = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":\n" &
      "data: {\"content\":\"eof_ok\"}}]}",
      "gpt-4o-mini",
      nil
    )
    check(eofFlushSse.ok)
    check(eofFlushSse.response.content == "eof_ok")

  test "R3 & R4 regression (OpenAI): token overflow, mixed index SSE, schema parity, and parts array":
    let oaiOverflowResp = parseOpenAiResponse(
      """{"choices":[{"message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":9223372036854775807,"completion_tokens":1}}""",
      "gpt-4o-mini"
    )
    check(not oaiOverflowResp.ok)
    check(oaiOverflowResp.error.get().kind == lekParse)
    check(oaiOverflowResp.error.get().code == "errInvalidUsageTokens")

    let oaiOverflowSse = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}],\"usage\":{\"prompt_tokens\":9223372036854775807,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not oaiOverflowSse.ok)
    check(oaiOverflowSse.error.get().kind == lekParse)
    check(oaiOverflowSse.error.get().code == "errInvalidUsageTokens")

    let oaiNegResp = parseOpenAiResponse(
      """{"choices":[{"message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":1,"completion_tokens":-5}}""",
      "gpt-4o-mini"
    )
    check(not oaiNegResp.ok)
    check(oaiNegResp.error.get().code == "errInvalidUsageTokens")

    # openai_compat.nim: mixed omitted-index and explicit index: 0 do not collide
    let mixedAcrossChunks = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"a\\\":1}\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c2\",\"function\":{\"name\":\"f2\",\"arguments\":\"{\\\"b\\\":2}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(mixedAcrossChunks.ok)
    check(mixedAcrossChunks.response.toolCalls.len == 2)
    check(mixedAcrossChunks.response.toolCalls[0].id == "c2")
    check(mixedAcrossChunks.response.toolCalls[0].name == "f2")
    check(mixedAcrossChunks.response.toolCalls[0].arguments["b"].getInt() == 2)
    check(mixedAcrossChunks.response.toolCalls[1].id == "c1")
    check(mixedAcrossChunks.response.toolCalls[1].name == "f1")
    check(mixedAcrossChunks.response.toolCalls[1].arguments["a"].getInt() == 1)

    let mixedSameChunk = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"c1\",\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"a\\\":\"}}," &
      "{\"index\":0,\"id\":\"c2\",\"function\":{\"name\":\"f2\",\"arguments\":\"{\\\"b\\\":2}\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"arguments\":\"1}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(mixedSameChunk.ok)
    check(mixedSameChunk.response.toolCalls.len == 2)
    check(mixedSameChunk.response.toolCalls[0].id == "c2")
    check(mixedSameChunk.response.toolCalls[0].arguments["b"].getInt() == 2)
    check(mixedSameChunk.response.toolCalls[1].id == "c1")
    check(mixedSameChunk.response.toolCalls[1].name == "f1")
    check(mixedSameChunk.response.toolCalls[1].arguments["a"].getInt() == 1)

    # Parité OpenAI-compatible : même normalisation portable des schémas d'outils et responseSchema
    let oaiReqUnionSchema = buildOpenAiRequestBody(LlmRequest(
      messages: @[LlmMessage(role: lrUser, content: "check sql")],
      tools: @[LlmToolSpec(
        name: "sql_check",
        description: "SQL check",
        parameters: %*{
          "type": "object",
          "properties": {
            "assertions": {"type": "array"},
            "setupSql": {"type": ["string", "array"]},
            "optNote": {"type": ["null", "string"]},
            "nestedObj": {"type": "object"}
          }
        }
      )],
      responseSchema: %*{
        "type": "object",
        "properties": {
          "tags": {"type": "array"}
        }
      }
    ), "gpt-4o-mini", streaming = false)
    let oaiProps = oaiReqUnionSchema["tools"][0]["function"]["parameters"]["properties"]
    check(oaiProps["assertions"]["type"].getStr() == "array")
    check(oaiProps["assertions"].hasKey("items"))
    check(oaiProps["assertions"]["items"]["type"].getStr() == "string")
    check(oaiProps["setupSql"]["type"].kind == JString)
    check(oaiProps["setupSql"]["type"].getStr() == "string")
    check(oaiProps["optNote"]["type"].getStr() == "string")
    check(oaiProps["optNote"]["nullable"].getBool() == true)
    check(oaiProps["nestedObj"]["properties"].kind == JObject)
    let oaiRespProps = oaiReqUnionSchema["response_format"]["json_schema"]["schema"]["properties"]
    check(oaiRespProps["tags"]["items"]["type"].getStr() == "string")

    # Réponse OpenAI-compatible avec content en tableau de fragments texte (passerelles OpenRouter/Anthropic/Azure)
    let oaiPartsResp = parseOpenAiResponse(
      """{"model":"gpt-4o-mini","choices":[{"message":{"role":"assistant","content":[{"type":"text","text":"Hello "},{"type":"text","text":"world"}]},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}""",
      "gpt-4o-mini"
    )
    check(oaiPartsResp.ok)
    check(oaiPartsResp.response.content == "Hello world")
