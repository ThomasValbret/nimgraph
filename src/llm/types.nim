## Types valeurs, interface LlmClient et transport HTTP sécurisé (D6, D7, I1, I2, R2, R9, R12, SPEC 8.3).
import std/[json, options, algorithm, strutils, httpclient, httpcore, net, atomics, locks, tables, hashes]

const CurrentLlmSchemaVersion* = "1.0"

type
  LlmProviderKind* = enum
    lpMock = "mock"
    lpReplay = "replay"
    lpGemini = "gemini"
    lpOpenAiCompat = "openai_compat"

  LlmRole* = enum
    lrSystem = "system"
    lrUser = "user"
    lrAssistant = "assistant"
    lrTool = "tool"

  LlmErrorKind* = enum
    lekInvalidRequest = "invalid_request"
    lekAuth = "auth"
    lekBudget = "budget"
    lekRateLimit = "rate_limit"
    lekHttp = "http"
    lekNetwork = "network"
    lekTimeout = "timeout"
    lekParse = "parse"
    lekVersion = "version"
    lekNotFound = "not_found"
    lekProvider = "provider"

  LlmToolCall* = object
    id*: string
    name*: string
    arguments*: JsonNode

  LlmMessage* = object
    role*: LlmRole
    content*: string
    name*: string
    toolCallId*: string
    toolCalls*: seq[LlmToolCall]

  LlmToolSpec* = object
    name*: string
    description*: string
    parameters*: JsonNode

  LlmError* = object
    kind*: LlmErrorKind
    code*: string
    message*: string
    httpStatus*: int
    retryable*: bool
    meta*: JsonNode

  LlmAttemptKey* = object
    runId*: string
    nodeId*: string
    branch*: string
    attempt*: int

  LlmAccountingSnapshot* = tuple[
    capMicroUsd, spentMicroUsd, reservedMicroUsd, unknownMicroUsd: int64,
    settledCount, unknownCount, releasedCount: int
  ]

  LlmAccountingPort* = object
    reserve*: proc(id: LlmAttemptKey, subgraphId: string, estMicroUsd: int64): Option[LlmError] {.gcsafe.}
    settle*: proc(id: LlmAttemptKey, subgraphId: string, actualMicroUsd: int64, usageJson: JsonNode): Option[LlmError] {.gcsafe.}
    markUnknown*: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.}
    releaseBeforeSend*: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.}
    snapshotMicroUsd*: proc(): LlmAccountingSnapshot {.gcsafe.}

  LlmRequest* = object
    model*: string
    systemPrompt*: string
    messages*: seq[LlmMessage]
    tools*: seq[LlmToolSpec]
    temperature*: Option[float]
    maxTokens*: Option[int]
    timeoutMs*: int
    responseSchema*: JsonNode
    meta*: JsonNode
    attemptKey*: Option[LlmAttemptKey]
    subgraphId*: string
    retryEnabled*: Option[bool]
    preReservedAttempt0*: bool
    accountingPort*: Option[LlmAccountingPort]

  LlmUsage* = object
    inputTokens*: int64
    outputTokens*: int64
    totalTokens*: int64
    estimatedCostEur*: float

  LlmResponse* = object
    model*: string
    content*: string
    toolCalls*: seq[LlmToolCall]
    finishReason*: string
    usage*: LlmUsage
    rawMeta*: JsonNode

  LlmResult* = object
    ok*: bool
    response*: LlmResponse
    error*: Option[LlmError]

  LlmChunkProc* = proc(chunk: string) {.gcsafe.}

  # I1 : interface client LLM par enregistrement de closures sans héritage (D7)
  LlmClient* = object
    kind*: LlmProviderKind
    model*: string
    generate*: proc(req: LlmRequest): LlmResult {.gcsafe.}
    generateStream*: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.}

  HttpHeaderPair* = tuple[key: string, value: string]

  HttpRequest* = object
    httpMethod*: string
    url*: string
    headers*: seq[HttpHeaderPair]
    body*: string
    timeoutMs*: int

  HttpResponse* = object
    statusCode*: int
    headers*: seq[HttpHeaderPair]
    body*: string

  HttpTransportResult* = object
    ok*: bool
    response*: HttpResponse
    error*: Option[LlmError]

  # I1 : transport HTTP injectable sans héritage (D7)
  HttpTransport* = object
    send*: proc(req: HttpRequest): HttpTransportResult {.gcsafe.}

