## Fabriques sans état pour ncRouter et ncMerge (C11.2, C1.3, C7, C10, D6, R12, R31).
import std/[json, options, strutils, math]
import ../core/[ids, types, state]
import ./[contract_checks, merge_policy, cond_route, factory_common]

proc drillJsonPath(root: JsonNode, pathStr: string): Option[JsonNode] =
  if root.isNil:
    result = none(JsonNode)
    return
  let trimmed = pathStr.strip()
  if trimmed.len == 0:
    result = some(root)
    return
  var cur = root
  for part in trimmed.split('.'):
    if cur.isNil or cur.kind != JObject or not cur.hasKey(part):
      result = none(JsonNode)
      return
    cur = cur[part]
  result = some(cur)

proc asFloatVal(n: JsonNode): Option[float] =
  if n.isNil:
    result = none(float)
  elif n.kind == JInt:
    result = some(float(n.getBiggestInt()))
  elif n.kind == JFloat:
    result = some(n.getFloat())
  else:
    result = none(float)

proc isTruthyJson(vOpt: Option[JsonNode]): bool =
  if vOpt.isNone:
    result = false
    return
  let v = vOpt.get()
  if v.isNil or v.kind == JNull:
    result = false
  elif v.kind == JBool:
    result = v.getBool()
  elif v.kind == JInt:
    result = v.getBiggestInt() != 0
  elif v.kind == JFloat:
    result = v.getFloat() != 0.0
  elif v.kind == JString:
    result = v.getStr().len > 0
  elif v.kind == JArray or v.kind == JObject:
    result = v.len > 0
  else:
    result = true

proc matchPredicate(valOpt: Option[JsonNode], rule: JsonNode): bool =
  var hasExplicitOp = false
  if rule.hasKey("exists"):
    hasExplicitOp = true
    if rule["exists"].kind != JBool:
      result = false
      return
    let isPresent = valOpt.isSome and not valOpt.get().isNil and valOpt.get().kind != JNull
    if isPresent != rule["exists"].getBool():
      result = false
      return

  if rule.hasKey("equals"):
    hasExplicitOp = true
    if valOpt.isNone:
      result = false
      return
    if canonicalJson(valOpt.get()) != canonicalJson(rule["equals"]):
      result = false
      return

  if rule.hasKey("notEquals"):
    hasExplicitOp = true
    if valOpt.isNone:
      result = false
      return
    if canonicalJson(valOpt.get()) == canonicalJson(rule["notEquals"]):
      result = false
      return

  if rule.hasKey("contains"):
    hasExplicitOp = true
    if valOpt.isNone:
      result = false
      return
    let v = valOpt.get()
    let needle = rule["contains"]
    if v.kind == JString and needle.kind == JString:
      if not (needle.getStr() in v.getStr()):
        result = false
        return
    elif v.kind == JArray:
      var found = false
      let cNeedle = canonicalJson(needle)
      for item in v.items:
        if canonicalJson(item) == cNeedle:
          found = true
          break
      if not found:
        result = false
        return
    else:
      result = false
      return

  for opKey in ["gt", "gte", "lt", "lte"]:
    if rule.hasKey(opKey):
      hasExplicitOp = true
      if valOpt.isNone:
        result = false
        return
      let lhs = asFloatVal(valOpt.get())
      let rhs = asFloatVal(rule[opKey])
      if lhs.isNone or rhs.isNone:
        result = false
        return
      case opKey
      of "gt":
        if not (lhs.get() > rhs.get()):
          result = false
          return
      of "gte":
        if not (lhs.get() >= rhs.get()):
          result = false
          return
      of "lt":
        if not (lhs.get() < rhs.get()):
          result = false
          return
      of "lte":
        if not (lhs.get() <= rhs.get()):
          result = false
          return
      else:
        discard

  if not hasExplicitOp:
    result = isTruthyJson(valOpt)
  else:
    result = true

