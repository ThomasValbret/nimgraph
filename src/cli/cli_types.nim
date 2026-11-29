## Types, constantes canoniques et aides de base de la CLI (I2, I6, R9, R33, C11.1).
import std/[json, locks, options, os]
import ../core/types

const
  CanonicalTools* = [
    "dev_file_read",
    "dev_file_write",
    "dev_file_list",
    "dev_text_search",
    "dev_git_status",
    "dev_git_diff",
    "dev_git_log",
    "dev_shell",
    "web_search",
    "web_fetch",
    "doc_index",
    "doc_search",
    "doc_extract",
    "doc_check",
    "sql_query",
    "sql_schema",
    "sql_check"
  ]

  CanonicalNodeCategoryNames* = [
    "ncStart",
    "ncEnd",
    "ncLlm",
    "ncTool",
    "ncRouter",
    "ncMerge",
    "ncSubgraph",
    "ncHuman"
  ]

type
  NormalizeResult* = object
    ok*: bool
    graph*: GraphDef
    error*: string

  RoleResolveResult* = object
    ok*: bool
    roles*: seq[RoleSpec]
    error*: string

  CapturedToolFailure* = object
    nodeId*: string
    outputSlot*: string
    step*: int
    payloadJson*: string

  FailureCaptureBoxObj* = object
    lock*: Lock
    initialized*: bool
    items*: seq[CapturedToolFailure]

  FailureCaptureBox* = ref FailureCaptureBoxObj

proc `=destroy`(b: FailureCaptureBoxObj) =
  if b.initialized:
    deinitLock(b.lock)

proc newFailureCaptureBox*(): FailureCaptureBox =
  ## Initialise une boîte thread-safe de capture des échecs ncTool (R11, C11.1).
  var b = FailureCaptureBox(items: @[])
  initLock(b.lock)
  b.initialized = true
  result = b

proc parseNodeCategoryFlex*(s: string): Option[NodeCategory] =
  ## Parse un NodeCategory au format noyau ("start") ou E2E ("ncStart") (I6, R33).
  case s
  of "start", "ncStart": result = some(ncStart)
  of "end", "ncEnd": result = some(ncEnd)
  of "llm", "ncLlm": result = some(ncLlm)
  of "tool", "ncTool": result = some(ncTool)
  of "router", "ncRouter": result = some(ncRouter)
  of "merge", "ncMerge": result = some(ncMerge)
  of "subgraph", "ncSubgraph": result = some(ncSubgraph)
  of "human", "ncHuman": result = some(ncHuman)
  else: result = none(NodeCategory)

proc parseMessageKindFlex*(s: string): Option[MessageKind] =
  ## Parse un MessageKind au format noyau ("control") ou E2E ("mkControl") (I6, R33).
  case s
  of "control", "mkControl": result = some(mkControl)
  of "data", "mkData": result = some(mkData)
  of "info", "mkInfo": result = some(mkInfo)
  of "error", "mkError": result = some(mkError)
  else: result = none(MessageKind)

proc parseChannelSemanticsFlex*(s: string): Option[ChannelSemantics] =
  ## Parse un ChannelSemantics au format noyau ("direct") ou E2E ("csDirect") (I6, R33).
  case s
  of "direct", "csDirect": result = some(csDirect)
  of "broadcast", "csBroadcast": result = some(csBroadcast)
  of "queue", "csQueue": result = some(csQueue)
  of "latest", "csLatest": result = some(csLatest)
  of "barrier", "csBarrier": result = some(csBarrier)
  else: result = none(ChannelSemantics)

proc loadAndParseJson*(path: string, kindLabel: string): tuple[ok: bool, doc: JsonNode, error: string] =
  ## Charge, parse et vérifie strictement schemaVersion sur un fichier JSON (I2, R9).
  if not fileExists(path):
    result = (false, nil, kindLabel & " file not found: " & path)
    return
  var raw = ""
  try:
    raw = readFile(path)
  except CatchableError as e:
    result = (false, nil, "Failed to read " & kindLabel & " (" & path & "): " & e.msg)
    return
  var doc: JsonNode = nil
  try:
    doc = parseJson(raw)
  except CatchableError as e:
    result = (false, nil, "Invalid JSON in " & kindLabel & " (" & path & "): " & e.msg)
    return
  let verIssue = checkSchemaVersion(doc)
  if verIssue.isSome:
    result = (false, nil, verIssue.get().message & " in " & kindLabel & ": " & path)
    return
  result = (true, doc, "")

proc writeArtifactFile*(path: string, content: string): tuple[ok: bool, error: string] =
  ## Écrit un artefact JSON persisté en vérifiant l'existence du répertoire parent (D6).
  try:
    let parent = parentDir(path)
    if parent.len > 0 and not dirExists(parent):
      result = (false, "Target directory does not exist: " & parent)
      return
    writeFile(path, content & "\n")
    result = (true, "")
  except CatchableError as e:
    result = (false, "Failed writing file '" & path & "': " & e.msg)
