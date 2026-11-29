## Mutation exclusive de State par Delta et résolution de conflits (D2, D6, R12, R35).
import std/[json, math, options, tables, algorithm]
import ./[ids, types]

type
  # D2 : champs privés pour interdire toute mutation directe hors de delta.nim
  State* = object
    declared: seq[SlotDecl]
    slots: OrderedTable[string, JsonNode]
    version: int64

proc rawVersion*(s: State): int64 =
  ## Retourne la version courante de l'état (lecture seule).
  result = s.version

proc rawHasSlot*(s: State, id: SlotId): bool =
  ## Indique si un slot possède une valeur courante (lecture seule).
  result = s.slots.hasKey($id)

proc rawGetSlot*(s: State, id: SlotId): Option[JsonNode] =
  ## Retourne un clone isolé de la valeur du slot si présente (lecture seule).
  let key = $id
  if s.slots.hasKey(key):
    result = some(cloneJson(s.slots[key]))
  else:
    result = none(JsonNode)

proc rawSlotKeys*(s: State): seq[SlotId] =
  ## Retourne la liste triée des identifiants de slots renseignés (R12).
  var keys: seq[string] = @[]
  for k in s.slots.keys:
    keys.add(k)
  sort(keys)
  var idsOut: seq[SlotId] = @[]
  for k in keys:
    idsOut.add(SlotId(k))
  result = idsOut

proc rawDeclared*(s: State): seq[SlotDecl] =
  ## Retourne une copie des déclarations de slots triées par SlotId (R12).
  var outDecls: seq[SlotDecl] = @[]
  for d in s.declared:
    outDecls.add(SlotDecl(
      id: d.id,
      slotType: d.slotType,
      required: d.required,
      defaultValue: if d.defaultValue.isNil: newJNull() else: cloneJson(d.defaultValue),
      conflictPolicy: d.conflictPolicy
    ))
  result = outDecls

proc cloneState*(s: State): State =
  ## Clone intégralement State pour isoler les snapshots concurrents sous ORC (R11).
  var clonedDecls: seq[SlotDecl] = @[]
  for d in s.declared:
    clonedDecls.add(SlotDecl(
      id: d.id,
      slotType: d.slotType,
      required: d.required,
      defaultValue: if d.defaultValue.isNil: newJNull() else: cloneJson(d.defaultValue),
      conflictPolicy: d.conflictPolicy
    ))
  var keys: seq[string] = @[]
  for k in s.slots.keys:
    keys.add(k)
  sort(keys)
  var clonedSlots = initOrderedTable[string, JsonNode]()
  for k in keys:
    clonedSlots[k] = cloneJson(s.slots[k])
  result = State(
    declared: clonedDecls,
    slots: clonedSlots,
    version: s.version
  )

proc findDecl(decls: seq[SlotDecl], id: SlotId): Option[SlotDecl] =
  for d in decls:
    if d.id == id:
      result = some(d)
      return
  result = none(SlotDecl)

proc matchesSlotType(expected: SlotType, val: JsonNode): bool =
  if val.isNil:
    result = false
    return
  case expected
  of stAny:
    result = true
  of stString:
    result = val.kind == JString
  of stInt:
    result = val.kind == JInt
  of stFloat:
    result = val.kind == JFloat
  of stBool:
    result = val.kind == JBool
  of stJsonObject:
    result = val.kind == JObject
  of stJsonArray:
    result = val.kind == JArray

proc hasNonFiniteFloat(node: JsonNode): bool =
  if node.isNil:
    result = false
    return
  case node.kind
  of JFloat:
    let cls = classify(node.getFloat())
    result = cls in {fcNan, fcInf, fcNegInf}
  of JArray:
    for item in node.items:
      if hasNonFiniteFloat(item):
        result = true
        return
    result = false
  of JObject:
    for _, v in node.pairs:
      if hasNonFiniteFloat(v):
        result = true
        return
    result = false
  else:
    result = false

