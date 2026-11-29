## Énumérations fermées, constantes de version et parseurs stricts du noyau (SPEC 4.2, I2, I6, R9, R33, SI-10, SI-19, SI-21).
import std/options

const
  CurrentSchemaVersion* = "1.1"
  SupportedSchemaVersions* = ["1.0", "1.1"]

proc isSupportedSchemaVersion*(v: string): bool =
  ## Indique si une version de schéma est supportée en lecture (I2, C-VER-1).
  result = v in SupportedSchemaVersions

type
  # I6, R33 : énumérations fermées en version 1.x
  NodeCategory* = enum
    ncStart = "start"
    ncEnd = "end"
    ncLlm = "llm"
    ncTool = "tool"
    ncRouter = "router"
    ncMerge = "merge"
    ncSubgraph = "subgraph"
    ncHuman = "human"

  MessageKind* = enum
    mkControl = "control"
    mkData = "data"
    mkInfo = "info"
    mkError = "error"

  ChannelSemantics* = enum
    csDirect = "direct"
    csBroadcast = "broadcast"
    csQueue = "queue"
    csLatest = "latest"
    csBarrier = "barrier"

  ErrorKind* = enum
    ekValidation = "validation"
    ekVersion = "version"
    ekContract = "contract"
    ekChannel = "channel"
    ekNode = "node"
    ekBudget = "budget"
    ekTimeout = "timeout"
    ekUnknown = "unknown"
    ekStale = "stale"

  SlotType* = enum
    stAny = "any"
    stString = "string"
    stInt = "int"
    stFloat = "float"
    stBool = "bool"
    stJsonObject = "object"
    stJsonArray = "array"

  DeltaOp* = enum
    doSet = "set"
    doDelete = "delete"
    doMergeObject = "merge_object"
    doAppend = "append"

  ConflictPolicy* = enum
    cpFailClosed = "fail_closed"
    cpNodeIdOrder = "node_id_order"

  JoinPolicy* = enum
    jpAllRequired = "all_required"
    jpQuorum = "quorum"
    jpFirstSuccess = "first_success"

  RunStatus* = enum
    rsPending = "pending"
    rsRunning = "running"
    rsCompleted = "completed"
    rsFailed = "failed"
    rsWaiting = "waiting"

proc parseNodeCategory*(s: string): Option[NodeCategory] =
  ## Parse strictement un NodeCategory fermé (I6, R33).
  case s
  of "start": result = some(ncStart)
  of "end": result = some(ncEnd)
  of "llm": result = some(ncLlm)
  of "tool": result = some(ncTool)
  of "router": result = some(ncRouter)
  of "merge": result = some(ncMerge)
  of "subgraph": result = some(ncSubgraph)
  of "human": result = some(ncHuman)
  else: result = none(NodeCategory)

proc parseMessageKind*(s: string): Option[MessageKind] =
  ## Parse strictement un MessageKind fermé (I6, R33).
  case s
  of "control": result = some(mkControl)
  of "data": result = some(mkData)
  of "info": result = some(mkInfo)
  of "error": result = some(mkError)
  else: result = none(MessageKind)

proc parseChannelSemantics*(s: string): Option[ChannelSemantics] =
  ## Parse strictement un ChannelSemantics fermé (I6, R33).
  case s
  of "direct": result = some(csDirect)
  of "broadcast": result = some(csBroadcast)
  of "queue": result = some(csQueue)
  of "latest": result = some(csLatest)
  of "barrier": result = some(csBarrier)
  else: result = none(ChannelSemantics)

proc parseErrorKind*(s: string): Option[ErrorKind] =
  ## Parse strictement un ErrorKind.
  case s
  of "validation": result = some(ekValidation)
  of "version": result = some(ekVersion)
  of "contract": result = some(ekContract)
  of "channel": result = some(ekChannel)
  of "node": result = some(ekNode)
  of "budget": result = some(ekBudget)
  of "timeout": result = some(ekTimeout)
  of "unknown": result = some(ekUnknown)
  of "stale": result = some(ekStale)
  else: result = none(ErrorKind)

proc parseSlotType*(s: string): Option[SlotType] =
  ## Parse strictement un SlotType.
  case s
  of "any": result = some(stAny)
  of "string": result = some(stString)
  of "int": result = some(stInt)
  of "float": result = some(stFloat)
  of "bool": result = some(stBool)
  of "object": result = some(stJsonObject)
  of "array": result = some(stJsonArray)
  else: result = none(SlotType)

proc parseDeltaOp*(s: string): Option[DeltaOp] =
  ## Parse strictement un DeltaOp.
  case s
  of "set": result = some(doSet)
  of "delete": result = some(doDelete)
  of "merge_object": result = some(doMergeObject)
  of "append": result = some(doAppend)
  else: result = none(DeltaOp)

proc parseConflictPolicy*(s: string): Option[ConflictPolicy] =
  ## Parse strictement un ConflictPolicy.
  case s
  of "fail_closed": result = some(cpFailClosed)
  of "node_id_order": result = some(cpNodeIdOrder)
  else: result = none(ConflictPolicy)

proc parseRunStatus*(s: string): Option[RunStatus] =
  ## Parse strictement un RunStatus.
  case s
  of "pending": result = some(rsPending)
  of "running": result = some(rsRunning)
  of "completed": result = some(rsCompleted)
  of "failed": result = some(rsFailed)
  of "waiting": result = some(rsWaiting)
  else: result = none(RunStatus)