proc validateRouteRule(rule: JsonNode): Option[string] =
  if rule.isNil or rule.kind != JObject:
    result = some("Router rule must be a JSON object")
    return
  if not rule.hasKey("target") or rule["target"].kind != JString or rule["target"].getStr().strip().len == 0:
    result = some("Router rule requires non-empty string 'target'")
    return
  if rule.hasKey("whenInboxKind"):
    if rule["whenInboxKind"].kind != JString or rule["whenInboxKind"].getStr().strip().len == 0:
      result = some("Router rule 'whenInboxKind' must be a non-empty string")
      return
  if rule.hasKey("whenSlot"):
    if rule["whenSlot"].kind != JString or rule["whenSlot"].getStr().strip().len == 0:
      result = some("Router rule 'whenSlot' must be a non-empty string")
      return
  if rule.hasKey("whenPayloadField"):
    if rule["whenPayloadField"].kind != JString or rule["whenPayloadField"].getStr().strip().len == 0:
      result = some("Router rule 'whenPayloadField' must be a non-empty string")
      return
  if rule.hasKey("path"):
    if rule["path"].kind != JString:
      result = some("Router rule 'path' must be a string")
      return
  if not rule.hasKey("whenSlot") and not rule.hasKey("whenPayloadField") and not rule.hasKey("whenInboxKind"):
    result = some("Router rule requires at least one condition ('whenSlot', 'whenPayloadField', or 'whenInboxKind')")
    return
  if rule.hasKey("exists") and rule["exists"].kind != JBool:
    result = some("Router rule 'exists' must be a boolean")
    return
  for opKey in ["gt", "gte", "lt", "lte"]:
    if rule.hasKey(opKey):
      let opNode = rule[opKey]
      if opNode.kind == JInt:
        discard
      elif opNode.kind == JFloat:
        if classify(opNode.getFloat()) in {fcNan, fcInf, fcNegInf}:
          result = some("Router rule '" & opKey & "' must be a finite number")
          return
      else:
        result = some("Router rule '" & opKey & "' must be a number")
        return
  result = none(string)

proc evaluateRouteRule(rule: JsonNode, ctx: NodeContext, inboxSorted: seq[Envelope]): bool =
  if rule.isNil or rule.kind != JObject:
    result = false
    return
  let pathStr = if rule.hasKey("path") and rule["path"].kind == JString: rule["path"].getStr() else: ""

  if rule.hasKey("whenInboxKind"):
    if rule["whenInboxKind"].kind != JString:
      result = false
      return
    let expectedKind = rule["whenInboxKind"].getStr().strip()
    if expectedKind.len == 0 or inboxSorted.len == 0 or $inboxSorted[0].kind != expectedKind:
      result = false
      return

  if rule.hasKey("whenSlot"):
    if rule["whenSlot"].kind != JString:
      result = false
      return
    let sName = rule["whenSlot"].getStr().strip()
    let rawSlot = if sName.len > 0: ctx.stateSnapshot.getSlot(SlotId(sName)) else: none(JsonNode)
    let valOpt = if rawSlot.isSome and pathStr.len > 0: drillJsonPath(rawSlot.get(), pathStr)
                 else: rawSlot
    result = matchPredicate(valOpt, rule)
  elif rule.hasKey("whenPayloadField"):
    if rule["whenPayloadField"].kind != JString:
      result = false
      return
    let fPath = rule["whenPayloadField"].getStr().strip()
    let valOpt = if inboxSorted.len > 0: drillJsonPath(inboxSorted[0].payload, fPath)
                 else: none(JsonNode)
    result = matchPredicate(valOpt, rule)
  elif rule.hasKey("whenInboxKind"):
    result = true
  else:
    result = false

