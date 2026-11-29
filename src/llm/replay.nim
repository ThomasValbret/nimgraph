# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Client LLM de rejeu déterministe versionné (I2, R9, R12, R28, SPEC 8.3).
import std/[locks, json, options, os, unicode, math]
import ./types

type
  ReplayMatchMode* = enum
    rmSequential = "sequential"
    rmByRequestKey = "by_request_key"

  ReplayEntry* = object
    requestKey*: string
    model*: string
    response*: LlmResponse
    chunks*: seq[string]
    error*: Option[LlmError]

  ReplayTrace* = object
    schemaVersion*: string
    entries*: seq[ReplayEntry]

  ReplayTraceResult* = object
    ok*: bool
    trace*: ReplayTrace
    error*: Option[LlmError]

  ReplayStateObj = object
    lock: Lock
    initialized: bool
    cursor: int

  ReplayState = ref ReplayStateObj

proc `=destroy`(s: ReplayStateObj) =
  if s.initialized:
    deinitLock(s.lock)

proc splitReplayChunks(text: string, chunkSize: int = 8): seq[string] =
  if text.len == 0:
    result = @[]
    return
  let runes = toRunes(text)
  var chunks: seq[string] = @[]
  var i = 0
  while i < runes.len:
    let endIdx = min(i + chunkSize, runes.len)
    chunks.add($runes[i ..< endIdx])
    i = endIdx
  result = chunks

proc toolCallToJson(tc: LlmToolCall): JsonNode =
  var obj = newJObject()
  obj["arguments"] = canonicalLlmJson(tc.arguments)
  obj["id"] = %tc.id
  obj["name"] = %tc.name
  result = canonicalLlmJson(obj)

proc messageToJson(msg: LlmMessage): JsonNode =
  var obj = newJObject()
  obj["content"] = %msg.content
  obj["name"] = %msg.name
  obj["role"] = %($msg.role)
  var tcs = newJArray()
  for tc in msg.toolCalls:
    tcs.add(toolCallToJson(tc))
  obj["toolCallId"] = %msg.toolCallId
  obj["toolCalls"] = tcs
  result = canonicalLlmJson(obj)

proc toolSpecToJson(ts: LlmToolSpec): JsonNode =
  var obj = newJObject()
  obj["description"] = %ts.description
  obj["name"] = %ts.name
  obj["parameters"] = canonicalLlmJson(ts.parameters)
  result = canonicalLlmJson(obj)

proc computeRequestKey*(req: LlmRequest, defaultModel: string = ""): string =
  ## Calcule une clé canonique déterministe sans SHA-1 pour indexer une requête LLM (R12).
  let effectiveModel = if req.model.len > 0: req.model else: defaultModel
  var obj = newJObject()
  var msgs = newJArray()
  for m in req.messages:
    msgs.add(messageToJson(m))
  var tools = newJArray()
  for t in req.tools:
    tools.add(toolSpecToJson(t))
  obj["messages"] = msgs
  obj["model"] = %effectiveModel
  obj["responseSchema"] = canonicalLlmJson(req.responseSchema)
  obj["systemPrompt"] = %req.systemPrompt
  obj["tools"] = tools
  if req.temperature.isSome:
    obj["temperature"] = %req.temperature.get()
  if req.maxTokens.isSome:
    obj["maxTokens"] = %req.maxTokens.get()
  result = $canonicalLlmJson(obj)

proc usageToJson(u: LlmUsage): JsonNode =
  var obj = newJObject()
  obj["estimatedCostEur"] = %u.estimatedCostEur
  obj["inputTokens"] = %u.inputTokens
  obj["outputTokens"] = %u.outputTokens
  obj["totalTokens"] = %u.totalTokens
  result = canonicalLlmJson(obj)

proc responseToJson(r: LlmResponse): JsonNode =
  var obj = newJObject()
  obj["content"] = %r.content
  obj["finishReason"] = %r.finishReason
  obj["model"] = %r.model
  obj["rawMeta"] = canonicalLlmJson(r.rawMeta)
  var tcs = newJArray()
  for tc in r.toolCalls:
    tcs.add(toolCallToJson(tc))
  obj["toolCalls"] = tcs
  obj["usage"] = usageToJson(r.usage)
  result = canonicalLlmJson(obj)

proc errorToJson(e: LlmError): JsonNode =
  var obj = newJObject()
  obj["code"] = %e.code
  obj["httpStatus"] = %e.httpStatus
  obj["kind"] = %($e.kind)
  obj["message"] = %e.message
  obj["meta"] = canonicalLlmJson(e.meta)
  obj["retryable"] = %e.retryable
  result = canonicalLlmJson(obj)