proc satAddInt64*(a, b: int64): int64 =
  ## Additionne deux int64 avec saturation aux bornes sans lever OverflowDefect (I9, R29).
  if b > 0'i64 and a > high(int64) - b:
    result = high(int64)
  elif b < 0'i64 and a < low(int64) - b:
    result = low(int64)
  else:
    result = a + b

proc makeLlmError*(kind: LlmErrorKind, code, message: string, httpStatus: int = 0,
                   retryable: bool = false, meta: JsonNode = nil): LlmError =
  ## Construit une erreur LLM valeur sans héritage (D6, D7).
  result = LlmError(
    kind: kind,
    code: code,
    message: message,
    httpStatus: httpStatus,
    retryable: retryable,
    meta: if meta.isNil: newJNull() else: meta
  )

proc llmOk*(resp: LlmResponse): LlmResult =
  ## Construit un LlmResult positif.
  result = LlmResult(
    ok: true,
    response: resp,
    error: none(LlmError)
  )

proc llmErr*(err: LlmError): LlmResult =
  ## Construit un LlmResult en échec fermé (D6).
  result = LlmResult(
    ok: false,
    response: LlmResponse(),
    error: some(err)
  )

proc canonicalLlmJson*(n: JsonNode): JsonNode =
  ## Retourne une copie JSON dont toutes les clés d'objet sont triées récursivement (R12).
  if n.isNil:
    result = newJNull()
  else:
    case n.kind
    of JNull:
      result = newJNull()
    of JBool:
      result = newJBool(n.getBool())
    of JInt:
      result = newJInt(n.getBiggestInt())
    of JFloat:
      result = newJFloat(n.getFloat())
    of JString:
      result = newJString(n.getStr())
    of JArray:
      var arr = newJArray()
      for item in n.items:
        arr.add(canonicalLlmJson(item))
      result = arr
    of JObject:
      var keys: seq[string] = @[]
      for k in n.keys:
        keys.add(k)
      sort(keys)
      var obj = newJObject()
      for k in keys:
        obj[k] = canonicalLlmJson(n[k])
      result = obj

proc normalizeToolSchema*(node: JsonNode): JsonNode =
  ## Normalise un schéma JSON pour assurer la compatibilité inter-fournisseurs LLM (Gemini, OpenAI, Mistral, etc.).
  if node.isNil or node.kind == JNull:
    result = newJNull()
    return
  case node.kind
  of JObject:
    var keys: seq[string] = @[]
    for k in node.keys:
      keys.add(k)
    sort(keys)
    var obj = newJObject()
    var markNullable = false
    for k in keys:
      let v = node[k]
      if k == "type" and v.kind == JArray:
        var chosen = "string"
        var picked = false
        for item in v.items:
          if item.kind == JString:
            let tName = item.getStr().strip()
            if toLowerAscii(tName) == "null":
              markNullable = true
            elif not picked and tName.len > 0:
              chosen = tName
              picked = true
        obj["type"] = %chosen
      else:
        obj[k] = normalizeToolSchema(v)
    if markNullable and not obj.hasKey("nullable"):
      obj["nullable"] = %true
    if obj.hasKey("type") and obj["type"].kind == JString:
      let tLow = toLowerAscii(obj["type"].getStr())
      if tLow == "array" and (not obj.hasKey("items") or obj["items"].kind != JObject):
        obj["items"] = %*{"type": "string"}
      elif tLow == "object" and (not obj.hasKey("properties") or obj["properties"].kind != JObject):
        obj["properties"] = newJObject()
    result = canonicalLlmJson(obj)
  of JArray:
    var arr = newJArray()
    for item in node.items:
      arr.add(normalizeToolSchema(item))
    result = arr
  else:
    result = canonicalLlmJson(node)

proc normalizeRootToolSchema*(node: JsonNode): JsonNode =
  ## Garantit qu'un schéma racine de paramètres d'outil est un objet JSON Schema portable avec 'type' et 'properties'.
  if node.isNil or node.kind != JObject:
    result = %*{"properties": {}, "type": "object"}
    return
  var norm = normalizeToolSchema(node)
  if not norm.hasKey("type") or norm["type"].kind != JString or toLowerAscii(norm["type"].getStr()) != "object":
    norm["type"] = %"object"
  if not norm.hasKey("properties") or norm["properties"].kind != JObject:
    norm["properties"] = newJObject()
  result = canonicalLlmJson(norm)

