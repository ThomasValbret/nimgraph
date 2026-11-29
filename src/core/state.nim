## API lecture seule de State et contrats d'exécution de nœuds (D2, I1, I2, R12).
import std/[json, options]
import ./[ids, types, delta]

export delta.State

type
  NodeContext* = object
    runId*: RunId
    step*: int
    node*: NodeDef
    stateSnapshot*: State
    inbox*: seq[Envelope]
    rng*: Rng
    clock*: Clock
    emitInfo*: proc(ev: InfoEvent) {.gcsafe.}
    activationId*: ActivationId
    accountingScope*: AccountingScope
    accounting*: AccountingSink
    preReservedMicroUsd*: int64
    emitStream*: proc(ev: StreamEvent): Option[RuntimeError] {.gcsafe.}
    resumeSubgraphCheckpoint*: Option[JsonNode]
    interruptAt*: string
    injectFault*: string

  NodeOutcome* = object
    deltas*: seq[Delta]
    outbound*: seq[Envelope]
    info*: seq[InfoEvent]
    err*: Option[RuntimeError]
    unknownEffects*: seq[ExternalEffectOutcome]
    subgraphCheckpoint*: Option[JsonNode]
    subgraphInterrupted*: bool

  NodeRunner* = object
    run*: proc(ctx: NodeContext): NodeOutcome {.gcsafe.}

  Executor* = object
    runBatch*: proc(tasks: seq[proc(): NodeOutcome {.gcsafe.}]): seq[NodeOutcome] {.gcsafe.}

proc newState*(decls: seq[SlotDecl],
               initialValues: seq[tuple[slotId: SlotId, value: JsonNode]] = @[]): tuple[state: State, err: Option[RuntimeError]] =
  ## Crée un State initialisé via core/delta.nim (D2).
  result = initState(decls, initialValues)

proc version*(s: State): int64 =
  ## Retourne la version courante du State (lecture seule).
  result = rawVersion(s)

proc hasSlot*(s: State, id: SlotId): bool =
  ## Indique si un slot est renseigné dans le State (lecture seule).
  result = rawHasSlot(s, id)

proc getSlot*(s: State, id: SlotId): Option[JsonNode] =
  ## Retourne un clone JSON du slot si présent (lecture seule).
  result = rawGetSlot(s, id)

proc requireSlot*(s: State, id: SlotId): tuple[value: JsonNode, err: Option[RuntimeError]] =
  ## Retourne la valeur d'un slot ou échoue en mode fermé s'il est absent (D6).
  let vOpt = rawGetSlot(s, id)
  if vOpt.isSome:
    result = (vOpt.get(), none(RuntimeError))
  else:
    result = (newJNull(), some(makeError(ekContract, "errMissingRequiredSlot",
      "Required slot '" & $id & "' is not set")))

proc slotKeys*(s: State): seq[SlotId] =
  ## Retourne les clés des slots renseignés triées par SlotId (R12).
  result = rawSlotKeys(s)

proc declaredSlots*(s: State): seq[SlotDecl] =
  ## Retourne les déclarations de slots triées par SlotId (R12).
  result = rawDeclared(s)

proc snapshotState*(s: State): State =
  ## Retourne un clone isolé en lecture seule de State pour un nœud (R11).
  result = cloneState(s)

proc stateToJson*(s: State): JsonNode =
  ## Sérialise State en JSON canonique versionné (I2, R12).
  var slotsObj = newJObject()
  for k in rawSlotKeys(s):
    let vOpt = rawGetSlot(s, k)
    if vOpt.isSome:
      slotsObj[$k] = canonicalJson(vOpt.get())
  var obj = newJObject()
  obj["schemaVersion"] = %CurrentSchemaVersion
  obj["slots"] = canonicalJson(slotsObj)
  obj["version"] = %rawVersion(s)
  result = canonicalJson(obj)

proc stateFromJson*(node: JsonNode,
                    decls: seq[SlotDecl]): tuple[state: State, err: Option[RuntimeError]] =
  ## Restaure un State depuis JSON en vérifiant schemaVersion == "1.0", version et les types de slots (I2, D2).
  var zeroState: State
  let verIssue = checkSchemaVersion(node)
  if verIssue.isSome:
    let iss = verIssue.get()
    result = (zeroState, some(makeError(ekVersion, iss.code, iss.message)))
    return
  if not node.hasKey("slots") or node["slots"].kind != JObject:
    result = (zeroState, some(makeError(ekValidation, "errMalformedStateJson",
      "State JSON missing object field 'slots'")))
    return
  if not node.hasKey("version") or node["version"].kind != JInt:
    result = (zeroState, some(makeError(ekValidation, "errMalformedStateJson",
      "State JSON missing integer field 'version'")))
    return
  result = restoreState(decls, node["slots"], node["version"].getBiggestInt())