proc replayTraceToJson*(trace: ReplayTrace): JsonNode =
  ## Sérialise une ReplayTrace en JSON canonique versionné 1.0 (I2, R12, R28).
  var obj = newJObject()
  var entriesArr = newJArray()
  for e in trace.entries:
    var eo = newJObject()
    var chunksArr = newJArray()
    for c in e.chunks:
      chunksArr.add(%c)
    eo["chunks"] = chunksArr
    if e.error.isSome:
      eo["error"] = errorToJson(e.error.get())
    else:
      eo["error"] = newJNull()
    eo["model"] = %e.model
    eo["requestKey"] = %e.requestKey
    eo["response"] = responseToJson(e.response)
    entriesArr.add(eo)
  obj["entries"] = entriesArr
  obj["schemaVersion"] = %CurrentLlmSchemaVersion
  result = canonicalLlmJson(obj)

proc parseLlmErrorKind(s: string): Option[LlmErrorKind] =
  case s
  of "invalid_request": result = some(lekInvalidRequest)
  of "auth": result = some(lekAuth)
  of "budget": result = some(lekBudget)
  of "rate_limit": result = some(lekRateLimit)
  of "http": result = some(lekHttp)
  of "network": result = some(lekNetwork)
  of "timeout": result = some(lekTimeout)
  of "parse": result = some(lekParse)
  of "version": result = some(lekVersion)
  of "not_found": result = some(lekNotFound)
  of "provider": result = some(lekProvider)
  else: result = none(LlmErrorKind)

proc parseToolCallsFromJson(node: JsonNode): tuple[ok: bool, calls: seq[LlmToolCall], err: Option[LlmError]] =
  if node.isNil or node.kind == JNull:
    result = (true, @[], none(LlmError))
    return
  if node.kind != JArray:
    result = (false, @[], some(makeLlmError(lekParse, "errInvalidToolCalls", "toolCalls must be a JSON array")))
    return
  var calls: seq[LlmToolCall] = @[]
  for item in node.items:
    if item.kind != JObject or not item.hasKey("name") or item["name"].kind != JString:
      result = (false, @[], some(makeLlmError(lekParse, "errInvalidToolCallItem", "Each toolCall requires string 'name'")))
      return
    var tcId = ""
    if item.hasKey("id"):
      if item["id"].kind != JString:
        result = (false, @[], some(makeLlmError(lekParse, "errInvalidToolCallItem", "toolCall.id must be a string")))
        return
      tcId = item["id"].getStr()
    var argsNode = newJObject()
    if item.hasKey("arguments") and item["arguments"].kind != JNull:
      if item["arguments"].kind != JObject:
        result = (false, @[], some(makeLlmError(lekParse, "errInvalidToolCallItem", "toolCall.arguments must be a JSON object or null")))
        return
      argsNode = canonicalLlmJson(item["arguments"])
    calls.add(LlmToolCall(id: tcId, name: item["name"].getStr(), arguments: argsNode))
  result = (true, calls, none(LlmError))

proc parseUsageFromJson(node: JsonNode): tuple[ok: bool, usage: LlmUsage, err: Option[LlmError]] =
  if node.isNil or node.kind == JNull:
    result = (true, LlmUsage(), none(LlmError))
    return
  if node.kind != JObject:
    result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "usage must be a JSON object")))
    return
  var u = LlmUsage()
  if node.hasKey("inputTokens"):
    if node["inputTokens"].kind != JInt:
      result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "inputTokens must be an integer")))
      return
    u.inputTokens = node["inputTokens"].getBiggestInt()
    if u.inputTokens < 0'i64:
      result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "inputTokens must be >= 0")))
      return
  if node.hasKey("outputTokens"):
    if node["outputTokens"].kind != JInt:
      result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "outputTokens must be an integer")))
      return
    u.outputTokens = node["outputTokens"].getBiggestInt()
    if u.outputTokens < 0'i64:
      result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "outputTokens must be >= 0")))
      return
  if node.hasKey("totalTokens"):
    if node["totalTokens"].kind != JInt:
      result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "totalTokens must be an integer")))
      return
    u.totalTokens = node["totalTokens"].getBiggestInt()
    if u.totalTokens < 0'i64:
      result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "totalTokens must be >= 0")))
      return
  if node.hasKey("estimatedCostEur"):
    if node["estimatedCostEur"].kind notin {JFloat, JInt}:
      result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "estimatedCostEur must be numeric")))
      return
    u.estimatedCostEur = node["estimatedCostEur"].getFloat()
    let fc = classify(u.estimatedCostEur)
    if fc in {fcNan, fcInf, fcNegInf} or u.estimatedCostEur < 0.0:
      result = (false, LlmUsage(), some(makeLlmError(lekParse, "errInvalidUsage", "estimatedCostEur must be finite and >= 0")))
      return
  result = (true, u, none(LlmError))

