## Façade client LLM de rejeu déterministe (I/O trace + exécution) (I2, R9, R12, R28, C11.3, SI-21).
import std/[locks, json, options, os]
import ./[types, replay_codec]

export replay_codec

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
