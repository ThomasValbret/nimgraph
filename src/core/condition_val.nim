## Règles de validation statique des conditions d'arête et des nœuds humains (C9.1, C9.3, C10.2, SI-35, V4, V5, V7).
import std/[options, sets]
import ./[ids, types, graph, human]

proc validateConditionsAndHumans*(g: GraphDef): seq[ValidationIssue] =
  ## Valide les conditions typées (source routeur, slots déclarés) et les nœuds ncHuman (C9, C10.2, SI-35).
  var issues: seq[ValidationIssue] = @[]
  var slotIds = initHashSet[string]()
  for s in g.slots:
    slotIds.incl($s.id)
  for e in g.edges:
    if e.condition.isNone:
      continue
    let fromOpt = g.findNode(e.fromNode)
    if e.kind == mkError or e.isErrorEdge:
      issues.add(makeIssue("C10.2", "errConditionOnErrorEdge",
        "Edge '" & $e.id & "' is an error edge and cannot carry an EdgeCondition (C10.2)", edgeId = e.id))
    if fromOpt.isSome and fromOpt.get().category != ncRouter:
      issues.add(makeIssue("C10.2", "errConditionOnNonRouterEdge",
        "Edge '" & $e.id & "' carries an EdgeCondition but its source is not a ncRouter (C10.2)",
        e.fromNode, e.id))
    for sid in collectConditionSlots(e.condition.get()):
      if not (sid in slotIds):
        issues.add(makeIssue("V5", "errUndeclaredConditionSlot",
          "Edge '" & $e.id & "' condition references undeclared slot '" & sid & "'", edgeId = e.id))
  for n in g.nodes:
    if n.category != ncHuman:
      continue
    var hasOut = false
    for oe in g.outgoingEdges(n.id):
      if oe.kind in {mkControl, mkData} and not oe.isErrorEdge:
        hasOut = true
        break
    if not hasOut:
      issues.add(makeIssue("C9.3", "errHumanWithoutOutgoingEdge",
        "ncHuman node '" & $n.id & "' requires an outgoing control or data edge (C9.3)", n.id))
    for iss in validateHumanDeadlineConfig(g, n):
      issues.add(iss)
  result = issues
