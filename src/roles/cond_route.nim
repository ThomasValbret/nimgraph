## Sélection de cible d'un routeur par conditions d'arête typées : première arête vraie dans l'ordre déclaré (C10.1, C10.2, AC10.2).
import std/[json, options]
import ../core/[ids, types, state]

type
  ConditionalRouteResult* = object
    hasConditions*: bool
    found*: bool
    target*: string
    error*: Option[RuntimeError]

proc selectConditionalTarget*(nodeEdges: seq[EdgeDef], snapshot: State,
                              nodeId: NodeId, step: int): ConditionalRouteResult =
  ## Évalue purement les conditions des arêtes sortantes non-erreur ; une arête sans condition vaut 'always' (C10.2).
  var anyCond = false
  for e in nodeEdges:
    if e.kind != mkError and not e.isErrorEdge and e.condition.isSome:
      anyCond = true
      break
  if not anyCond:
    return ConditionalRouteResult(hasConditions: false)
  let lookup: SlotLookup = proc(slotId: string): Option[JsonNode] {.gcsafe.} =
    result = snapshot.getSlot(SlotId(slotId))
  for e in nodeEdges:
    if e.kind == mkError or e.isErrorEdge:
      continue
    if e.condition.isNone:
      return ConditionalRouteResult(hasConditions: true, found: true, target: $e.toNode)
    let r = evalCondition(e.condition.get(), lookup)
    if not r.ok:
      return ConditionalRouteResult(hasConditions: true, error: some(makeError(
        ekContract, r.code, "Edge '" & $e.id & "' condition failed closed: " & r.message,
        nodeId, step, meta = canonicalJson(%*{"edgeId": $e.id}))))
    if r.value:
      return ConditionalRouteResult(hasConditions: true, found: true, target: $e.toNode)
  result = ConditionalRouteResult(hasConditions: true)
