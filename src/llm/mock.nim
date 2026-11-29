## Client LLM simulé hors-ligne (séquence, motif, écho) avec streaming UTF-8 et garde budgétaire (I1, SPEC 8.3).
import std/[locks, json, options, strutils, unicode]
import ./[types, budget]

type
  MockMode* = enum
    mmSequence = "sequence"
    mmPattern = "pattern"
    mmEcho = "echo"

  MockRule* = object
    containsText*: string
    response*: LlmResponse
    chunks*: seq[string]
    error*: Option[LlmError]
    postSend*: bool

  MockLlmConfig* = object
    model*: string
    mode*: MockMode
    rules*: seq[MockRule]
    defaultResponse*: LlmResponse
    streamChunkSize*: int
    budget*: BudgetTracker
    accountingPort*: Option[LlmAccountingPort]
    retryEnabled*: bool = true
    maxTransportRetries*: int = 1
    simulatePostSendTimeout*: bool = false

  MockStateObj = object
    lock: Lock
    initialized: bool
    cursor: int

  MockState = ref MockStateObj

  MockChunkBox = ref object
    chunks: seq[string]

proc `=destroy`(s: MockStateObj) =
  if s.initialized:
    deinitLock(s.lock)

proc splitUtf8Chunks(text: string, chunkSize: int): seq[string] =
  if text.len == 0:
    result = @[]
    return
  let size = if chunkSize > 0: chunkSize else: 8
  let runes = toRunes(text)
  var chunks: seq[string] = @[]
  var i = 0
  while i < runes.len:
    let endIdx = min(i + size, runes.len)
    chunks.add($runes[i ..< endIdx])
    i = endIdx
  result = chunks

proc lastUserOrCombinedText(req: LlmRequest): string =
  for i in countdown(req.messages.len - 1, 0):
    if req.messages[i].role == lrUser:
      result = req.messages[i].content
      return
  var parts: seq[string] = @[]
  if req.systemPrompt.len > 0:
    parts.add(req.systemPrompt)
  for msg in req.messages:
    if msg.content.len > 0:
      parts.add(msg.content)
  result = parts.join("\n")

proc allRequestText(req: LlmRequest): string =
  var parts: seq[string] = @[]
  if req.systemPrompt.len > 0:
    parts.add(req.systemPrompt)
  for msg in req.messages:
    if msg.content.len > 0:
      parts.add(msg.content)
  result = parts.join("\n")

proc fillSyntheticUsage(resp: var LlmResponse, req: LlmRequest, effectiveModel: string) =
  if resp.model.len == 0:
    resp.model = effectiveModel
  if resp.finishReason.len == 0:
    resp.finishReason = if resp.toolCalls.len > 0: "tool_calls" else: "stop"
  if resp.usage.inputTokens == 0 and resp.usage.outputTokens == 0 and resp.usage.totalTokens == 0:
    var inChars = req.systemPrompt.len
    for msg in req.messages:
      inChars = inChars + msg.content.len
    let inTok = max(1'i64, int64(inChars div 4) + 1'i64)
    var outChars = resp.content.len
    for tc in resp.toolCalls:
      outChars = outChars + tc.name.len
      if not tc.arguments.isNil:
        outChars = outChars + ($tc.arguments).len
    let outTok = max(1'i64, int64(outChars div 4) + 1'i64)
    resp.usage = LlmUsage(
      inputTokens: inTok,
      outputTokens: outTok,
      totalTokens: satAddInt64(inTok, outTok),
      estimatedCostEur: estimateCostEur(inTok, outTok, pricingForModel(effectiveModel))
    )
  elif resp.usage.totalTokens == 0:
    resp.usage.totalTokens = satAddInt64(resp.usage.inputTokens, resp.usage.outputTokens)