proc executeRouterNode*(nodeEdges, inEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  ## Exécute un nœud ncRouter en validant les contrats entrants et sélectionnant la cible déterministe (C1.3, C10, R12).
  let inboxSorted = sortedInbox(ctx.inbox)
  let inErr = validateInboxContracts(inEdges, inboxSorted, ctx.node.id, ctx.step)
  if inErr.isSome:
    result = NodeOutcome(err: inErr)
    return
  var targetName = ""
  let routesNode = getConfigNode(ctx.node, "routes")
  if not routesNode.isNil:
    if routesNode.kind != JArray:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidRouterRoutes",
          "Router routes must be a JSON array on '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
      )
      return
    for rule in routesNode.items:
      let ruleErr = validateRouteRule(rule)
      if ruleErr.isSome:
        result = NodeOutcome(
          err: some(makeError(ekValidation, "errInvalidRouteRule",
            ruleErr.get(), ctx.node.id, ctx.step))
        )
        return
    for rule in routesNode.items:
      if evaluateRouteRule(rule, ctx, inboxSorted):
        targetName = rule["target"].getStr().strip()
        break

  if targetName.len == 0 and routesNode.isNil:
    let condSel = selectConditionalTarget(nodeEdges, ctx.stateSnapshot, ctx.node.id, ctx.step)
    if condSel.error.isSome:
      result = NodeOutcome(err: condSel.error)
      return
    if condSel.found:
      targetName = condSel.target

  if targetName.len == 0:
    targetName = getConfigStr(ctx.node, "defaultTarget").strip()

  if targetName.len == 0:
    result = NodeOutcome(
      err: some(makeError(ekContract, "errNoMatchingRoute",
        "Router '" & $ctx.node.id & "' matched no route and has no defaultTarget", ctx.node.id, ctx.step))
    )
    return

  let targetId = NodeId(targetName)
  var hasEdgeToTarget = false
  for e in nodeEdges:
    if e.kind != mkError and not e.isErrorEdge and e.toNode == targetId:
      hasEdgeToTarget = true
      break
  if not hasEdgeToTarget:
    result = NodeOutcome(
      err: some(makeError(ekChannel, "errUndeclaredRouteTarget",
        "Router '" & $ctx.node.id & "' has no outgoing non-error edge to '" & targetName & "'",
        ctx.node.id, ctx.step))
    )
    return

  let fwdPayload = if inboxSorted.len > 0: cloneJson(inboxSorted[0].payload)
                   else: canonicalJson(%*{"routedTo": targetName})
  let outEnvs = buildNonErrorOutbound(
    ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, fwdPayload, some(targetId)
  )
  result = NodeOutcome(outbound: outEnvs)

proc makeRouterRunner*(edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncRouter avec routage déterministe (D6, R12, R31).
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let allEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      var outEdges: seq[EdgeDef] = @[]
      var inEdges: seq[EdgeDef] = @[]
      for e in allEdges:
        if e.fromNode == ctx.node.id: outEdges.add(e)
        if e.toNode == ctx.node.id: inEdges.add(e)
      if outEdges.len == 0:
        outEdges = allEdges
      result = executeRouterNode(outEdges, inEdges, ctx)
  )

proc makeRouterRunnerWithMap*(mapBox, inMapBox: EdgeLookupBox): NodeRunner =
  ## Construit un NodeRunner ncRouter indexé par tables d'arêtes entrantes et sortantes.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      let inEdges = lookupEdgesFor(addr inMapBox[], nil, ctx.node.id)
      result = executeRouterNode(nodeEdges, inEdges, ctx)
  )

proc executeMergeNode*(nodeEdges, inEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  ## Exécute un nœud ncMerge selon sa JoinPolicy et son mergeMode (C1.3, C7).
  result = executeMergeNodeWithPolicy(nodeEdges, inEdges, ctx)

proc makeMergeRunner*(edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncMerge agrégrant déterministement slots/inbox (R12, R31).
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let allEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      var outEdges: seq[EdgeDef] = @[]
      var inEdges: seq[EdgeDef] = @[]
      for e in allEdges:
        if e.fromNode == ctx.node.id: outEdges.add(e)
        if e.toNode == ctx.node.id: inEdges.add(e)
      if outEdges.len == 0:
        outEdges = allEdges
      result = executeMergeNode(outEdges, inEdges, ctx)
  )

proc makeMergeRunnerWithMap*(mapBox, inMapBox: EdgeLookupBox): NodeRunner =
  ## Construit un NodeRunner ncMerge indexé par tables d'arêtes entrantes et sortantes.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      let inEdges = lookupEdgesFor(addr inMapBox[], nil, ctx.node.id)
      result = executeMergeNode(nodeEdges, inEdges, ctx)
  )
