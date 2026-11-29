## Validation statique d'isolation, frontières, cycles et budget des sous-graphes (SPEC2 C8.3, C8.4, V1-V8).
import std/[json, options, sets, tables, strutils, math]
import ./[ids, types, graph]

type
  SubgraphValidateProc* = proc(g: GraphDef, strictErrorPaths: bool,
                               activeSubIds: seq[string]): ValidationResult {.gcsafe.}

const
  ValidJoinPolicies = ["all_required", "quorum", "first_success"]

proc isFinitePositiveBudget(v: float): bool =
  let fc = classify(v)
  result = (not (fc in {fcNan, fcInf, fcNegInf})) and (v > 0.0) and (v <= 10.0)

proc extractInlineGraph(n: NodeDef; issues: var seq[ValidationIssue]): tuple[present: bool, node: JsonNode, hasGraphKey: bool] =
  var found: JsonNode = nil
  var hasGraphKey = false
  if not n.config.isNil and n.config.kind == JObject:
    if n.config.hasKey("graph") and n.config["graph"].kind != JNull:
      hasGraphKey = true
      if n.config["graph"].kind != JObject:
        issues.add(makeIssue("C8.3", "errMalformedSubgraph",
          "Inline config.graph on node '" & $n.id & "' must be a JSON object", n.id))
      else:
        found = n.config["graph"]
    if n.config.hasKey("subgraph") and n.config["subgraph"].kind != JNull:
      if n.config["subgraph"].kind != JObject:
        issues.add(makeIssue("C8.3", "errMalformedSubgraph",
          "Inline config.subgraph on node '" & $n.id & "' must be a JSON object", n.id))
      elif found.isNil:
        found = n.config["subgraph"]
  if not n.meta.isNil and n.meta.kind == JObject:
    if n.meta.hasKey("graph") and n.meta["graph"].kind != JNull:
      hasGraphKey = true
      if n.meta["graph"].kind != JObject:
        issues.add(makeIssue("C8.3", "errMalformedSubgraph",
          "Inline meta.graph on node '" & $n.id & "' must be a JSON object", n.id))
      elif found.isNil:
        found = n.meta["graph"]
    if n.meta.hasKey("subgraph") and n.meta["subgraph"].kind != JNull:
      if n.meta["subgraph"].kind != JObject:
        issues.add(makeIssue("C8.3", "errMalformedSubgraph",
          "Inline meta.subgraph on node '" & $n.id & "' must be a JSON object", n.id))
      elif found.isNil:
        found = n.meta["subgraph"]
  result = (present: not found.isNil, node: found, hasGraphKey: hasGraphKey)

proc extractSubgraphId(n: NodeDef; hasGraphKey: bool;
                       issues: var seq[ValidationIssue]): string =
  var hasKey = false
  var rawVal: JsonNode = nil
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey("subgraphId"):
    hasKey = true
    rawVal = n.config["subgraphId"]
  elif not n.meta.isNil and n.meta.kind == JObject and n.meta.hasKey("subgraphId"):
    hasKey = true
    rawVal = n.meta["subgraphId"]

  if hasKey:
    if rawVal.isNil or rawVal.kind != JString or rawVal.getStr().strip().len == 0:
      issues.add(makeIssue("C8.3", "errEmptySubgraphId",
        "Subgraph node '" & $n.id & "' declares empty or non-string subgraphId", n.id))
      result = ""
      return
    result = rawVal.getStr().strip()
    return

  if hasGraphKey:
    issues.add(makeIssue("C8.3", "errEmptySubgraphId",
      "Subgraph node '" & $n.id & "' with 'graph' must declare non-empty subgraphId", n.id))
  result = ""

proc parseStringListField(cfg: JsonNode; key: string; nid: NodeId;
                          issues: var seq[ValidationIssue]): seq[string] =
  var res: seq[string] = @[]
  if not cfg.isNil and cfg.kind == JObject and cfg.hasKey(key) and cfg[key].kind != JNull:
    if cfg[key].kind != JArray:
      issues.add(makeIssue("C8.4", "errInvalidSubgraphConfig",
        "Subgraph node '" & $nid & "' config." & key & " must be an array", nid))
      result = res
      return
    for item in cfg[key].items:
      if item.kind != JString or item.getStr().strip().len == 0:
        issues.add(makeIssue("C8.4", "errInvalidSubgraphConfig",
          "Subgraph node '" & $nid & "' config." & key & " items must be non-empty strings", nid))
      else:
        res.add(item.getStr().strip())
  result = res

proc parseSlotMapField(cfg: JsonNode; key: string; nid: NodeId;
                       issues: var seq[ValidationIssue]): Table[string, string] =
  var tbl = initTable[string, string]()
  if not cfg.isNil and cfg.kind == JObject and cfg.hasKey(key) and cfg[key].kind != JNull:
    if cfg[key].kind != JObject:
      issues.add(makeIssue("C8.4", "errInvalidSubgraphConfig",
        "Subgraph node '" & $nid & "' config." & key & " must be a JSON object", nid))
      result = tbl
      return
    for k, v in cfg[key].pairs:
      if k.strip().len == 0 or v.kind != JString or v.getStr().strip().len == 0:
        issues.add(makeIssue("C8.4", "errInvalidSubgraphConfig",
          "Subgraph node '" & $nid & "' config." & key & " entries must map non-empty slot names", nid))
      else:
        tbl[k.strip()] = v.getStr().strip()
  result = tbl