proc executeMock(cfg: MockLlmConfig, st: MockState, effectiveModel: string,
                 req: LlmRequest, onChunk: LlmChunkProc, streaming: bool): LlmResult {.gcsafe.} =
  let reqModel = if req.model.len > 0: req.model else: effectiveModel
  let pricing = pricingForModel(reqModel)
  let chunkBox = MockChunkBox()

  let execRes = executeWithAttemptAccounting(
    cfg.budget,
    cfg.accountingPort,
    req,
    pricing,
    cfg.retryEnabled,
    cfg.maxTransportRetries,
    preValidate = proc(): Option[LlmError] {.gcsafe.} =
      result = none(LlmError)
    ,
    attemptCall = proc(attemptIdx: int): tuple[res: LlmResult, postSendTimeout: bool] {.gcsafe.} =
      discard attemptIdx
      if cfg.simulatePostSendTimeout:
        result = (
          res: llmErr(makeLlmError(lekTimeout, "errMockPostSendTimeout",
            "Simulated post-send timeout", retryable = true)),
          postSendTimeout: true
        )
        return

      var matchedRule = MockRule()
      var hasMatch = false
      case cfg.mode
      of mmSequence:
        var idx = 0
        acquire(st.lock)
        try:
          idx = st.cursor
          if idx < cfg.rules.len:
            st.cursor = idx + 1
        finally:
          release(st.lock)
        if idx < cfg.rules.len:
          matchedRule = cfg.rules[idx]
          hasMatch = true
        elif cfg.defaultResponse.content.len > 0 or cfg.defaultResponse.toolCalls.len > 0 or
             cfg.defaultResponse.finishReason.len > 0:
          matchedRule = MockRule(response: cfg.defaultResponse)
          hasMatch = true
        else:
          result = (
            res: llmErr(makeLlmError(lekNotFound, "errMockExhausted", "Mock sequence rules exhausted")),
            postSendTimeout: false
          )
          return
      of mmPattern:
        let haystack = allRequestText(req)
        for r in cfg.rules:
          if r.containsText.len == 0 or haystack.contains(r.containsText):
            matchedRule = r
            hasMatch = true
            break
        if not hasMatch:
          matchedRule = MockRule(response: cfg.defaultResponse)
          hasMatch = true
      of mmEcho:
        let echoed = lastUserOrCombinedText(req)
        matchedRule = MockRule(
          response: LlmResponse(
            model: reqModel,
            content: echoed,
            finishReason: "stop"
          )
        )
        hasMatch = true

      if matchedRule.error.isSome:
        result = (res: llmErr(matchedRule.error.get()), postSendTimeout: matchedRule.postSend)
        return

      var resp = matchedRule.response
      fillSyntheticUsage(resp, req, reqModel)
      if streaming and not onChunk.isNil:
        chunkBox.chunks = if matchedRule.chunks.len > 0:
                            matchedRule.chunks
                          else:
                            splitUtf8Chunks(resp.content, cfg.streamChunkSize)
      result = (res: llmOk(resp), postSendTimeout: false)
  )

  if execRes.ok and streaming and not onChunk.isNil:
    for c in chunkBox.chunks:
      if c.len > 0:
        onChunk(c)

  result = execRes

proc newMockLlmClient*(cfg: MockLlmConfig): LlmClient =
  ## Construit un client LLM mock hors-ligne selon la configuration fournie (I1, SPEC 8.3).
  let effectiveModel = if cfg.model.len > 0: cfg.model else: "mock-1.0"
  let localCfg = cfg
  var st = MockState(cursor: 0)
  initLock(st.lock)
  st.initialized = true

  result = LlmClient(
    kind: lpMock,
    model: effectiveModel,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      result = executeMock(localCfg, st, effectiveModel, req, nil, streaming = false)
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      result = executeMock(localCfg, st, effectiveModel, req, onChunk, streaming = true)
  )

proc newScriptedMockClient*(responses: seq[LlmResponse], model: string = "mock-1.0"): LlmClient =
  ## Construit un client LLM mock séquentiel à partir d'une liste de réponses (SPEC 8.3).
  var rules: seq[MockRule] = @[]
  for r in responses:
    rules.add(MockRule(response: r))
  result = newMockLlmClient(MockLlmConfig(
    model: model,
    mode: mmSequence,
    rules: rules
  ))

proc newEchoMockClient*(model: string = "mock-1.0"): LlmClient =
  ## Construit un client LLM mock renvoyant le dernier message utilisateur (SPEC 8.3).
  result = newMockLlmClient(MockLlmConfig(
    model: model,
    mode: mmEcho
  ))