proc parseErrorFromJson(node: JsonNode): tuple[ok: bool, errVal: Option[LlmError], parseErr: Option[LlmError]] =
  if node.isNil or node.kind == JNull:
    result = (true, none(LlmError), none(LlmError))
    return
  if node.kind != JObject:
    result = (false, none(LlmError), some(makeLlmError(lekParse, "errInvalidReplayError", "entry.error must be a JSON object or null")))
    return
  if not node.hasKey("kind") or node["kind"].kind != JString:
    result = (false, none(LlmError), some(makeLlmError(lekParse, "errInvalidReplayError", "entry.error.kind must be a string")))
    return
  let kindOpt = parseLlmErrorKind(node["kind"].getStr())
  if kindOpt.isNone:
    result = (false, none(LlmError), some(makeLlmError(lekParse, "errInvalidReplayError", "Unknown entry.error.kind")))
    return
  var code = ""
  if node.hasKey("code"):
    if node["code"].kind != JString:
      result = (false, none(LlmError), some(makeLlmError(lekParse, "errInvalidReplayError", "entry.error.code must be a string")))
      return
    code = node["code"].getStr()
  var msg = ""
  if node.hasKey("message"):
    if node["message"].kind != JString:
      result = (false, none(LlmError), some(makeLlmError(lekParse, "errInvalidReplayError", "entry.error.message must be a string")))
      return
    msg = node["message"].getStr()
  var status = 0
  if node.hasKey("httpStatus"):
    if node["httpStatus"].kind != JInt:
      result = (false, none(LlmError), some(makeLlmError(lekParse, "errInvalidReplayError", "entry.error.httpStatus must be an integer")))
      return
    status = node["httpStatus"].getInt()
  var retryable = false
  if node.hasKey("retryable"):
    if node["retryable"].kind != JBool:
      result = (false, none(LlmError), some(makeLlmError(lekParse, "errInvalidReplayError", "entry.error.retryable must be a boolean")))
      return
    retryable = node["retryable"].getBool()
  let metaNode = if node.hasKey("meta"): canonicalLlmJson(node["meta"]) else: newJNull()
  result = (
    true,
    some(makeLlmError(kindOpt.get(), code, msg, status, retryable, metaNode)),
    none(LlmError)
  )

proc parseResponseFromJson(node: JsonNode): tuple[ok: bool, resp: LlmResponse, err: Option[LlmError]] =
  if node.isNil or node.kind != JObject:
    result = (false, LlmResponse(), some(makeLlmError(lekParse, "errInvalidReplayResponse", "entry.response must be a JSON object")))
    return
  var resp = LlmResponse()
  if node.hasKey("model"):
    if node["model"].kind != JString:
      result = (false, LlmResponse(), some(makeLlmError(lekParse, "errInvalidReplayResponse", "response.model must be a string")))
      return
    resp.model = node["model"].getStr()
  if node.hasKey("content"):
    if node["content"].kind != JString:
      result = (false, LlmResponse(), some(makeLlmError(lekParse, "errInvalidReplayResponse", "response.content must be a string")))
      return
    resp.content = node["content"].getStr()
  if node.hasKey("finishReason"):
    if node["finishReason"].kind != JString:
      result = (false, LlmResponse(), some(makeLlmError(lekParse, "errInvalidReplayResponse", "response.finishReason must be a string")))
      return
    resp.finishReason = node["finishReason"].getStr()
  if node.hasKey("toolCalls"):
    let tcRes = parseToolCallsFromJson(node["toolCalls"])
    if not tcRes.ok:
      result = (false, LlmResponse(), tcRes.err)
      return
    resp.toolCalls = tcRes.calls
  if node.hasKey("usage"):
    let uRes = parseUsageFromJson(node["usage"])
    if not uRes.ok:
      result = (false, LlmResponse(), uRes.err)
      return
    resp.usage = uRes.usage
  resp.rawMeta = if node.hasKey("rawMeta"): canonicalLlmJson(node["rawMeta"]) else: newJNull()
  result = (true, resp, none(LlmError))