proc applyDelta*(state: var State, delta: Delta): DeltaApplyResult =
  ## Applique atomiquement un Delta validé sur State (D2, D6).
  let declOpt = findDecl(state.declared, delta.slotId)
  if declOpt.isNone:
    result = DeltaApplyResult(
      ok: false,
      appliedCount: 0,
      error: some(makeError(ekContract, "errUndeclaredSlot",
        "Slot '" & $delta.slotId & "' is not declared", delta.sourceNode, delta.step))
    )
    return
  let decl = declOpt.get()
  let key = $delta.slotId

  if delta.op != doDelete and hasNonFiniteFloat(delta.value):
    result = DeltaApplyResult(
      ok: false,
      appliedCount: 0,
      error: some(makeError(ekContract, "errNonFiniteFloat",
        "Non-finite float value (NaN/Inf) is not valid JSON on slot '" & key & "'",
        delta.sourceNode, delta.step))
    )
    return

  case delta.op
  of doSet:
    if not matchesSlotType(decl.slotType, delta.value):
      result = DeltaApplyResult(
        ok: false,
        appliedCount: 0,
        error: some(makeError(ekContract, "errSlotTypeMismatch",
          "Value kind does not match slot '" & key & "' type " & $decl.slotType,
          delta.sourceNode, delta.step))
      )
      return
    state.slots[key] = canonicalJson(delta.value)
  of doDelete:
    if decl.required:
      result = DeltaApplyResult(
        ok: false,
        appliedCount: 0,
        error: some(makeError(ekContract, "errRequiredSlotDelete",
          "Cannot delete required slot '" & key & "'", delta.sourceNode, delta.step))
      )
      return
    state.slots.del(key)
  of doMergeObject:
    if not (decl.slotType in {stAny, stJsonObject}):
      result = DeltaApplyResult(
        ok: false,
        appliedCount: 0,
        error: some(makeError(ekContract, "errSlotTypeMismatch",
          "doMergeObject requires object or any slot on '" & key & "'",
          delta.sourceNode, delta.step))
      )
      return
    if delta.value.isNil or delta.value.kind != JObject:
      result = DeltaApplyResult(
        ok: false,
        appliedCount: 0,
        error: some(makeError(ekContract, "errSlotTypeMismatch",
          "doMergeObject requires a JSON object value on '" & key & "'",
          delta.sourceNode, delta.step))
      )
      return
    var baseObj = newJObject()
    if state.slots.hasKey(key) and state.slots[key].kind == JObject:
      baseObj = cloneJson(state.slots[key])
    var mergeKeys: seq[string] = @[]
    for mk in delta.value.keys:
      mergeKeys.add(mk)
    sort(mergeKeys)
    for mk in mergeKeys:
      baseObj[mk] = canonicalJson(delta.value[mk])
    state.slots[key] = canonicalJson(baseObj)
  of doAppend:
    if not (decl.slotType in {stAny, stJsonArray}):
      result = DeltaApplyResult(
        ok: false,
        appliedCount: 0,
        error: some(makeError(ekContract, "errSlotTypeMismatch",
          "doAppend requires array or any slot on '" & key & "'",
          delta.sourceNode, delta.step))
      )
      return
    if delta.value.isNil:
      result = DeltaApplyResult(
        ok: false,
        appliedCount: 0,
        error: some(makeError(ekContract, "errSlotTypeMismatch",
          "doAppend requires non-nil JSON value on '" & key & "'",
          delta.sourceNode, delta.step))
      )
      return
    var baseArr = newJArray()
    if state.slots.hasKey(key) and state.slots[key].kind == JArray:
      baseArr = cloneJson(state.slots[key])
    baseArr.add(canonicalJson(delta.value))
    state.slots[key] = baseArr

  state.version = state.version + 1
  result = DeltaApplyResult(ok: true, appliedCount: 1, error: none(RuntimeError))

