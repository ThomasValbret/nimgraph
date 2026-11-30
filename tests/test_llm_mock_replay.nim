## Suite de tests hors-ligne des clients MockLlmClient et ReplayLlmClient (T4, T5, R28).
import std/[unittest, json, options, strutils, os]
import llm/llm
import llm_test_support

suite "LLM Mock & Replay Clients (T4, T5, R28)":
  test "MockLlmClient modes, UTF-8 safe streaming, tool calls, and errors":
    # Sequence mode + exhaustion
    let seqClient = newScriptedMockClient(@[
      LlmResponse(
        content: "Héllo 🌍 world",
        toolCalls: @[LlmToolCall(id: "c1", name: "dev_file_read", arguments: %*{"path": "README.md"})]
      )
    ])
    let col = ChunkCollector()
    let s1 = seqClient.generateStream(
      LlmRequest(messages: @[LlmMessage(role: lrUser, content: "hi")]),
      makeChunkCollector(col)
    )
    check(s1.ok)
    check(col.chunks.join("") == "Héllo 🌍 world")
    check(s1.response.toolCalls.len == 1)
    check(s1.response.toolCalls[0].name == "dev_file_read")

    let exhausted = seqClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "again")]))
    check(not exhausted.ok)
    check(exhausted.error.get().kind == lekNotFound)

    # Pattern mode + simulated error
    let patClient = newMockLlmClient(MockLlmConfig(
      mode: mmPattern,
      rules: @[
        MockRule(containsText: "fail", error: some(makeLlmError(lekRateLimit, "errRate", "slow down"))),
        MockRule(containsText: "sql", response: LlmResponse(content: "SELECT 1"))
      ],
      defaultResponse: LlmResponse(content: "fallback")
    ))
    let rFail = patClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "please fail")]))
    check(not rFail.ok)
    check(rFail.error.get().kind == lekRateLimit)
    let rSql = patClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "run sql check")]))
    check(rSql.ok)
    check(rSql.response.content == "SELECT 1")
    let rDef = patClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "other")]))
    check(rDef.ok)
    check(rDef.response.content == "fallback")

    # Echo mode
    let echoClient = newEchoMockClient()
    let rEcho = echoClient.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "ping")]))
    check(rEcho.ok)
    check(rEcho.response.content == "ping")

  test "T4, T5, R28: ReplayLlmClient strict schemaVersion, canonical round-trip, and modes":
    # Reject missing / invalid schemaVersion
    check(not replayTraceFromJson(%*{"entries": []}).ok)
    check(not replayTraceFromJson(%*{"schemaVersion": 1, "entries": []}).ok)
    check(not replayTraceFromJson(%*{"schemaVersion": "2.0", "entries": []}).ok)
    let badClient = newReplayLlmClient(ReplayTrace(schemaVersion: "2.0", entries: @[]))
    check(not badClient.ok)
    check(badClient.error.get().kind == lekVersion)

    # Reject negative usage fields, non-finite cost, and non-object toolCall.arguments
    for badUsage in [
      %*{"inputTokens": -1},
      %*{"outputTokens": -2},
      %*{"totalTokens": -3},
      %*{"estimatedCostEur": -0.5}
    ]:
      let badTraceRes = replayTraceFromJson(%*{
        "schemaVersion": "1.0",
        "entries": [{"response": {"content": "ok", "usage": badUsage}}]
      })
      check(not badTraceRes.ok)
      check(badTraceRes.error.get().kind == lekParse)

    var nanUsageNode = %*{"schemaVersion": "1.0", "entries": [{"response": {"content": "ok", "usage": {}}}]}
    nanUsageNode["entries"][0]["response"]["usage"]["estimatedCostEur"] = newJFloat(NaN)
    let nanTraceRes = replayTraceFromJson(nanUsageNode)
    check(not nanTraceRes.ok)
    check(nanTraceRes.error.get().kind == lekParse)

    for badArgs in [%*123, %*["a"], %*"str"]:
      let badTcRes = replayTraceFromJson(%*{
        "schemaVersion": "1.0",
        "entries": [{"response": {"toolCalls": [{"name": "t", "arguments": badArgs}]}}]
      })
      check(not badTcRes.ok)
      check(badTcRes.error.get().kind == lekParse)

    let nullArgsRes = replayTraceFromJson(%*{
      "schemaVersion": "1.0",
      "entries": [{"response": {"toolCalls": [{"name": "t", "arguments": nil}]}}]
    })
    check(nullArgsRes.ok)
    check(nullArgsRes.trace.entries[0].response.toolCalls[0].arguments.kind == JObject)

    # computeRequestKey includes temperature and maxTokens when isSome
    let reqBase = LlmRequest(model: "m", messages: @[LlmMessage(role: lrUser, content: "hi")])
    let reqTempA = LlmRequest(model: "m", messages: @[LlmMessage(role: lrUser, content: "hi")], temperature: some(0.1))
    let reqTempB = LlmRequest(model: "m", messages: @[LlmMessage(role: lrUser, content: "hi")], temperature: some(0.9))
    let reqMax = LlmRequest(model: "m", messages: @[LlmMessage(role: lrUser, content: "hi")], maxTokens: some(64))
    check(computeRequestKey(reqBase) != computeRequestKey(reqTempA))
    check(computeRequestKey(reqTempA) != computeRequestKey(reqTempB))
    check(computeRequestKey(reqBase) != computeRequestKey(reqMax))

    let req1 = LlmRequest(
      model: "gemini-2.5-flash",
      systemPrompt: "sys",
      messages: @[LlmMessage(role: lrUser, content: "first")]
    )
    let req2 = LlmRequest(
      model: "gemini-2.5-flash",
      systemPrompt: "sys",
      messages: @[LlmMessage(role: lrUser, content: "second")]
    )
    let trace = ReplayTrace(
      schemaVersion: CurrentLlmSchemaVersion,
      entries: @[
        ReplayEntry(
          requestKey: computeRequestKey(req1),
          model: "gemini-2.5-flash",
          response: LlmResponse(content: "ans1", finishReason: "STOP"),
          chunks: @["an", "s1"]
        ),
        ReplayEntry(
          requestKey: computeRequestKey(req2),
          model: "gemini-2.5-flash",
          response: LlmResponse(content: "ans2", finishReason: "STOP")
        ),
        ReplayEntry(
          requestKey: "err_key",
          model: "gemini-2.5-flash",
          error: some(makeLlmError(lekRateLimit, "errReplayedRate", "replayed error"))
        )
      ]
    )

    let tmpDir = getTempDir() / ("nimgraph_test_replay_" & $getCurrentProcessId())
    createDir(tmpDir)
    let tracePath = tmpDir / "trace.json"
    try:
      check(saveReplayTrace(tracePath, trace).isNone)
      let reloaded = loadReplayTrace(tracePath)
      check(reloaded.ok)
      check($replayTraceToJson(reloaded.trace) == $replayTraceToJson(trace))

      # Sequential mode + stream
      let seqRep = newReplayLlmClient(reloaded.trace, mode = rmSequential)
      check(seqRep.ok)
      let col = ChunkCollector()
      let g1 = seqRep.client.generateStream(req1, makeChunkCollector(col))
      check(g1.ok)
      check(col.chunks == @["an", "s1"])
      let g2 = seqRep.client.generate(req2)
      check(g2.ok)
      check(g2.response.content == "ans2")
      let gErr = seqRep.client.generate(req1)
      check(not gErr.ok)
      check(gErr.error.get().code == "errReplayedRate")
      let g3 = seqRep.client.generate(req1)
      check(not g3.ok)
      check(g3.error.get().kind == lekNotFound)

      # By-request-key mode
      let keyRep = newReplayLlmClient(reloaded.trace, mode = rmByRequestKey)
      check(keyRep.ok)
      check(keyRep.client.generate(req2).response.content == "ans2")
      check(keyRep.client.generate(req1).response.content == "ans1")
      let miss = keyRep.client.generate(LlmRequest(model: "gemini-2.5-flash",
        messages: @[LlmMessage(role: lrUser, content: "unknown")]))
      check(not miss.ok)
      check(miss.error.get().kind == lekNotFound)
    finally:
      if dirExists(tmpDir):
        removeDir(tmpDir)

  test "R3 & R4 regression (replay & mock): null response handling and satAddInt64":
    # replay.nim: error-only entry with explicit "response": null succeeds; both null/absent fail closed
    let errWithNullResp = replayTraceFromJson(%*{
      "schemaVersion": "1.0",
      "entries": [{
        "error": {"kind": "http", "code": "e500", "message": "boom"},
        "response": newJNull()
      }]
    })
    check(errWithNullResp.ok)
    check(errWithNullResp.trace.entries.len == 1)
    check(errWithNullResp.trace.entries[0].error.isSome)
    check(errWithNullResp.trace.entries[0].error.get().code == "e500")

    let bothNull = replayTraceFromJson(%*{
      "schemaVersion": "1.0",
      "entries": [{"error": newJNull(), "response": newJNull()}]
    })
    check(not bothNull.ok)
    check(bothNull.error.get().kind == lekParse)
    check(bothNull.error.get().code == "errMissingReplayOutcome")

    let bothAbsent = replayTraceFromJson(%*{
      "schemaVersion": "1.0",
      "entries": [{}]
    })
    check(not bothAbsent.ok)
    check(bothAbsent.error.get().kind == lekParse)
    check(bothAbsent.error.get().code == "errMissingReplayOutcome")

    # mock.nim: high(int64) token addition saturates without OverflowDefect
    let satMock = newScriptedMockClient(@[
      LlmResponse(
        content: "saturated",
        usage: LlmUsage(inputTokens: high(int64), outputTokens: 1'i64, totalTokens: 0'i64)
      )
    ])
    let satRes = satMock.generate(LlmRequest(messages: @[LlmMessage(role: lrUser, content: "hi")]))
    check(satRes.ok)
    check(satRes.response.usage.totalTokens == high(int64))