proc validateSubgraphConfigOptions(n: NodeDef; issues: var seq[ValidationIssue]) =
  if n.config.isNil or n.config.kind != JObject:
    return
  if n.config.hasKey("allowBudgetOverrun") and n.config["allowBudgetOverrun"].kind != JNull:
    if n.config["allowBudgetOverrun"].kind != JBool:
      issues.add(makeIssue("C8.3", "errInvalidSubgraphConfig",
        "Subgraph node '" & $n.id & "' allowBudgetOverrun must be a boolean", n.id))
  if n.config.hasKey("maxBudgetEur") and n.config["maxBudgetEur"].kind != JNull:
    let mb = n.config["maxBudgetEur"]
    var v = -1.0
    if mb.kind == JInt:
      v = float(mb.getBiggestInt())
    elif mb.kind == JFloat:
      v = mb.getFloat()
    else:
      issues.add(makeIssue("C8.3", "errInvalidSubgraphBudget",
        "Subgraph node '" & $n.id & "' maxBudgetEur must be a number", n.id))
      v = 1.0
    if not isFinitePositiveBudget(v):
      issues.add(makeIssue("C8.3", "errInvalidSubgraphBudget",
        "Subgraph node '" & $n.id & "' maxBudgetEur must be finite > 0.0 and <= 10.0", n.id))
  if n.config.hasKey("joinPolicy") and n.config["joinPolicy"].kind != JNull:
    let jp = n.config["joinPolicy"]
    if jp.kind != JString or not (jp.getStr() in ValidJoinPolicies):
      issues.add(makeIssue("C8.3", "errInvalidJoinPolicy",
        "Subgraph node '" & $n.id & "' joinPolicy must be one of all_required, quorum, first_success", n.id))

