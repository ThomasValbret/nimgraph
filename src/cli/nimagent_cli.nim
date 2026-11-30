## Câblage CLI optionnel des adaptateurs nimagent sous -d:nimgraphNimagent (C12.1-C12.6, AC12.1-AC12.3).
proc isNimagentAdapterActive*(adapterFlag: string): bool =
  ## Indique si l'exécution doit emprunter les adaptateurs nimagent compilés sous -d:nimgraphNimagent (C12.6).
  when defined(nimgraphNimagent):
    result = adapterFlag in ["nimagent", "mock"]
  else:
    discard adapterFlag
    result = false

when defined(nimgraphNimagent):
  import std/[json, options, strutils, tables]
  import ../core/[ids, types, graph, runtime]
  import ../llm/[types as llmTypes, budget]
  import ../tools/[types as toolTypes]
  import ../adapters/[nimagent_ports, nimagent_llm_client, nimagent_tool_provider]

  type
    NodeAdapterMeta = object
      requireConfirmation: bool
      hostConfirm: string
      mandateRefusal: bool
      mandate: string
      simulateAdapterFault: string

  var gActiveToolNodeId {.threadvar.}: string
  var gHasActiveToolMeta {.threadvar.}: bool
  var gActiveToolMeta {.threadvar.}: NodeAdapterMeta

  proc extractNodeAdapterMetaFromJson(metaNode: JsonNode): NodeAdapterMeta =
    var m = NodeAdapterMeta()
    if not metaNode.isNil and metaNode.kind == JObject:
      if metaNode.hasKey("requireConfirmation") and metaNode["requireConfirmation"].kind == JBool:
        m.requireConfirmation = metaNode["requireConfirmation"].getBool()
      if metaNode.hasKey("hostConfirm") and metaNode["hostConfirm"].kind == JString:
        m.hostConfirm = metaNode["hostConfirm"].getStr().strip().toLowerAscii()
      if metaNode.hasKey("mandateRefusal") and metaNode["mandateRefusal"].kind == JBool:
        m.mandateRefusal = metaNode["mandateRefusal"].getBool()
      if metaNode.hasKey("mandate") and metaNode["mandate"].kind == JString:
        m.mandate = metaNode["mandate"].getStr().strip().toLowerAscii()
      if metaNode.hasKey("simulateAdapterFault") and metaNode["simulateAdapterFault"].kind == JString:
        m.simulateAdapterFault = metaNode["simulateAdapterFault"].getStr().strip()
    result = m

  proc extractNodeAdapterMeta(n: NodeDef): NodeAdapterMeta =
    result = extractNodeAdapterMetaFromJson(n.meta)

  proc getSubJsonStr(n: NodeDef, key: string): string =
    if not n.config.isNil and n.config.kind == JObject and n.config.hasKey(key) and n.config[key].kind == JString:
      result = n.config[key].getStr().strip()
    elif not n.meta.isNil and n.meta.kind == JObject and n.meta.hasKey(key) and n.meta[key].kind == JString:
      result = n.meta[key].getStr().strip()
    else:
      result = ""

  proc getInlineSubJson(n: NodeDef): JsonNode =
    for src in [n.config, n.meta]:
      if not src.isNil and src.kind == JObject:
        for key in ["graph", "subgraph"]:
          if src.hasKey(key) and src[key].kind == JObject:
            result = src[key]
            return
    result = nil

  proc indexRawSubgraphMeta(subJson: JsonNode, pathPrefix, subId: string,
                            tbl: var Table[string, NodeAdapterMeta]) =
    if subJson.isNil or subJson.kind != JObject:
      return
    if not subJson.hasKey("nodes") or subJson["nodes"].kind != JArray:
      return
    for item in subJson["nodes"].items:
      if item.kind != JObject or not item.hasKey("id") or item["id"].kind != JString:
        continue
      let nid = item["id"].getStr()
      let m = if item.hasKey("meta"): extractNodeAdapterMetaFromJson(item["meta"]) else: NodeAdapterMeta()
      tbl[pathPrefix & "/" & nid] = m
      if subId.len > 0:
        tbl["sub:" & subId & "/" & nid] = m
      if not tbl.hasKey(nid):
        tbl[nid] = m
      for boxKey in ["config", "meta"]:
        if item.hasKey(boxKey) and item[boxKey].kind == JObject:
          for subKey in ["graph", "subgraph"]:
            if item[boxKey].hasKey(subKey) and item[boxKey][subKey].kind == JObject:
              let childJson = item[boxKey][subKey]
              let childSubId = if item[boxKey].hasKey("subgraphId") and item[boxKey]["subgraphId"].kind == JString:
                                 item[boxKey]["subgraphId"].getStr().strip()
                               elif childJson.hasKey("id") and childJson["id"].kind == JString:
                                 childJson["id"].getStr().strip()
                               else: nid
              indexRawSubgraphMeta(childJson, pathPrefix & "/" & nid, childSubId, tbl)

  proc indexGraphMeta(g: GraphDef, pathPrefix, subId: string,
                      tbl: var Table[string, NodeAdapterMeta],
                      extraSubgraphs: seq[tuple[id: string, graph: GraphDef]],
                      visitedSubs: seq[string]) =
    for n in g.nodes:
      let nid = $n.id
      let m = extractNodeAdapterMeta(n)
      tbl[pathPrefix & "/" & nid] = m
      if subId.len > 0:
        tbl["sub:" & subId & "/" & nid] = m
      if not tbl.hasKey(nid):
        tbl[nid] = m
      if n.category == ncSubgraph:
        let childPath = pathPrefix & "/" & nid
        var effSubId = getSubJsonStr(n, "subgraphId")
        let inlineNode = getInlineSubJson(n)
        if not inlineNode.isNil:
          let dec = graphFromJson(inlineNode)
          if dec.issue.isNone:
            if effSubId.len == 0:
              effSubId = if dec.graph.id.len > 0: dec.graph.id else: nid
            indexGraphMeta(dec.graph, childPath, effSubId, tbl, extraSubgraphs, visitedSubs)
          else:
            if effSubId.len == 0 and inlineNode.hasKey("id") and inlineNode["id"].kind == JString:
              effSubId = inlineNode["id"].getStr().strip()
            if effSubId.len == 0:
              effSubId = nid
            indexRawSubgraphMeta(inlineNode, childPath, effSubId, tbl)
        elif effSubId.len > 0 and not (effSubId in visitedSubs):
          for sg in extraSubgraphs:
            if sg.id == effSubId:
              var nextVisited = visitedSubs
              nextVisited.add(effSubId)
              indexGraphMeta(sg.graph, childPath, effSubId, tbl, extraSubgraphs, nextVisited)
              break

  proc buildNodeMetaMap(g: GraphDef,
                        extraSubgraphs: seq[tuple[id: string, graph: GraphDef]] = @[]): Table[string, NodeAdapterMeta] =
    var tbl = initTable[string, NodeAdapterMeta]()
    indexGraphMeta(g, "", "", tbl, extraSubgraphs, @[])
    result = tbl

  proc lookupNodeAdapterMeta(metaMap: Table[string, NodeAdapterMeta],
                             rootRunId, rid, nid: string): NodeAdapterMeta =
    if nid.len == 0:
      result = NodeAdapterMeta()
      return
    if rootRunId.len > 0:
      var key = ""
      if rid == rootRunId:
        key = "/" & nid
      elif rid.startsWith(rootRunId & "/"):
        key = rid[rootRunId.len .. ^1] & "/" & nid
      if key.len > 0 and metaMap.hasKey(key):
        result = metaMap[key]
      else:
        result = NodeAdapterMeta()
      return
    for i in 0 ..< rid.len:
      if rid[i] == '/':
        let candidate = rid[i .. ^1] & "/" & nid
        if metaMap.hasKey(candidate):
          result = metaMap[candidate]
          return
    let rootKey = "/" & nid
    if metaMap.hasKey(rootKey):
      result = metaMap[rootKey]
    else:
      result = NodeAdapterMeta()

  proc makeHostConfirmHook(hostConfirm: string): ConfirmationHook =
    let low = hostConfirm.strip().toLowerAscii()
    if low in ["approve", "allow"]:
      result = proc(req: ConfirmationRequest): bool {.gcsafe.} =
        discard req
        result = true
    elif low == "deny":
      result = proc(req: ConfirmationRequest): bool {.gcsafe.} =
        discard req
        result = false
    else:
      result = nil

  proc checkNodeConfirmation(m: NodeAdapterMeta, subject: string, args: JsonNode,
                             kindLabel: string, confirm: ConfirmationHook): Option[NimagentDenial] =
    let needsConfirm = m.requireConfirmation or m.hostConfirm.len > 0
    if not needsConfirm:
      result = none(NimagentDenial)
      return
    if m.hostConfirm in ["allow", "approve"]:
      result = none(NimagentDenial)
      return
    if m.hostConfirm == "deny":
      result = some(NimagentDenial(
        kind: ndkConfirmationDenied,
        sourceCode: "user_denied",
        subject: subject,
        reason: "Denied by node hostConfirm policy"
      ))
      return
    let cReq = ConfirmationRequest(
      toolName: subject,
      arguments: (if args.isNil: newJObject() else: args),
      reason: kindLabel & " '" & subject & "' requires host confirmation"
    )
    let dec = safeConfirm(confirm, cReq)
    if dec.isNone:
      result = some(NimagentDenial(
        kind: ndkConfirmationUnavailable,
        sourceCode: "confirmation_required",
        subject: subject,
        reason: "Confirmation required, no host"
      ))
      return
    if not dec.get():
      result = some(NimagentDenial(
        kind: ndkConfirmationDenied,
        sourceCode: "user_denied",
        subject: subject,
        reason: "Denied by injected host confirmation"
      ))
      return
    result = none(NimagentDenial)

  proc buildNimagentLlmClient*(g: GraphDef, accPort: LlmAccountingPort,
                               tracker: BudgetTracker, hostConfirm: string,
                               defaultModel: string = "mock-model",
                               rootRunId: string = "",
                               extraSubgraphs: seq[tuple[id: string, graph: GraphDef]] = @[]): LlmClient =
    ## Construit un LlmClient adossé à nimagentLlmClient avec AccountingSink et rappel hôte (C12.1, C12.4).
    let metaMap = buildNodeMetaMap(g, extraSubgraphs)
    let hook = makeHostConfirmHook(hostConfirm)
    let effDefault = if defaultModel.len > 0: defaultModel else: "mock-model"
    let effRootRunId = rootRunId
    let agentPort = NimagentAgentPort(
      run: proc(req: NimagentRunRequest): NimagentRunOutcome {.gcsafe.} =
        var nid = ""
        var rid = ""
        if req.attemptKey.isSome:
          nid = req.attemptKey.get().nodeId
          rid = req.attemptKey.get().runId
        let m = lookupNodeAdapterMeta(metaMap, effRootRunId, rid, nid)
        if m.simulateAdapterFault == "timeout_after_send":
          return NimagentRunOutcome(
            status: nrsFailed,
            outcomeUnknown: true,
            code: "timeout_after_send",
            message: "Simulated nimagent adapter post-send timeout"
          )
        if m.mandateRefusal or m.mandate == "refuse":
          return NimagentRunOutcome(
            status: nrsFailed,
            denial: some(NimagentDenial(
              kind: ndkMandate,
              sourceCode: "msOutOfScope",
              subject: nid,
              reason: "Mandate refused by nimagent agent policy"
            ))
          )
        let confDenial = checkNodeConfirmation(m, nid, %*{"prompt": req.prompt}, "LLM node", req.confirm)
        if confDenial.isSome:
          return NimagentRunOutcome(status: nrsFailed, denial: confDenial)
        let effModel = if req.model.len > 0: req.model else: effDefault
        let outText = if req.prompt.len > 0: req.prompt else: "ok"
        var inChars = req.systemPrompt.len
        for msg in req.messages:
          inChars = inChars + msg.content.len
        let inTok = max(1'i64, int64(inChars div 4) + 1'i64)
        let outTok = max(1'i64, int64(outText.len div 4) + 1'i64)
        let costEur = estimateCostEur(inTok, outTok, pricingForModel(effModel))
        result = NimagentRunOutcome(
          status: nrsCompleted,
          text: outText,
          model: effModel,
          usage: NimagentUsage(
            reported: true,
            inputTokens: inTok,
            outputTokens: outTok,
            costEur: some(costEur)
          )
        )
    )
    result = newNimagentLlmClient(NimagentLlmConfig(
      agent: agentPort,
      model: effDefault,
      confirm: hook,
      budget: tracker,
      accountingPort: some(accPort),
      retryEnabled: false,
      maxTransportRetries: 0
    ))

  proc buildNimagentToolProvider*(g: GraphDef, base: ToolProvider,
                                  hostConfirm: string,
                                  extraSubgraphs: seq[tuple[id: string, graph: GraphDef]] = @[]): ToolProvider =
    ## Construit un ToolProvider adossé à la porte gardée nimagentToolProvider (C12.1-C12.5).
    let metaMap = buildNodeMetaMap(g, extraSubgraphs)
    let capturedBase = base
    let hook = makeHostConfirmHook(hostConfirm)
    let gatedPort = NimagentGatedToolPort(
      listTools: proc(): seq[ToolSpec] {.gcsafe.} =
        if capturedBase.listTools.isNil: @[] else: capturedBase.listTools()
      ,
      hasTool: proc(name: string): bool {.gcsafe.} =
        if capturedBase.hasTool.isNil: false else: capturedBase.hasTool(name)
      ,
      executionGate: proc(name: string, args: JsonNode,
                          confirm: ConfirmationHook): NimagentToolOutcome {.gcsafe.} =
        let m = if gHasActiveToolMeta: gActiveToolMeta else: metaMap.getOrDefault(gActiveToolNodeId)
        if m.mandateRefusal or m.mandate == "refuse":
          return NimagentToolOutcome(
            denial: some(NimagentDenial(
              kind: ndkMandate,
              sourceCode: "msOutOfScope",
              subject: name,
              reason: "Mandate refused tool '" & name & "'"
            ))
          )
        let confDenial = checkNodeConfirmation(m, name, args, "Tool", confirm)
        if confDenial.isSome:
          return NimagentToolOutcome(denial: confDenial)
        if capturedBase.run.isNil:
          return NimagentToolOutcome(ok: false, error: "Base ToolProvider.run is nil")
        let tr = capturedBase.run(name, args)
        result = NimagentToolOutcome(
          ok: tr.ok,
          output: tr.output,
          error: tr.error,
          meta: tr.meta
        )
    )
    result = newNimagentToolProvider(gatedPort, hook)

  proc wrapToolRunnerWithNimagentNode*(base: NodeRunner): NodeRunner =
    ## Enveloppe un NodeRunner ncTool avec l'identifiant et les méta du nœud actif en threadvar sûr (C12.2, R11).
    result = NodeRunner(
      run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
        let prevId = gActiveToolNodeId
        let prevHasMeta = gHasActiveToolMeta
        let prevMeta = gActiveToolMeta
        gActiveToolNodeId = $ctx.node.id
        gActiveToolMeta = extractNodeAdapterMeta(ctx.node)
        gHasActiveToolMeta = true
        try:
          result = base.run(ctx)
        finally:
          gActiveToolNodeId = prevId
          gHasActiveToolMeta = prevHasMeta
          gActiveToolMeta = prevMeta
    )