proc replayTraceFromJson*(node: JsonNode): ReplayTraceResult =
  ## Décode une ReplayTrace depuis JSON en exigeant schemaVersion == "1.0" (I2, R9, R28).
  let verErr = checkLlmSchemaVersion(node)
  if verErr.isSome:
    result = ReplayTraceResult(ok: false, trace: ReplayTrace(), error: verErr)
    return
  if not node.hasKey("entries") or node["entries"].kind != JArray:
    result = ReplayTraceResult(
      ok: false,
      trace: ReplayTrace(),
      error: some(makeLlmError(lekParse, "errMissingReplayEntries", "ReplayTrace requires array field 'entries'"))
    )
    return

  var entries: seq[ReplayEntry] = @[]
  for item in node["entries"].items:
    if item.kind != JObject:
      result = ReplayTraceResult(
        ok: false,
        trace: ReplayTrace(),
        error: some(makeLlmError(lekParse, "errInvalidReplayEntry", "Each replay entry must be a JSON object"))
      )
      return
    var reqKey = ""
    if item.hasKey("requestKey"):
      if item["requestKey"].kind != JString:
        result = ReplayTraceResult(
          ok: false,
          trace: ReplayTrace(),
          error: some(makeLlmError(lekParse, "errInvalidReplayEntry", "entry.requestKey must be a string"))
        )
        return
      reqKey = item["requestKey"].getStr()
    var model = ""
    if item.hasKey("model"):
      if item["model"].kind != JString:
        result = ReplayTraceResult(
          ok: false,
          trace: ReplayTrace(),
          error: some(makeLlmError(lekParse, "errInvalidReplayEntry", "entry.model must be a string"))
        )
        return
      model = item["model"].getStr()
    var chunks: seq[string] = @[]
    if item.hasKey("chunks"):
      if item["chunks"].kind != JArray:
        result = ReplayTraceResult(
          ok: false,
          trace: ReplayTrace(),
          error: some(makeLlmError(lekParse, "errInvalidReplayEntry", "entry.chunks must be a string array"))
        )
        return
      for ch in item["chunks"].items:
        if ch.kind != JString:
          result = ReplayTraceResult(
            ok: false,
            trace: ReplayTrace(),
            error: some(makeLlmError(lekParse, "errInvalidReplayEntry", "entry.chunks elements must be strings"))
          )
          return
        chunks.add(ch.getStr())

    let errRes = if item.hasKey("error"):
                   parseErrorFromJson(item["error"])
                 else:
                   (true, none(LlmError), none(LlmError))
    if not errRes.ok:
      result = ReplayTraceResult(ok: false, trace: ReplayTrace(), error: errRes.parseErr)
      return

    var respVal = LlmResponse()
    if item.hasKey("response") and item["response"].kind != JNull:
      let respRes = parseResponseFromJson(item["response"])
      if not respRes.ok:
        result = ReplayTraceResult(ok: false, trace: ReplayTrace(), error: respRes.err)
        return
      respVal = respRes.resp
    elif errRes.errVal.isNone:
      result = ReplayTraceResult(
        ok: false,
        trace: ReplayTrace(),
        error: some(makeLlmError(lekParse, "errMissingReplayOutcome", "Replay entry requires non-null 'response' or 'error'"))
      )
      return

    entries.add(ReplayEntry(
      requestKey: reqKey,
      model: model,
      response: respVal,
      chunks: chunks,
      error: errRes.errVal
    ))

  result = ReplayTraceResult(
    ok: true,
    trace: ReplayTrace(schemaVersion: CurrentLlmSchemaVersion, entries: entries),
    error: none(LlmError)
  )

proc loadReplayTrace*(path: string): ReplayTraceResult =
  ## Charge et valide une ReplayTrace JSON depuis un fichier en mode fermé (I2, R9, R28).
  if path.len == 0:
    result = ReplayTraceResult(
      ok: false,
      trace: ReplayTrace(),
      error: some(makeLlmError(lekInvalidRequest, "errEmptyTracePath", "Replay trace path must not be empty"))
    )
    return
  try:
    if not fileExists(path):
      result = ReplayTraceResult(
        ok: false,
        trace: ReplayTrace(),
        error: some(makeLlmError(lekNotFound, "errReplayTraceNotFound", "Replay trace not found: " & path))
      )
      return
    let raw = readFile(path)
    var parsed: JsonNode = nil
    try:
      parsed = parseJson(raw)
    except JsonParsingError as e:
      result = ReplayTraceResult(
        ok: false,
        trace: ReplayTrace(),
        error: some(makeLlmError(lekParse, "errCorruptReplayTrace", e.msg))
      )
      return
    result = replayTraceFromJson(parsed)
  except CatchableError as e:
    result = ReplayTraceResult(
      ok: false,
      trace: ReplayTrace(),
      error: some(makeLlmError(lekNetwork, "errReplayReadFailed", e.msg))
    )