proc checkLlmSchemaVersion*(node: JsonNode): Option[LlmError] =
  ## Vérifie strictement schemaVersion == "1.0" sur un artefact JSON LLM (I2, R9).
  if node.isNil or node.kind != JObject:
    result = some(makeLlmError(lekVersion, "errInvalidJsonObject",
      "Expected JSON object with schemaVersion"))
  elif not node.hasKey("schemaVersion"):
    result = some(makeLlmError(lekVersion, "errMissingSchemaVersion",
      "Missing required field 'schemaVersion'"))
  elif node["schemaVersion"].kind != JString:
    result = some(makeLlmError(lekVersion, "errInvalidSchemaVersionType",
      "Field 'schemaVersion' must be a string"))
  elif node["schemaVersion"].getStr() != CurrentLlmSchemaVersion:
    result = some(makeLlmError(lekVersion, "errUnsupportedSchemaVersion",
      "Unsupported schemaVersion '" & node["schemaVersion"].getStr() &
      "', expected '" & CurrentLlmSchemaVersion & "'"))
  else:
    result = none(LlmError)

proc parseHttpMethodStrict(m: string): Option[HttpMethod] =
  case toUpperAscii(m.strip())
  of "GET": result = some(HttpGet)
  of "POST": result = some(HttpPost)
  of "PUT": result = some(HttpPut)
  of "DELETE": result = some(HttpDelete)
  of "PATCH": result = some(HttpPatch)
  of "HEAD": result = some(HttpHead)
  of "OPTIONS": result = some(HttpOptions)
  else: result = none(HttpMethod)

proc defaultHttpTransport*(): HttpTransport =
  ## Retourne le transport HTTP std/httpclient sans redirection pour éviter les fuites de clés.
  result = HttpTransport(
    send: proc(req: HttpRequest): HttpTransportResult {.gcsafe.} =
      let methOpt = parseHttpMethodStrict(req.httpMethod)
      if methOpt.isNone:
        result = HttpTransportResult(
          ok: false,
          error: some(makeLlmError(
            lekInvalidRequest,
            "errInvalidHttpMethod",
            "Unsupported HTTP method: " & req.httpMethod
          ))
        )
        return
      if req.url.len == 0:
        result = HttpTransportResult(
          ok: false,
          error: some(makeLlmError(
            lekInvalidRequest,
            "errEmptyUrl",
            "HTTP request URL must not be empty"
          ))
        )
        return

      let effectiveTimeout = if req.timeoutMs > 0: req.timeoutMs else: 60000
      var client: HttpClient = nil
      try:
        client = newHttpClient(maxRedirects = 0, timeout = effectiveTimeout)
        var hdrs = newHttpHeaders()
        for pair in req.headers:
          hdrs[pair.key] = pair.value
        let resp = client.request(
          req.url,
          httpMethod = methOpt.get(),
          body = req.body,
          headers = hdrs
        )
        var resHeaders: seq[HttpHeaderPair] = @[]
        for k, v in resp.headers.pairs:
          resHeaders.add((key: k, value: v))
        sort(resHeaders, proc(a, b: HttpHeaderPair): int =
          let c = cmp(a.key, b.key)
          if c != 0:
            result = c
          else:
            result = cmp(a.value, b.value)
        )
        result = HttpTransportResult(
          ok: true,
          response: HttpResponse(
            statusCode: int(resp.code),
            headers: resHeaders,
            body: resp.body
          ),
          error: none(LlmError)
        )
      except net.TimeoutError as e:
        result = HttpTransportResult(
          ok: false,
          error: some(makeLlmError(
            lekTimeout,
            "errHttpTimeout",
            e.msg,
            retryable = true
          ))
        )
      except CatchableError as e:
        result = HttpTransportResult(
          ok: false,
          error: some(makeLlmError(
            lekNetwork,
            "errHttpTransport",
            e.msg,
            retryable = true
          ))
        )
      finally:
        if not client.isNil:
          client.close()
  )

const NumLlmShards = 16

type
  LlmAccStatus = enum
    lasReserved, lasSettled, lasUnknown, lasReleased

  LlmAccRecord = object
    subgraphId: string
    status: LlmAccStatus
    reservedMicroUsd: int64
    settledMicroUsd: Option[int64]

  LlmAccShard = object
    lock: Lock
    initialized: bool
    records: Table[string, LlmAccRecord]

  InternalPortStateObj = object
    capMicroUsd: Option[int64]
    committedMicroUsd: Atomic[int64]
    spentMicroUsd: Atomic[int64]
    reservedMicroUsd: Atomic[int64]
    unknownHeldMicroUsd: Atomic[int64]
    settledCount: Atomic[int]
    unknownCount: Atomic[int]
    releasedCount: Atomic[int]
    shards: array[NumLlmShards, LlmAccShard]

  InternalPortState = ref InternalPortStateObj