proc applyDeltas*(state: var State, deltas: seq[Delta],
                  policy: ConflictPolicy = cpFailClosed): DeltaApplyResult =
  ## Applique un lot de Deltas trié par (NodeId, seqInNode) de façon atomique (D2, R35).
  if deltas.len == 0:
    result = DeltaApplyResult(ok: true, appliedCount: 0, error: none(RuntimeError))
    return

  var sortedDeltas = deltas
  sort(sortedDeltas, proc(a, b: Delta): int =
    result = cmp(a.sourceNode, b.sourceNode)
    if result == 0:
      result = cmp(a.seqInNode, b.seqInNode)
    if result == 0:
      result = cmp(a.slotId, b.slotId)
  )

  # R35 : vérification des conflits multi-écrivains selon SlotDecl.conflictPolicy ou policy du graphe
  var writers = initTable[string, seq[NodeId]]()
  for d in sortedDeltas:
    let k = $d.slotId
    let declOpt = findDecl(state.declared, d.slotId)
    let effectivePolicy = if declOpt.isSome and declOpt.get().conflictPolicy.isSome:
                            declOpt.get().conflictPolicy.get()
                          else:
                            policy
    if effectivePolicy == cpFailClosed:
      if not writers.hasKey(k):
        writers[k] = @[d.sourceNode]
      else:
        var seen = false
        for prev in writers[k]:
          if prev == d.sourceNode:
            seen = true
            break
        if not seen:
          result = DeltaApplyResult(
            ok: false,
            appliedCount: 0,
            error: some(makeError(ekContract, "errConcurrentSlotConflict",
              "Concurrent writes to slot '" & k & "' from distinct nodes '" &
              $writers[k][0] & "' and '" & $d.sourceNode & "' under fail_closed policy",
              d.sourceNode, d.step))
          )
          return

  var staged = cloneState(state)
  var applied = 0
  for d in sortedDeltas:
    let res = applyDelta(staged, d)
    if not res.ok:
      # D2/D6 : échec atomique, state reste intact
      result = DeltaApplyResult(ok: false, appliedCount: 0, error: res.error)
      return
    applied = applied + res.appliedCount

  state = staged
  result = DeltaApplyResult(ok: true, appliedCount: applied, error: none(RuntimeError))

proc detectResolvedConflicts*(deltas: seq[Delta], decls: seq[SlotDecl],
                              policy: ConflictPolicy = cpFailClosed): seq[tuple[slotId: SlotId, winner: NodeId, overridden: seq[NodeId]]] =
  ## Détecte les conflits multi-écrivains résolus sous cpNodeIdOrder triés par SlotId (C6.1, R12, R35).
  if deltas.len <= 1:
    result = @[]
    return
  var sortedDeltas = deltas
  sort(sortedDeltas, proc(a, b: Delta): int =
    result = cmp(a.sourceNode, b.sourceNode)
    if result == 0:
      result = cmp(a.seqInNode, b.seqInNode)
    if result == 0:
      result = cmp(a.slotId, b.slotId)
  )
  var writers = initTable[string, seq[NodeId]]()
  var slotOrder: seq[string] = @[]
  for d in sortedDeltas:
    let k = $d.slotId
    let declOpt = findDecl(decls, d.slotId)
    let effPolicy = if declOpt.isSome and declOpt.get().conflictPolicy.isSome:
                      declOpt.get().conflictPolicy.get()
                    else:
                      policy
    if effPolicy != cpNodeIdOrder:
      continue
    if not writers.hasKey(k):
      writers[k] = @[d.sourceNode]
      slotOrder.add(k)
    elif not (d.sourceNode in writers[k]):
      writers[k].add(d.sourceNode)
  sort(slotOrder)
  var resolved: seq[tuple[slotId: SlotId, winner: NodeId, overridden: seq[NodeId]]] = @[]
  for k in slotOrder:
    let ws = writers[k]
    if ws.len > 1:
      resolved.add((slotId: SlotId(k), winner: ws[^1], overridden: ws[0 .. ^2]))
  result = resolved