proc saveReplayTrace*(path: string, trace: ReplayTrace): Option[LlmError] =
  ## Sauvegarde une ReplayTrace JSON canonique et versionnée sans lever d'exception (I2, R12, R28).
  if path.len == 0:
    result = some(makeLlmError(lekInvalidRequest, "errEmptyTracePath", "Replay trace path must not be empty"))
    return
  if trace.schemaVersion.len > 0 and trace.schemaVersion != CurrentLlmSchemaVersion:
    result = some(makeLlmError(
      lekVersion,
      "errUnsupportedSchemaVersion",
      "Unsupported schemaVersion '" & trace.schemaVersion & "', expected '" & CurrentLlmSchemaVersion & "'"
    ))
    return
  try:
    let parent = parentDir(path)
    if parent.len > 0:
      createDir(parent)
    let serialized = pretty(replayTraceToJson(trace), 2) & "\n"
    writeFile(path, serialized)
    result = none(LlmError)
  except CatchableError as e:
    result = some(makeLlmError(lekNetwork, "errReplayWriteFailed", e.msg))

proc executeReplay(trace: ReplayTrace, st: ReplayState, mode: ReplayMatchMode,
                   effectiveModel: string, req: LlmRequest, onChunk: LlmChunkProc,
                   streaming: bool): LlmResult {.gcsafe.} =
  var matched: ReplayEntry
  case mode
  of rmSequential:
    var idx = 0
    acquire(st.lock)
    try:
      idx = st.cursor
      if idx < trace.entries.len:
        st.cursor = idx + 1
    finally:
      release(st.lock)
    if idx >= trace.entries.len:
      result = llmErr(makeLlmError(lekNotFound, "errReplayExhausted", "Replay trace entries exhausted"))
      return
    matched = trace.entries[idx]
  of rmByRequestKey:
    let reqKey = computeRequestKey(req, effectiveModel)
    var found = false
    for entry in trace.entries:
      if entry.requestKey == reqKey:
        matched = entry
        found = true
        break
    if not found:
      result = llmErr(makeLlmError(
        lekNotFound,
        "errReplayMiss",
        "No replay entry matched request key"
      ))
      return

  if matched.error.isSome:
    result = llmErr(matched.error.get())
    return

  var resp = matched.response
  if resp.model.len == 0:
    resp.model = if matched.model.len > 0: matched.model else: effectiveModel

  if streaming and not onChunk.isNil:
    let chunks = if matched.chunks.len > 0:
                   matched.chunks
                 else:
                   splitReplayChunks(resp.content)
    for c in chunks:
      if c.len > 0:
        onChunk(c)

  result = llmOk(resp)

proc newReplayLlmClient*(trace: ReplayTrace, mode: ReplayMatchMode = rmSequential,
                         model: string = "replay-1.0"): tuple[ok: bool, client: LlmClient, error: Option[LlmError]] =
  ## Construit un client LLM de rejeu déterministe validant schemaVersion == "1.0" (I1, I2, R9, R28).
  if trace.schemaVersion != CurrentLlmSchemaVersion:
    result = (
      ok: false,
      client: LlmClient(),
      error: some(makeLlmError(
        lekVersion,
        "errUnsupportedSchemaVersion",
        "ReplayTrace schemaVersion must be '" & CurrentLlmSchemaVersion & "'"
      ))
    )
    return

  let effectiveModel = if model.len > 0: model else: "replay-1.0"
  let localTrace = trace
  var st = ReplayState(cursor: 0)
  initLock(st.lock)
  st.initialized = true

  let cli = LlmClient(
    kind: lpReplay,
    model: effectiveModel,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      result = executeReplay(localTrace, st, mode, effectiveModel, req, nil, streaming = false)
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      result = executeReplay(localTrace, st, mode, effectiveModel, req, onChunk, streaming = true)
  )
  result = (ok: true, client: cli, error: none(LlmError))