proc validateSubgraphs*(g: GraphDef, strictErrorPaths: bool,
                        activeSubIds: seq[string],
                        validateFn: SubgraphValidateProc): seq[ValidationIssue] =
  ## Valide récursivement l'isolation des espaces de noms, frontières, cycles et budget des nœuds ncSubgraph (C8.3, C8.4).
  var issues: seq[ValidationIssue] = @[]
  var parentSlotSet = initHashSet[string]()
  for s in g.slots:
    if not s.id.isEmpty():
      parentSlotSet.incl($s.id)

  for n in g.nodes:
    if n.category != ncSubgraph:
      continue

    let inlineRes = extractInlineGraph(n, issues)
    let sid = extractSubgraphId(n, inlineRes.hasGraphKey, issues)
    validateSubgraphConfigOptions(n, issues)

    let isCyclic = sid.len > 0 and (sid in activeSubIds)
    if isCyclic:
      issues.add(makeIssue("C8.3", "errCyclicSubgraph",
        "Cyclic subgraphId '" & sid & "' detected on node '" & $n.id & "'", n.id))

    var boundaryReads: seq[string] = @[]
    var boundaryReadsSet = initHashSet[string]()
    for r in n.reads:
      let rs = $r
      if rs.len > 0 and not (rs in boundaryReadsSet):
        boundaryReads.add(rs)
        boundaryReadsSet.incl(rs)
    for rs in parseStringListField(n.config, "reads", n.id, issues):
      if not (rs in boundaryReadsSet):
        boundaryReads.add(rs)
        boundaryReadsSet.incl(rs)
      if not (rs in parentSlotSet):
        issues.add(makeIssue("C8.4", "errUndeclaredSubgraphBoundarySlot",
          "Subgraph node '" & $n.id & "' config.reads references undeclared parent slot '" & rs & "'", n.id))

    var boundaryWrites: seq[string] = @[]
    var boundaryWritesSet = initHashSet[string]()
    for w in n.writes:
      let ws = $w
      if ws.len > 0 and not (ws in boundaryWritesSet):
        boundaryWrites.add(ws)
        boundaryWritesSet.incl(ws)
    for ws in parseStringListField(n.config, "writes", n.id, issues):
      if not (ws in boundaryWritesSet):
        boundaryWrites.add(ws)
        boundaryWritesSet.incl(ws)
      if not (ws in parentSlotSet):
        issues.add(makeIssue("C8.4", "errUndeclaredSubgraphBoundarySlot",
          "Subgraph node '" & $n.id & "' config.writes references undeclared parent slot '" & ws & "'", n.id))

    let inputMap = parseSlotMapField(n.config, "inputMap", n.id, issues)
    let outputMap = parseSlotMapField(n.config, "outputMap", n.id, issues)

    for pSlot in inputMap.values:
      if not (pSlot in parentSlotSet):
        issues.add(makeIssue("C8.4", "errUndeclaredSubgraphBoundarySlot",
          "Subgraph node '" & $n.id & "' inputMap references undeclared parent slot '" & pSlot & "'", n.id))

    var exportedParentSlots = boundaryWritesSet
    for pSlot in outputMap.keys:
      exportedParentSlots.incl(pSlot)
      if not (pSlot in parentSlotSet):
        issues.add(makeIssue("C8.4", "errUndeclaredSubgraphBoundarySlot",
          "Subgraph node '" & $n.id & "' outputMap references undeclared parent slot '" & pSlot & "'", n.id))

    if sid.len > 0:
      let nsPrefix = sid & "::"
      for s in g.slots:
        let sName = $s.id
        if sName.startsWith(nsPrefix) and not (sName in exportedParentSlots):
          issues.add(makeIssue("C8.4", "errSubgraphNamespaceCollision",
            "Parent slot '" & sName & "' collides with subgraph namespace '" & nsPrefix & "'", n.id))

      for pn in g.nodes:
        if pn.id == n.id:
          continue
        for pr in pn.reads:
          let rs = $pr
          if rs.startsWith(nsPrefix) and not (rs in exportedParentSlots):
            issues.add(makeIssue("C8.4", "errSubgraphCrossNamespaceAccess",
              "Parent node '" & $pn.id & "' reads unexported subgraph slot '" & rs & "'", pn.id))
        for pw in pn.writes:
          let ws = $pw
          if ws.startsWith(nsPrefix) and not (ws in exportedParentSlots):
            issues.add(makeIssue("C8.4", "errSubgraphCrossNamespaceAccess",
              "Parent node '" & $pn.id & "' writes unexported subgraph slot '" & ws & "'", pn.id))

    if inlineRes.present:
      let decRes = graphFromJson(inlineRes.node)
      if decRes.issue.isSome:
        var iss = decRes.issue.get()
        if iss.nodeId.isEmpty():
          iss.nodeId = n.id
        issues.add(iss)
      else:
        let childG = decRes.graph
        var childSlotSet = initHashSet[string]()
        for cs in childG.slots:
          if not cs.id.isEmpty():
            childSlotSet.incl($cs.id)

        var bridgedChildSlots = initHashSet[string]()
        for rs in boundaryReads:
          bridgedChildSlots.incl(rs)
        for ws in boundaryWrites:
          bridgedChildSlots.incl(ws)
        for cSlot in inputMap.keys:
          bridgedChildSlots.incl(cSlot)
          if not (cSlot in childSlotSet):
            issues.add(makeIssue("C8.4", "errUndeclaredSubgraphBoundarySlot",
              "Subgraph node '" & $n.id & "' inputMap references undeclared child slot '" & cSlot & "'", n.id))
        for cSlot in outputMap.values:
          bridgedChildSlots.incl(cSlot)
          if not (cSlot in childSlotSet):
            issues.add(makeIssue("C8.4", "errUndeclaredSubgraphBoundarySlot",
              "Subgraph node '" & $n.id & "' outputMap references undeclared child slot '" & cSlot & "'", n.id))

        for rs in boundaryReads:
          var mappedByInput = false
          for pSlot in inputMap.values:
            if pSlot == rs:
              mappedByInput = true
              break
          if not mappedByInput and not (rs in childSlotSet):
            issues.add(makeIssue("C8.4", "errUndeclaredSubgraphBoundarySlot",
              "Subgraph node '" & $n.id & "' read slot '" & rs & "' is missing in child graph slots", n.id))

        for ws in boundaryWrites:
          if not outputMap.hasKey(ws) and not (ws in childSlotSet):
            issues.add(makeIssue("C8.4", "errUndeclaredSubgraphBoundarySlot",
              "Subgraph node '" & $n.id & "' write slot '" & ws & "' is missing in child graph slots", n.id))

        for cn in childG.nodes:
          for cr in cn.reads:
            let rs = $cr
            if not (rs in childSlotSet) and not (rs in bridgedChildSlots):
              issues.add(makeIssue("C8.4", "errSubgraphCrossNamespaceAccess",
                "Child node '" & $cn.id & "' reads undeclared or unbridged slot '" & rs & "'", cn.id))
            elif (rs in parentSlotSet) and not (rs in childSlotSet):
              issues.add(makeIssue("C8.4", "errSubgraphCrossNamespaceAccess",
                "Child node '" & $cn.id & "' reads parent slot '" & rs & "' without boundary declaration", cn.id))
          for cw in cn.writes:
            let ws = $cw
            if not (ws in childSlotSet) and not (ws in bridgedChildSlots):
              issues.add(makeIssue("C8.4", "errSubgraphCrossNamespaceAccess",
                "Child node '" & $cn.id & "' writes undeclared or unbridged slot '" & ws & "'", cn.id))

        if not validateFn.isNil and not isCyclic:
          var nextActive = activeSubIds
          if sid.len > 0:
            nextActive.add(sid)
          let childVal = validateFn(childG, strictErrorPaths, nextActive)
          for cIss in childVal.issues:
            issues.add(cIss)

  result = issues