proc `=destroy`(st: InternalPortStateObj) =
  for i in 0 ..< NumLlmShards:
    if st.shards[i].initialized: deinitLock(st.shards[i].lock)

proc encodeKeySeg(s: string): string =
  if s.len == 0:
    result = "_empty"; return
  var buf = newStringOfCap(s.len)
  for ch in s:
    if ch in {'A'..'Z', 'a'..'z', '0'..'9', '-'}: buf.add(ch)
    else:
      buf.add('_')
      buf.add(toHex(ord(ch), 2))
  result = buf

proc formatKey(id: LlmAttemptKey): string =
  result = encodeKeySeg(id.runId) & "/" & encodeKeySeg(id.nodeId) & "/" & encodeKeySeg(id.branch) & "/" & $id.attempt

proc shardOf(key: string): int =
  let h = hash(key)
  result = (if h == low(Hash): 0 else: abs(int(h))) mod NumLlmShards

proc errLlmOpt(k: LlmErrorKind, code, msg: string): Option[LlmError] =
  result = some(makeLlmError(k, code, msg))

proc portReserve(st: InternalPortState, id: LlmAttemptKey, sub: string, est: int64): Option[LlmError] {.gcsafe.} =
  if est < 0'i64:
    result = errLlmOpt(lekBudget, "errInvalidEstimate", "Estimated micro-USD must be >= 0"); return
  let k = formatKey(id)
  let sIdx = shardOf(k)
  acquire(st.shards[sIdx].lock)
  var exists = false
  var ex: LlmAccRecord
  try:
    if st.shards[sIdx].records.hasKey(k):
      exists = true; ex = st.shards[sIdx].records[k]
  finally:
    release(st.shards[sIdx].lock)
  if exists:
    if (ex.status == lasReserved and ex.reservedMicroUsd == est and ex.subgraphId == sub) or ex.status == lasSettled:
      result = none(LlmError)
    else:
      result = errLlmOpt(lekInvalidRequest, "errAccountingConflict", "Conflicting attempt reservation")
    return
  var cur = st.committedMicroUsd.load(moAcquire)
  while true:
    if est > high(int64) - cur:
      result = errLlmOpt(lekBudget, "errBudgetExceeded", "Micro-USD commitment overflow"); return
    let nextVal = cur + est
    if st.capMicroUsd.isSome and nextVal > st.capMicroUsd.get():
      result = errLlmOpt(lekBudget, "errBudgetExceeded", "LLM micro-USD cap exceeded"); return
    if st.committedMicroUsd.compareExchange(cur, nextVal, moAcquireRelease, moAcquire): break
  var inserted = false
  acquire(st.shards[sIdx].lock)
  try:
    if st.shards[sIdx].records.hasKey(k):
      ex = st.shards[sIdx].records[k]
    else:
      st.shards[sIdx].records[k] = LlmAccRecord(subgraphId: sub, status: lasReserved, reservedMicroUsd: est)
      inserted = true
  finally:
    release(st.shards[sIdx].lock)
  if not inserted:
    discard st.committedMicroUsd.fetchAdd(-est, moRelease)
    if (ex.status == lasReserved and ex.reservedMicroUsd == est and ex.subgraphId == sub) or ex.status == lasSettled:
      result = none(LlmError)
    else:
      result = errLlmOpt(lekInvalidRequest, "errAccountingConflict", "Conflicting attempt reservation")
    return
  discard st.reservedMicroUsd.fetchAdd(est, moRelaxed)
  result = none(LlmError)

proc portSettle(st: InternalPortState, id: LlmAttemptKey, sub: string, actual: int64): Option[LlmError] {.gcsafe.} =
  if actual < 0'i64:
    result = errLlmOpt(lekBudget, "errInvalidUsageCost", "Actual micro-USD cost must be >= 0"); return
  let k = formatKey(id)
  let sIdx = shardOf(k)
  acquire(st.shards[sIdx].lock)
  try:
    if not st.shards[sIdx].records.hasKey(k):
      result = errLlmOpt(lekInvalidRequest, "errAccountingMissingReservation", "Missing reservation"); return
    var rec = st.shards[sIdx].records[k]
    if rec.status == lasSettled:
      result = if rec.settledMicroUsd == some(actual) and rec.subgraphId == sub: none(LlmError)
               else: errLlmOpt(lekInvalidRequest, "errAccountingConflict", "Conflicting settle")
      return
    if rec.status != lasReserved:
      result = errLlmOpt(lekInvalidRequest, "errInvalidAccountingTransition", "Invalid settle transition"); return
    let prevResv = rec.reservedMicroUsd
    let delta = actual - prevResv
    if delta > 0'i64 and delta > high(int64) - st.committedMicroUsd.load(moAcquire):
      result = errLlmOpt(lekBudget, "errBudgetExceeded", "Micro-USD spend overflow"); return
    rec.status = lasSettled
    rec.settledMicroUsd = some(actual)
    st.shards[sIdx].records[k] = rec
    let prevCom = st.committedMicroUsd.fetchAdd(delta, moAcquireRelease)
    discard st.reservedMicroUsd.fetchAdd(-prevResv, moRelaxed)
    discard st.spentMicroUsd.fetchAdd(actual, moRelaxed)
    discard st.settledCount.fetchAdd(1, moRelaxed)
    if st.capMicroUsd.isSome and (prevCom + delta) > st.capMicroUsd.get():
      result = errLlmOpt(lekBudget, "errBudgetExceeded", "Actual micro-USD spend exceeded cap"); return
    result = none(LlmError)
  finally:
    release(st.shards[sIdx].lock)

