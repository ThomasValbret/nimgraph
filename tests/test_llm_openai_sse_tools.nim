## Suite de tests hors-ligne des cas limites SSE tool_calls OpenAI-compatible (R4).
import std/[unittest, json, options]
import llm/llm

suite "LLM OpenAI SSE Tool Calls Edge Cases (R4)":
  test "R4 regression (OpenAI): Probe 1, CaseA, CaseB, interleaved, swapped order, sequential implicit":
    let probe1 = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"c0\",\"function\":{\"name\":\"f0\",\"arguments\":\"{\\\"x\\\":\"}}," &
      "{\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"y\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"function\":{\"arguments\":\"1}\"}}," &
      "{\"function\":{\"arguments\":\"2}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(probe1.ok)
    check(probe1.response.toolCalls.len == 2)
    check(probe1.response.toolCalls[0].name == "f0")
    check(probe1.response.toolCalls[0].arguments["x"].getInt() == 1)
    check(probe1.response.toolCalls[1].name == "f1")
    check(probe1.response.toolCalls[1].arguments["y"].getInt() == 2)

    let caseA = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"exp0\",\"function\":{\"name\":\"fe\",\"arguments\":\"{\\\"b\\\":\"}}," &
      "{\"id\":\"imp0\",\"function\":{\"name\":\"fi\",\"arguments\":\"{\\\"a\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"function\":{\"arguments\":\"2}\"}}," &
      "{\"function\":{\"arguments\":\"1}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(caseA.ok)
    check(caseA.response.toolCalls.len == 2)
    check(caseA.response.toolCalls[0].id == "exp0")
    check(caseA.response.toolCalls[0].arguments["b"].getInt() == 2)
    check(caseA.response.toolCalls[1].id == "imp0")
    check(caseA.response.toolCalls[1].arguments["a"].getInt() == 1)

    let caseB = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"imp0\",\"function\":{\"name\":\"fi\",\"arguments\":\"{\\\"a\\\":\"}}," &
      "{\"index\":0,\"id\":\"exp0\",\"function\":{\"name\":\"fe\",\"arguments\":\"{\\\"b\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"function\":{\"arguments\":\"2}\"}}," &
      "{\"function\":{\"arguments\":\"1}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(caseB.ok)
    check(caseB.response.toolCalls.len == 2)
    check(caseB.response.toolCalls[0].id == "exp0")
    check(caseB.response.toolCalls[0].arguments["b"].getInt() == 2)
    check(caseB.response.toolCalls[1].id == "imp0")
    check(caseB.response.toolCalls[1].arguments["a"].getInt() == 1)

    let interleaved = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":1,\"id\":\"e1\",\"function\":{\"name\":\"fe1\",\"arguments\":\"{\\\"e1\\\":\"}}," &
      "{\"id\":\"i0\",\"function\":{\"name\":\"fi0\",\"arguments\":\"{\\\"i0\\\":\"}}," &
      "{\"index\":0,\"id\":\"e0\",\"function\":{\"name\":\"fe0\",\"arguments\":\"{\\\"e0\\\":\"}}," &
      "{\"id\":\"i1\",\"function\":{\"name\":\"fi1\",\"arguments\":\"{\\\"i1\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"function\":{\"arguments\":\"10}\"}}," &
      "{\"function\":{\"arguments\":\"20}\"}}," &
      "{\"index\":1,\"function\":{\"arguments\":\"11}\"}}," &
      "{\"function\":{\"arguments\":\"21}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(interleaved.ok)
    check(interleaved.response.toolCalls.len == 4)
    check(interleaved.response.toolCalls[0].id == "e0")
    check(interleaved.response.toolCalls[0].arguments["e0"].getInt() == 10)
    check(interleaved.response.toolCalls[1].id == "e1")
    check(interleaved.response.toolCalls[1].arguments["e1"].getInt() == 11)
    check(interleaved.response.toolCalls[2].id == "i0")
    check(interleaved.response.toolCalls[2].arguments["i0"].getInt() == 20)
    check(interleaved.response.toolCalls[3].id == "i1")
    check(interleaved.response.toolCalls[3].arguments["i1"].getInt() == 21)

    let swappedImplicit = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"i0\",\"function\":{\"name\":\"f0\",\"arguments\":\"{\\\"k\\\":\"}}," &
      "{\"id\":\"i1\",\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"k\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"id\":\"i1\",\"function\":{\"arguments\":\"2\"}}," &
      "{\"id\":\"i0\",\"function\":{\"arguments\":\"1\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"function\":{\"arguments\":\"0}\"}}," &
      "{\"function\":{\"arguments\":\"5}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(swappedImplicit.ok)
    check(swappedImplicit.response.toolCalls.len == 2)
    check(swappedImplicit.response.toolCalls[0].id == "i0")
    check(swappedImplicit.response.toolCalls[0].arguments["k"].getInt() == 15)
    check(swappedImplicit.response.toolCalls[1].id == "i1")
    check(swappedImplicit.response.toolCalls[1].arguments["k"].getInt() == 20)

    let seqImplicit = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"i0\",\"function\":{\"name\":\"f0\",\"arguments\":\"{\\\"a\\\":1\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"}\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"i1\",\"function\":{\"name\":\"f1\",\"arguments\":\"{\\\"b\\\":2\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(seqImplicit.ok)
    check(seqImplicit.response.toolCalls.len == 2)
    check(seqImplicit.response.toolCalls[0].arguments["a"].getInt() == 1)
    check(seqImplicit.response.toolCalls[1].arguments["b"].getInt() == 2)

  test "R4 regression (OpenAI): dedup, index validation, malformed tool_calls, and args normalization":
    # 3. openai_compat.nim: repeated id/name deduplication vs split name preservation
    let repMeta = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"call_abc\",\"function\":{\"name\":\"fn\",\"arguments\":\"{\\\"a\\\":\"}}," &
      "{\"id\":\"imp_xyz\",\"function\":{\"name\":\"imp_fn\",\"arguments\":\"{\\\"b\\\":\"}}" &
      "]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"call_abc\",\"function\":{\"name\":\"fn\",\"arguments\":\"1}\"}}," &
      "{\"id\":\"imp_xyz\",\"function\":{\"name\":\"imp_fn\",\"arguments\":\"2}\"}}" &
      "]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(repMeta.ok)
    check(repMeta.response.toolCalls.len == 2)
    check(repMeta.response.toolCalls[0].id == "call_abc")
    check(repMeta.response.toolCalls[0].name == "fn")
    check(repMeta.response.toolCalls[1].id == "imp_xyz")
    check(repMeta.response.toolCalls[1].name == "imp_fn")

    # 4. openai_compat.nim: index validation (neg, non-int fail; null falls back)
    let negIdx = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":-1,\"id\":\"c1\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not negIdx.ok)
    check(negIdx.error.get().kind == lekParse)
    check(negIdx.error.get().code == "errOpenAiInvalidToolCallIndex")

    for badIdxJson in ["\"0\"", "1.5", "true", "[]", "{}"]:
      let nonIntIdx = parseOpenAiSseBody(
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":" & badIdxJson & ",\"id\":\"c1\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}]}}]}\n\ndata: [DONE]\n\n",
        "gpt-4o-mini",
        nil
      )
      check(not nonIntIdx.ok)
      check(nonIntIdx.error.get().kind == lekParse)
      check(nonIntIdx.error.get().code == "errOpenAiInvalidToolCallIndex")

    let nullIdx = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":null,\"id\":\"c_null\",\"function\":{\"name\":\"fn\",\"arguments\":\"{\\\"k\\\":9}\"}}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(nullIdx.ok)
    check(nullIdx.response.toolCalls.len == 1)
    check(nullIdx.response.toolCalls[0].id == "c_null")
    check(nullIdx.response.toolCalls[0].arguments["k"].getInt() == 9)

    # 5. openai_compat.nim: malformed tool_calls, missing/malformed function, arguments variants
    let badRespTcArr = parseOpenAiResponse(
      """{"choices":[{"message":{"role":"assistant","tool_calls":"bad"}}]}""",
      "gpt-4o-mini"
    )
    check(not badRespTcArr.ok)
    check(badRespTcArr.error.get().code == "errOpenAiInvalidToolCall")

    let badSseTcArr = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":123}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not badSseTcArr.ok)
    check(badSseTcArr.error.get().code == "errOpenAiInvalidToolCall")

    let nonObjFrag = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[\"bad\"]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not nonObjFrag.ok)
    check(nonObjFrag.error.get().code == "errOpenAiInvalidToolCall")

    let badFnSse = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":\"bad\"}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not badFnSse.ok)
    check(badFnSse.error.get().code == "errOpenAiInvalidToolCall")

    let missingFnExp = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\"}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not missingFnExp.ok)
    check(missingFnExp.error.get().code == "errOpenAiInvalidToolCall")

    let missingFnImp = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c2\"}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not missingFnImp.ok)
    check(missingFnImp.error.get().code == "errOpenAiInvalidToolCall")

    let splitHeaderThenFn = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\"}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"fn\",\"arguments\":\"{\\\"a\\\":1}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" &
      "data: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(splitHeaderThenFn.ok)
    check(splitHeaderThenFn.response.toolCalls.len == 1)
    check(splitHeaderThenFn.response.toolCalls[0].arguments["a"].getInt() == 1)

    # Arguments normalization & non-object rejection across Response and SSE
    let respNullArgs = parseOpenAiResponse(
      """{"choices":[{"message":{"role":"assistant","tool_calls":[{"id":"c1","function":{"name":"fn","arguments":null}},{"id":"c2","function":{"name":"fn2","arguments":""}},{"id":"c3","function":{"name":"fn3"}}]}}]}""",
      "gpt-4o-mini"
    )
    check(respNullArgs.ok)
    check(respNullArgs.response.toolCalls.len == 3)
    for tc in respNullArgs.response.toolCalls:
      check(tc.arguments.kind == JObject)
      check(tc.arguments.len == 0)

    let sseArgsObjAndNull = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" &
      "{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"fn1\",\"arguments\":null}}," &
      "{\"index\":1,\"id\":\"c2\",\"function\":{\"name\":\"fn2\",\"arguments\":{\"a\":1}}}" &
      "]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(sseArgsObjAndNull.ok)
    check(sseArgsObjAndNull.response.toolCalls[0].arguments.kind == JObject)
    check(sseArgsObjAndNull.response.toolCalls[1].arguments["a"].getInt() == 1)

    let sseObjAfterStr = parseOpenAiSseBody(
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"fn\",\"arguments\":\"{\\\"a\\\":\"}}]}}]}\n\n" &
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":{\"b\":2}}}]}}]}\n\ndata: [DONE]\n\n",
      "gpt-4o-mini",
      nil
    )
    check(not sseObjAfterStr.ok)
    check(sseObjAfterStr.error.get().code == "errOpenAiInvalidToolArgs")

    for badArgLiteral in ["\"123\"", "\"[1,2]\"", "\"\\\"x\\\"\"", "\"null\"", "123"]:
      let badRespArg = parseOpenAiResponse(
        "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"name\":\"fn\",\"arguments\":" & badArgLiteral & "}}]}}]}",
        "gpt-4o-mini"
      )
      check(not badRespArg.ok)
      check(badRespArg.error.get().code == "errOpenAiInvalidToolArgs")

      let badSseArg = parseOpenAiSseBody(
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"fn\",\"arguments\":" & badArgLiteral & "}}]}}]}\n\ndata: [DONE]\n\n",
        "gpt-4o-mini",
        nil
      )
      check(not badSseArg.ok)
      check(badSseArg.error.get().code == "errOpenAiInvalidToolArgs")