proc initState*(decls: seq[SlotDecl],
                initialValues: seq[tuple[slotId: SlotId, value: JsonNode]] = @[]): tuple[state: State, err: Option[RuntimeError]] =
  ## Initialise un State validé avec ses déclarations et valeurs par défaut (D2, D6).
  var zeroState = State(
    declared: @[],
    slots: initOrderedTable[string, JsonNode](),
    version: 0'i64
  )
  var sortedDecls: seq[SlotDecl] = @[]
  var seenIds: seq[string] = @[]
  for d in decls:
    if d.id.isEmpty():
      result = (zeroState, some(makeError(ekValidation, "errEmptySlotId", "SlotId cannot be empty")))
      return
    let sId = $d.id
    if sId in seenIds:
      result = (zeroState, some(makeError(ekValidation, "errDuplicateSlotId",
        "Duplicate SlotId '" & sId & "'")))
      return
    seenIds.add(sId)
    sortedDecls.add(SlotDecl(
      id: d.id,
      slotType: d.slotType,
      required: d.required,
      defaultValue: if d.defaultValue.isNil: newJNull() else: canonicalJson(d.defaultValue),
      conflictPolicy: d.conflictPolicy
    ))

  sort(sortedDecls, proc(a, b: SlotDecl): int = cmp(a.id, b.id))
  var st = State(
    declared: sortedDecls,
    slots: initOrderedTable[string, JsonNode](),
    version: 0'i64
  )

  var initSeq = 0
  for d in sortedDecls:
    if not d.defaultValue.isNil and d.defaultValue.kind != JNull:
      let res = applyDelta(st, Delta(
        sourceNode: NodeId("__init__"),
        seqInNode: initSeq,
        slotId: d.id,
        op: doSet,
        value: d.defaultValue,
        step: 0,
        reason: "default"
      ))
      if not res.ok:
        result = (zeroState, res.error)
        return
      initSeq = initSeq + 1

  for item in initialValues:
    let res = applyDelta(st, Delta(
      sourceNode: NodeId("__init__"),
      seqInNode: initSeq,
      slotId: item.slotId,
      op: doSet,
      value: item.value,
      step: 0,
      reason: "initial"
    ))
    if not res.ok:
      result = (zeroState, res.error)
      return
    initSeq = initSeq + 1

  result = (st, none(RuntimeError))

proc restoreState*(decls: seq[SlotDecl], slotsJson: JsonNode,
                   version: int64): tuple[state: State, err: Option[RuntimeError]] =
  ## Restaure un State depuis slotsJson et version sans réappliquer les defaultValue (D2, I2, R28).
  var zeroState = State(
    declared: @[],
    slots: initOrderedTable[string, JsonNode](),
    version: 0'i64
  )
  if version < 0'i64:
    result = (zeroState, some(makeError(ekValidation, "errInvalidStateVersion",
      "State version must be >= 0")))
    return
  if slotsJson.isNil or slotsJson.kind != JObject:
    result = (zeroState, some(makeError(ekValidation, "errMalformedStateJson",
      "State JSON missing object field 'slots'")))
    return

  var sortedDecls: seq[SlotDecl] = @[]
  var seenIds: seq[string] = @[]
  for d in decls:
    if d.id.isEmpty():
      result = (zeroState, some(makeError(ekValidation, "errEmptySlotId", "SlotId cannot be empty")))
      return
    let sId = $d.id
    if sId in seenIds:
      result = (zeroState, some(makeError(ekValidation, "errDuplicateSlotId",
        "Duplicate SlotId '" & sId & "'")))
      return
    seenIds.add(sId)
    sortedDecls.add(SlotDecl(
      id: d.id,
      slotType: d.slotType,
      required: d.required,
      defaultValue: if d.defaultValue.isNil: newJNull() else: canonicalJson(d.defaultValue),
      conflictPolicy: d.conflictPolicy
    ))
  sort(sortedDecls, proc(a, b: SlotDecl): int = cmp(a.id, b.id))

  var keys: seq[string] = @[]
  for k in slotsJson.keys:
    keys.add(k)
  sort(keys)

  var restoredSlots = initOrderedTable[string, JsonNode]()
  for k in keys:
    let declOpt = findDecl(sortedDecls, SlotId(k))
    if declOpt.isNone:
      result = (zeroState, some(makeError(ekContract, "errUndeclaredSlot",
        "Slot '" & k & "' is not declared")))
      return
    let decl = declOpt.get()
    let val = slotsJson[k]
    if hasNonFiniteFloat(val):
      result = (zeroState, some(makeError(ekValidation, "errNonFiniteFloat",
        "Non-finite float value (NaN/Inf) is not valid JSON on slot '" & k & "'")))
      return
    if not matchesSlotType(decl.slotType, val):
      result = (zeroState, some(makeError(ekContract, "errSlotTypeMismatch",
        "Value kind does not match slot '" & k & "' type " & $decl.slotType)))
      return
    restoredSlots[k] = canonicalJson(val)

  for d in sortedDecls:
    if d.required and not restoredSlots.hasKey($d.id):
      result = (zeroState, some(makeError(ekContract, "errMissingRequiredSlot",
        "Required slot '" & $d.id & "' is missing from restored state")))
      return

  result = (State(
    declared: sortedDecls,
    slots: restoredSlots,
    version: version
  ), none(RuntimeError))
