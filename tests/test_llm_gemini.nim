## Suite de tests hors-ligne du client Gemini v1beta (T9, R36, R37).
import std/[unittest, json, options, strutils]
import llm/llm
import llm_test_support

suite "LLM Gemini Provider (T9, R36, R37)":
  test "GeminiLlmClient v1beta request mapping, SSE streaming, tool grouping, redaction, and budget gate":
    let fakeKey = "AIzaSy_Test_Only_Fake_Key_0001"
    let box = CapturedTransport(
      nextResult: HttpTransportResult(
        ok: true,
        response: HttpResponse(
          statusCode: 200,
          body: $(%*{
            "candidates": [{
              "content": {
                "parts": [
                  {"text": "Checking files."},
                  {"functionCall": {"name": "dev_file_read", "args": {"path": "docs/SPEC.md"}}}
                ]
              },
              "finishReason": "STOP"
            }],
            "usageMetadata": {
              "promptTokenCount": 120,
              "candidatesTokenCount": 30,
              "totalTokenCount": 150
            }
          })
        )
      )
    )
    let btRes = newBudgetTracker(0.50)
    check(btRes.ok)

    let client = newGeminiLlmClient(GeminiConfig(
      apiKey: initSecret(fakeKey),
      model: "gemini-2.5-flash",
      budget: btRes.tracker,
      transport: some(makeMockTransport(box))
    ))

    let req = LlmRequest(
      systemPrompt: "Be concise.",
      messages: @[
        LlmMessage(role: lrUser, content: "Inspect"),
        LlmMessage(role: lrAssistant, content: "", toolCalls: @[
          LlmToolCall(id: "c1", name: "t1", arguments: %*{"a": 1}),
          LlmToolCall(id: "c2", name: "t2", arguments: %*{"b": 2})
        ]),
        LlmMessage(role: lrTool, name: "t1", toolCallId: "c1", content: """{"ok":true}"""),
        LlmMessage(role: lrTool, name: "t2", toolCallId: "c2", content: "plain text")
      ],
      tools: @[LlmToolSpec(name: "dev_file_read", description: "Read file",
        parameters: %*{"type": "object"})]
    )

    let res = client.generate(req)
    check(res.ok)
    check(res.response.content == "Checking files.")
    check(res.response.toolCalls.len == 1)
    check(res.response.toolCalls[0].name == "dev_file_read")
    check(res.response.usage.inputTokens == 120)
    check(res.response.usage.outputTokens == 30)

    # Verify v1beta URL, x-goog-api-key header, NO key in URL, and consecutive lrTool grouping
    check(box.callCount == 1)
    let sent = box.requests[0]
    check(sent.url == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
    check(not sent.url.contains(fakeKey))
    check((key: "x-goog-api-key", value: fakeKey) in sent.headers)
    let sentBody = parseJson(sent.body)
    check(sentBody["systemInstruction"]["parts"][0]["text"].getStr() == "Be concise.")
    check(sentBody["contents"].len == 3) # user, model, grouped user tool responses
    check(sentBody["contents"][2]["role"].getStr() == "user")
    check(sentBody["contents"][2]["parts"].len == 2)
    check(sentBody["contents"][2]["parts"][0]["functionResponse"]["response"]["ok"].getBool() == true)
    check(sentBody["contents"][2]["parts"][1]["functionResponse"]["response"]["result"].getStr() == "plain text")
    check(sentBody["tools"][0]["functionDeclarations"][0]["name"].getStr() == "dev_file_read")

    # SSE streaming + cumulative usageMetadata
    box.nextResult = HttpTransportResult(
      ok: true,
      response: HttpResponse(
        statusCode: 200,
        body: "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hello \"}]}}],\"usageMetadata\":{\"promptTokenCount\":50,\"candidatesTokenCount\":5,\"totalTokenCount\":55}}\n\n" &
              "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Gemini\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":50,\"candidatesTokenCount\":12,\"totalTokenCount\":62}}\n\n"
      )
    )
    let col = ChunkCollector()
    let sRes = client.generateStream(
      LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Stream")]),
      makeChunkCollector(col)
    )
    check(sRes.ok)
    check(col.chunks == @["Hello ", "Gemini"])
    check(sRes.response.content == "Hello Gemini")
    check(sRes.response.usage.outputTokens == 12)
    check(box.requests[1].url.endsWith(":streamGenerateContent?alt=sse"))

    # HTTP error echoing secret must be redacted
    box.nextResult = HttpTransportResult(
      ok: true,
      response: HttpResponse(statusCode: 401, body: "Invalid API key: " & fakeKey)
    )
    let errRes = client.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "Fail")]))
    check(not errRes.ok)
    check(errRes.error.get().kind == lekAuth)
    check(not errRes.error.get().message.contains(fakeKey))
    check(errRes.error.get().message.contains("[REDACTED]"))

    # Budget exhaustion must block pre-flight without calling transport
    let tinyBt = newBudgetTracker(0.000001)
    check(tinyBt.ok)
    let gatedBox = CapturedTransport()
    let gatedClient = newGeminiLlmClient(GeminiConfig(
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

    # Missing/empty candidates and promptFeedback.blockReason must fail closed
    let blockedResp = parseGeminiResponse("""{"promptFeedback":{"blockReason":"SAFETY"}}""", "gemini-2.5-flash")
    check(not blockedResp.ok)
    check(blockedResp.error.get().kind == lekProvider)
    check(blockedResp.error.get().code == "errGeminiBlocked")

    let emptyCandResp = parseGeminiResponse("""{"candidates":[]}""", "gemini-2.5-flash")
    check(not emptyCandResp.ok)
    check(emptyCandResp.error.get().kind == lekProvider)
    check(emptyCandResp.error.get().code == "errGeminiNoCandidates")

    let noCandResp = parseGeminiResponse("""{}""", "gemini-2.5-flash")
    check(not noCandResp.ok)
    check(noCandResp.error.get().kind == lekProvider)
    check(noCandResp.error.get().code == "errGeminiNoCandidates")

    let blockedSse = parseGeminiSseBody(
      "data: {\"promptFeedback\":{\"blockReason\":\"PROHIBITED_CONTENT\",\"secret\":\"" & fakeKey & "\"}}\n\n",
      "gemini-2.5-flash",
      nil,
      @[fakeKey]
    )
    check(not blockedSse.ok)
    check(blockedSse.error.get().kind == lekProvider)
    check(blockedSse.error.get().code == "errGeminiBlocked")
    check(not blockedSse.error.get().message.contains(fakeKey))

    let noCandSse = parseGeminiSseBody(
      "data: {\"candidates\":[]}\n\n",
      "gemini-2.5-flash",
      nil
    )
    check(not noCandSse.ok)
    check(noCandSse.error.get().kind == lekProvider)
    check(noCandSse.error.get().code == "errGeminiNoCandidates")

    # SSE stream with candidate followed by usageMetadata-only trailing event still succeeds
    let splitUsageCol = ChunkCollector()
    let splitUsageSse = parseGeminiSseBody(
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hi\"}]},\"finishReason\":\"STOP\"}]}\n\n" &
      "data: {\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":7,\"totalTokenCount\":17}}\n\n",
      "gemini-2.5-flash",
      makeChunkCollector(splitUsageCol)
    )
    check(splitUsageSse.ok)
    check(splitUsageSse.response.content == "hi")
    check(splitUsageSse.response.usage.outputTokens == 7)

  test "R3 & R4 regression (Gemini): token overflow, partial SSE merge, functionCall/args, and union schema":
    let gemOverflowResp = parseGeminiResponse(
      """{"candidates":[{"content":{"parts":[{"text":"ok"}]}}],"usageMetadata":{"promptTokenCount":9223372036854775807,"candidatesTokenCount":1}}""",
      "gemini-2.5-flash"
    )
    check(not gemOverflowResp.ok)
    check(gemOverflowResp.error.get().kind == lekParse)
    check(gemOverflowResp.error.get().code == "errInvalidUsageTokens")

    let gemOverflowSse = parseGeminiSseBody(
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"ok\"}]}}],\"usageMetadata\":{\"promptTokenCount\":9223372036854775807,\"candidatesTokenCount\":1}}\n\n",
      "gemini-2.5-flash",
      nil
    )
    check(not gemOverflowSse.ok)
    check(gemOverflowSse.error.get().kind == lekParse)
    check(gemOverflowSse.error.get().code == "errInvalidUsageTokens")

    let gemNegResp = parseGeminiResponse(
      """{"candidates":[{"content":{"parts":[{"text":"ok"}]}}],"usageMetadata":{"promptTokenCount":-1,"candidatesTokenCount":5}}""",
      "gemini-2.5-flash"
    )
    check(not gemNegResp.ok)
    check(gemNegResp.error.get().code == "errInvalidUsageTokens")

    # gemini.nim: partial SSE usageMetadata merge, cross-event overflow, functionCall/args validation
    let gemPartialSse = parseGeminiSseBody(
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hi \"}]}}],\"usageMetadata\":{\"promptTokenCount\":50}}\n\n" &
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"there\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"candidatesTokenCount\":12}}\n\n",
      "gemini-2.5-flash",
      nil
    )
    check(gemPartialSse.ok)
    check(gemPartialSse.response.usage.inputTokens == 50)
    check(gemPartialSse.response.usage.outputTokens == 12)
    check(gemPartialSse.response.usage.totalTokens == 62)

    let gemPartialOverflowSse = parseGeminiSseBody(
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hi\"}]}}],\"usageMetadata\":{\"promptTokenCount\":9223372036854775807}}\n\n" &
      "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"!\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"candidatesTokenCount\":1}}\n\n",
      "gemini-2.5-flash",
      nil
    )
    check(not gemPartialOverflowSse.ok)
    check(gemPartialOverflowSse.error.get().kind == lekParse)
    check(gemPartialOverflowSse.error.get().code == "errInvalidUsageTokens")

    let gemBadUsageMeta = parseGeminiResponse(
      """{"candidates":[{"content":{"parts":[{"text":"ok"}]}}],"usageMetadata":123}""",
      "gemini-2.5-flash"
    )
    check(not gemBadUsageMeta.ok)
    check(gemBadUsageMeta.error.get().code == "errInvalidUsageTokens")

    let gemNormArgs = parseGeminiResponse(
      """{"candidates":[{"content":{"parts":[{"functionCall":{"name":"t1","args":null}},{"functionCall":{"name":"t2"}}]}}]}""",
      "gemini-2.5-flash"
    )
    check(gemNormArgs.ok)
    check(gemNormArgs.response.toolCalls.len == 2)
    check(gemNormArgs.response.toolCalls[0].arguments.kind == JObject)
    check(gemNormArgs.response.toolCalls[1].arguments.kind == JObject)

    for badFcArgs in ["[1,2]", "\"str\"", "42"]:
      let badGemArgs = parseGeminiResponse(
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"t1\",\"args\":" & badFcArgs & "}}]}}]}",
        "gemini-2.5-flash"
      )
      check(not badGemArgs.ok)
      check(badGemArgs.error.get().kind == lekParse)
      check(badGemArgs.error.get().code == "errGeminiInvalidToolArgs")

    for badFc in ["\"bad\"", "{\"args\":{}}", "{\"name\":\"\",\"args\":{}}"]:
      let badGemFc = parseGeminiResponse(
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":" & badFc & "}]}}]}",
        "gemini-2.5-flash"
      )
      check(not badGemFc.ok)
      check(badGemFc.error.get().kind == lekParse)
      check(badGemFc.error.get().code == "errGeminiInvalidToolCall")

    let gemReqNullArgs = buildGeminiRequestBody(LlmRequest(
      messages: @[LlmMessage(
        role: lrAssistant,
        toolCalls: @[LlmToolCall(id: "c1", name: "t1", arguments: newJNull())]
      )]
    ))
    check(gemReqNullArgs["contents"][0]["parts"][0]["functionCall"]["args"].kind == JObject)

    # Normalisation des types union JSON Schema et tableaux sans items (ex. sql_tools) pour Gemini v1beta
    let gemReqUnionSchema = buildGeminiRequestBody(LlmRequest(
      messages: @[LlmMessage(role: lrUser, content: "check sql")],
      tools: @[LlmToolSpec(
        name: "sql_check",
        description: "SQL check",
        parameters: %*{
          "type": "object",
          "properties": {
            "assertions": {"type": "array"},
            "setupSql": {"type": ["string", "array"]},
            "optNote": {"type": ["null", "string"]}
          }
        }
      )]
    ))
    let props = gemReqUnionSchema["tools"][0]["functionDeclarations"][0]["parameters"]["properties"]
    check(props["assertions"]["type"].getStr() == "array")
    check(props["assertions"].hasKey("items"))
    check(props["assertions"]["items"]["type"].getStr() == "string")
    check(props["setupSql"]["type"].kind == JString)
    check(props["setupSql"]["type"].getStr() == "string")
    check(props["optNote"]["type"].kind == JString)
    check(props["optNote"]["type"].getStr() == "string")
    check(props["optNote"]["nullable"].getBool() == true)