proc portTransition(st: InternalPortState, id: LlmAttemptKey, sub: string, target: LlmAccStatus): Option[LlmError] {.gcsafe.} =
  let k = formatKey(id)
  let sIdx = shardOf(k)
  acquire(st.shards[sIdx].lock)
  try:
    if not st.shards[sIdx].records.hasKey(k):
      result = errLlmOpt(lekInvalidRequest, "errAccountingMissingReservation", "Missing reservation"); return
    var rec = st.shards[sIdx].records[k]
    if rec.status == target:
      result = if rec.subgraphId == sub: none(LlmError)
               else: errLlmOpt(lekInvalidRequest, "errAccountingConflict", "Conflicting accounting scope")
      return
    if rec.status != lasReserved:
      result = errLlmOpt(lekInvalidRequest, "errInvalidAccountingTransition", "Invalid transition"); return
    let amt = rec.reservedMicroUsd
    rec.status = target
    rec.settledMicroUsd = none(int64)
    st.shards[sIdx].records[k] = rec
    discard st.reservedMicroUsd.fetchAdd(-amt, moRelaxed)
    if target == lasUnknown:
      discard st.unknownHeldMicroUsd.fetchAdd(amt, moRelaxed)
      discard st.unknownCount.fetchAdd(1, moRelaxed)
    else:
      discard st.committedMicroUsd.fetchAdd(-amt, moAcquireRelease)
      discard st.releasedCount.fetchAdd(1, moRelaxed)
    result = none(LlmError)
  finally:
    release(st.shards[sIdx].lock)

proc newInternalLlmAccountingPort*(capMicroUsd: Option[int64] = none(int64)): LlmAccountingPort =
  ## Construit un port comptable atomique en micro-USD pour usage autonome dans src/llm (C5.3, AC5.1).
  var st = InternalPortState(capMicroUsd: capMicroUsd)
  for i in 0 ..< NumLlmShards:
    initLock(st.shards[i].lock)
    st.shards[i].initialized = true
    st.shards[i].records = initTable[string, LlmAccRecord]()
  let capRef = st
  result = LlmAccountingPort(
    reserve: proc(id: LlmAttemptKey, subgraphId: string, estMicroUsd: int64): Option[LlmError] {.gcsafe.} =
      result = portReserve(capRef, id, subgraphId, estMicroUsd)
    ,
    settle: proc(id: LlmAttemptKey, subgraphId: string, actualMicroUsd: int64, usageJson: JsonNode): Option[LlmError] {.gcsafe.} =
      discard usageJson
      result = portSettle(capRef, id, subgraphId, actualMicroUsd)
    ,
    markUnknown: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
      result = portTransition(capRef, id, subgraphId, lasUnknown)
    ,
    releaseBeforeSend: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
      result = portTransition(capRef, id, subgraphId, lasReleased)
    ,
    snapshotMicroUsd: proc(): LlmAccountingSnapshot {.gcsafe.} =
      result = (
        capMicroUsd: if capRef.capMicroUsd.isSome: capRef.capMicroUsd.get() else: -1'i64,
        spentMicroUsd: capRef.spentMicroUsd.load(moAcquire),
        reservedMicroUsd: capRef.reservedMicroUsd.load(moAcquire),
        unknownMicroUsd: capRef.unknownHeldMicroUsd.load(moAcquire),
        settledCount: capRef.settledCount.load(moAcquire),
        unknownCount: capRef.unknownCount.load(moAcquire),
        releasedCount: capRef.releasedCount.load(moAcquire)
      )
  )
