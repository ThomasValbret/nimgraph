## Exécution isolée de ncSubgraph : frontières de slots, AccountingScope imbriqué et checkpoint/reprise (SPEC2 C8.3, AC8.2, AC8.3, T3-12, T3-15).
import std/[json, options, algorithm, strutils, math]
import ../core/[ids, types, graph, validate, checkpoint, accounting, runtime]
import ../llm/budget
import ./accounting_bridge

const
  DefaultSubgraphMaxDepth* = 4

type
  SubgraphExecDeps* = object
    maxSubgraphDepth*: int
    strictErrorPaths*: bool
    roles*: seq[RoleSpec]
    defaultModel*: string
    subgraphs*: seq[tuple[id: string, graph: GraphDef]]
    lookupSubgraph*: proc(subId: string): Option[GraphDef] {.gcsafe.}
    acquireRouter*: proc(): Option[ChannelRouter] {.gcsafe.}
    buildChildRegistry*: proc(childDepth: int, g: GraphDef): NodeRegistry {.gcsafe.}

proc mixSubSeed64(x: uint64): uint64 =
  var z = x + 0x9e3779b97f4a7c15'u64
  z = (z xor (z shr 30)) * 0xbf58476d1ce4e5b9'u64
  z = (z xor (z shr 27)) * 0x94d049bb133111eb'u64
  result = z xor (z shr 31)

proc makeSubChildRng(seed: uint64): Rng =
  var s = if seed == 0'u64: 0x9e3779b97f4a7c15'u64 else: seed
  result = Rng(
    nextInt: proc(bound: int): int {.gcsafe.} =
      if bound <= 0:
        result = 0
      else:
        s = s + 0x9e3779b97f4a7c15'u64
        result = int(mixSubSeed64(s) mod uint64(bound)),
    nextFloat: proc(): float {.gcsafe.} =
      s = s + 0x9e3779b97f4a7c15'u64
      result = float((mixSubSeed64(s) shr 11) and 0x1FFFFFFFFFFFFF'u64) / float(0x20000000000000'u64)
  )

proc getSubNodeField(n: NodeDef, key: string): JsonNode =
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey(key) and n.config[key].kind != JNull:
    result = n.config[key]
  elif not n.meta.isNil and n.meta.kind == JObject and n.meta.hasKey(key) and n.meta[key].kind != JNull:
    result = n.meta[key]
  else:
    result = nil

proc getSubNodeStr(n: NodeDef, key: string, defaultVal: string = ""): string =
  let node = getSubNodeField(n, key)
  if not node.isNil and node.kind == JString:
    result = node.getStr()
  else:
    result = defaultVal

proc extractInlineSubgraphJson(n: NodeDef): tuple[present: bool, node: JsonNode, err: Option[RuntimeError]] =
  for src in [n.config, n.meta]:
    if not src.isNil and src.kind == JObject:
      for key in ["graph", "subgraph"]:
        if src.hasKey(key) and src[key].kind != JNull:
          if src[key].kind != JObject:
            result = (false, nil, some(makeError(ekValidation, "errMalformedSubgraph",
              "Inline " & key & " on node '" & $n.id & "' must be a JSON object", n.id)))
            return
          result = (true, src[key], none(RuntimeError))
          return
  result = (false, nil, none(RuntimeError))

proc buildSubOutbound(fromNode: NodeId, step: int, interlocutor: InterlocutorId,
                      edges: seq[EdgeDef], payload: JsonNode): seq[Envelope] =
  let safePayload = if payload.isNil: newJObject() else: canonicalJson(payload)
  var outEnvs: seq[Envelope] = @[]
  var idx = 0
  for edge in edges:
    if edge.kind == mkError or edge.isErrorEdge:
      continue
    outEnvs.add(Envelope(
      schemaVersion: CurrentSchemaVersion,
      id: $fromNode & "-" & $step & "-" & $edge.id & "-" & $idx,
      kind: edge.kind,
      channelId: edge.channelId,
      fromNode: fromNode,
      toNode: some(edge.toNode),
      step: step,
      payload: cloneJson(safePayload),
      interlocutorId: interlocutor,
      meta: newJNull()
    ))
    idx = idx + 1
  result = outEnvs

proc parseSubgraphBudgetOpts(n: NodeDef, step: int):
    tuple[allowOverrun: bool, hasMaxEur: bool, maxMicroUsd: int64, err: Option[RuntimeError]] =
  var allowOverrun = false
  let overNode = getSubNodeField(n, "allowBudgetOverrun")
  if not overNode.isNil:
    if overNode.kind != JBool:
      result = (false, false, 0'i64, some(makeError(ekValidation, "errInvalidSubgraphConfig",
        "allowBudgetOverrun on node '" & $n.id & "' must be a boolean", n.id, step)))
      return
    allowOverrun = overNode.getBool()

  var hasMax = false
  var maxMicro = 0'i64
  let maxNode = getSubNodeField(n, "maxBudgetEur")
  if not maxNode.isNil:
    var eurVal = -1.0
    if maxNode.kind == JInt:
      eurVal = float(maxNode.getBiggestInt())
    elif maxNode.kind == JFloat:
      eurVal = maxNode.getFloat()
    else:
      result = (false, false, 0'i64, some(makeError(ekValidation, "errInvalidSubgraphBudget",
        "maxBudgetEur on node '" & $n.id & "' must be a number", n.id, step)))
      return
    let fc = classify(eurVal)
    if (fc in {fcNan, fcInf, fcNegInf}) or eurVal <= 0.0 or eurVal > HardCeilingEur:
      result = (false, false, 0'i64, some(makeError(ekValidation, "errInvalidSubgraphBudget",
        "maxBudgetEur on node '" & $n.id & "' must be finite > 0.0 and <= 10.0", n.id, step)))
      return
    let conv = eurToMicroUsd(eurVal)
    if not conv.ok:
      result = (false, false, 0'i64, some(makeError(ekValidation, "errInvalidSubgraphBudget",
        "Invalid maxBudgetEur conversion on node '" & $n.id & "'", n.id, step)))
      return
    hasMax = true
    maxMicro = conv.microUsd
  result = (allowOverrun, hasMax, maxMicro, none(RuntimeError))

proc buildSubgraphAccounting(ctx: NodeContext, allowOverrun, hasMaxEur: bool,
                             maxMicroUsd: int64):
    tuple[sinkOpt: Option[AccountingSink], skipWrap: bool] =
  let hasParentAcc = not ctx.accounting.reserve.isNil
  if allowOverrun:
    let capOpt = if hasMaxEur: some(maxMicroUsd) else: none(int64)
    let localLedger = newMemoryAccountingLedger(capOpt)
    result = (some(localLedger.asSink()), false)
    return

  if not hasParentAcc and not hasMaxEur:
    result = (none(AccountingSink), false)
    return

  let accPtr = unsafeAddr ctx.accounting
  if hasMaxEur and not hasParentAcc:
    result = (some(newMemoryAccountingLedger(some(maxMicroUsd)).asSink()), false)
    return

  let hasLocal = hasMaxEur
  let localSink = if hasLocal: newMemoryAccountingLedger(some(maxMicroUsd)).asSink()
                  else: AccountingSink()
  template pickErr(lErr, pErr: Option[RuntimeError]): Option[RuntimeError] =
    if pErr.isSome: pErr else: lErr

  let merged = AccountingSink(
    reserve: proc(id: AttemptId, scope: AccountingScope, est: int64): Option[RuntimeError] {.gcsafe.} =
      if hasLocal:
        let lErr = localSink.reserve(id, scope, est)
        if lErr.isSome:
          result = lErr
          return
      let pErr = accPtr[].reserve(id, scope, est)
      if pErr.isSome and hasLocal and not localSink.releaseBeforeSend.isNil:
        discard localSink.releaseBeforeSend(id, scope)
      result = pErr
    ,
    settle: proc(id: AttemptId, scope: AccountingScope, act: int64, usage: JsonNode): Option[RuntimeError] {.gcsafe.} =
      let lErr = if hasLocal: localSink.settle(id, scope, act, usage) else: none(RuntimeError)
      let pErr = if not accPtr[].settle.isNil: accPtr[].settle(id, scope, act, usage) else: none(RuntimeError)
      result = pickErr(lErr, pErr)
    ,
    markUnknown: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
      let lErr = if hasLocal: localSink.markUnknown(id, scope) else: none(RuntimeError)
      let pErr = if not accPtr[].markUnknown.isNil: accPtr[].markUnknown(id, scope) else: none(RuntimeError)
      result = pickErr(lErr, pErr)
    ,
    releaseBeforeSend: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
      let lErr = if hasLocal: localSink.releaseBeforeSend(id, scope) else: none(RuntimeError)
      let pErr = if not accPtr[].releaseBeforeSend.isNil: accPtr[].releaseBeforeSend(id, scope) else: none(RuntimeError)
      result = pickErr(lErr, pErr)
    ,
    snapshot: proc(): AccountingSnapshot {.gcsafe.} =
      if not accPtr[].snapshot.isNil: result = accPtr[].snapshot()
      else: result = AccountingSnapshot(capMicroUsd: none(int64))
  )
  result = (some(merged), true)

proc decodeSubgraphResumeCheckpoint(ctx: NodeContext, effSubId: string):
    tuple[cpOpt: Option[Checkpoint], err: Option[RuntimeError]] =
  if ctx.resumeSubgraphCheckpoint.isNone:
    result = (none(Checkpoint), none(RuntimeError))
    return
  let rawNode = ctx.resumeSubgraphCheckpoint.get()
  var cpJson = rawNode
  if not rawNode.isNil and rawNode.kind == JObject and rawNode.hasKey("checkpoint"):
    if rawNode.hasKey("subgraphId") and rawNode["subgraphId"].kind == JString:
      let storedId = rawNode["subgraphId"].getStr().strip()
      if storedId.len > 0 and effSubId.len > 0 and storedId != effSubId:
        result = (none(Checkpoint), some(makeError(ekValidation, "errSubgraphCheckpointMismatch",
          "Stored checkpoint subgraphId '" & storedId & "' does not match '" & effSubId & "'",
          ctx.node.id, ctx.step)))
        return
    cpJson = rawNode["checkpoint"]
  let dec = checkpointFromJson(cpJson)
  if dec.issue.isSome:
    let iss = dec.issue.get()
    let ek = if iss.clause in ["I2/R9", "V1"]: ekVersion else: ekValidation
    result = (none(Checkpoint), some(makeError(ek, iss.code, iss.message, ctx.node.id, ctx.step)))
    return
  result = (some(dec.checkpoint), none(RuntimeError))

proc collectNodeSlotList(primary: seq[SlotId], cfgNode: JsonNode): seq[SlotId] =
  var res: seq[SlotId] = @[]
  for s in primary:
    if not s.isEmpty() and not (s in res):
      res.add(s)
  if not cfgNode.isNil and cfgNode.kind == JArray:
    for it in cfgNode.items:
      if it.kind == JString and it.getStr().strip().len > 0:
        let sid = SlotId(it.getStr().strip())
        if not (sid in res):
          res.add(sid)
  sort(res)
  result = res

proc executeSubgraphNodeIso*(deps: SubgraphExecDeps, currentDepth: int,
                             nodeEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  ## Exécute un nœud ncSubgraph isolé avec frontière de slots, portée budgétaire et reprise imbriquée (C8, AC8.2, AC8.3).
  let maxDepth = if deps.maxSubgraphDepth > 0: deps.maxSubgraphDepth else: DefaultSubgraphMaxDepth
  if currentDepth >= maxDepth:
    result = NodeOutcome(err: some(makeError(ekContract, "errSubgraphDepthExceeded",
      "Subgraph recursion depth " & $currentDepth & " exceeds limit " & $maxDepth,
      ctx.node.id, ctx.step)))
    return

  var childGraph: GraphDef
  let inlineRes = extractInlineSubgraphJson(ctx.node)
  if inlineRes.err.isSome:
    result = NodeOutcome(err: inlineRes.err)
    return
  var effSubId = getSubNodeStr(ctx.node, "subgraphId").strip()

  if inlineRes.present:
    let decRes = graphFromJson(inlineRes.node)
    if decRes.issue.isSome:
      let iss = decRes.issue.get()
      let ek = if iss.clause in ["I2/R9", "V1"]: ekVersion else: ekValidation
      result = NodeOutcome(err: some(makeError(ek, iss.code, iss.message, ctx.node.id, ctx.step)))
      return
    childGraph = decRes.graph
    if effSubId.len == 0:
      effSubId = if childGraph.id.len > 0: childGraph.id else: $ctx.node.id
  else:
    if effSubId.len == 0:
      result = NodeOutcome(err: some(makeError(ekValidation, "errMissingSubgraphDef",
        "Subgraph node '" & $ctx.node.id & "' missing 'graph', 'subgraph', or 'subgraphId'",
        ctx.node.id, ctx.step)))
      return
    var foundSub = none(GraphDef)
    if not deps.lookupSubgraph.isNil:
      foundSub = deps.lookupSubgraph(effSubId)
    else:
      for i in 0 ..< deps.subgraphs.len:
        if deps.subgraphs[i].id == effSubId:
          foundSub = some(deps.subgraphs[i].graph)
          break
    if foundSub.isNone:
      result = NodeOutcome(err: some(makeError(ekValidation, "errUnknownSubgraph",
        "Unknown subgraphId '" & effSubId & "'", ctx.node.id, ctx.step)))
      return
    childGraph = foundSub.get()

  let valRes = validateGraph(childGraph, deps.strictErrorPaths)
  if not valRes.ok:
    let iss = valRes.issues[0]
    let ek = if iss.clause in ["V1", "I2/R9"]: ekVersion else: ekValidation
    result = NodeOutcome(err: some(makeError(ek, iss.code, iss.message, ctx.node.id, ctx.step)))
    return

  let budgetOpts = parseSubgraphBudgetOpts(ctx.node, ctx.step)
  if budgetOpts.err.isSome:
    result = NodeOutcome(err: budgetOpts.err)
    return

  let resumeDec = decodeSubgraphResumeCheckpoint(ctx, effSubId)
  if resumeDec.err.isSome:
    result = NodeOutcome(err: resumeDec.err)
    return

  var childInit: seq[tuple[slotId: SlotId, value: JsonNode]] = @[]
  var boundChildSlots: seq[string] = @[]

  let inputMapNode = getSubNodeField(ctx.node, "inputMap")
  if not inputMapNode.isNil:
    if inputMapNode.kind != JObject:
      result = NodeOutcome(err: some(makeError(ekValidation, "errInvalidSubgraphInputMap",
        "inputMap must be a JSON object", ctx.node.id, ctx.step)))
      return
    var keys: seq[string] = @[]
    for k in inputMapNode.keys:
      keys.add(k)
    sort(keys)
    for childSlotStr in keys:
      if inputMapNode[childSlotStr].kind != JString:
        result = NodeOutcome(err: some(makeError(ekValidation, "errInvalidSubgraphInputMap",
          "inputMap values must be slot name strings", ctx.node.id, ctx.step)))
        return
      let parentSlotId = SlotId(inputMapNode[childSlotStr].getStr())
      let vOpt = ctx.stateSnapshot.getSlot(parentSlotId)
      if vOpt.isSome:
        childInit.add((slotId: SlotId(childSlotStr), value: cloneJson(vOpt.get())))
        boundChildSlots.add(childSlotStr)

  let sortedReads = collectNodeSlotList(ctx.node.reads, getSubNodeField(ctx.node, "reads"))
  for r in sortedReads:
    if not ($r in boundChildSlots) and childGraph.findSlot(r).isSome:
      let vOpt = ctx.stateSnapshot.getSlot(r)
      if vOpt.isSome:
        childInit.add((slotId: r, value: cloneJson(vOpt.get())))
        boundChildSlots.add($r)

  if not ("prompt" in boundChildSlots) and childGraph.findSlot(SlotId("prompt")).isSome:
    let pOpt = ctx.stateSnapshot.getSlot(SlotId("prompt"))
    if pOpt.isSome:
      childInit.add((slotId: SlotId("prompt"), value: cloneJson(pOpt.get())))

  let childReg = if not deps.buildChildRegistry.isNil: deps.buildChildRegistry(currentDepth + 1, childGraph)
                 else: @[]
  let childRouterOpt = if not deps.acquireRouter.isNil: deps.acquireRouter()
                       else: none(ChannelRouter)

  var childRngSeed = 0x12345678'u64
  if not ctx.rng.nextInt.isNil:
    let hi = uint64(ctx.rng.nextInt(0x3FFFFFFF))
    let lo = uint64(ctx.rng.nextInt(0x3FFFFFFF))
    childRngSeed = mixSubSeed64((hi shl 30) xor lo)

  var childEventSink = EventSink()
  if not ctx.emitStream.isNil:
    let emitPtr = unsafeAddr ctx.emitStream
    childEventSink = EventSink(
      emitStream: proc(ev: StreamEvent): Option[RuntimeError] {.gcsafe.} =
        var fwd = ev
        fwd.seq = 0'i64
        fwd.timestampMs = 0'i64
        result = emitPtr[](fwd)
    )

  let accCfg = buildSubgraphAccounting(ctx, budgetOpts.allowOverrun, budgetOpts.hasMaxEur, budgetOpts.maxMicroUsd)
  let childRunId = RunId($ctx.runId & "/" & $ctx.node.id)
  let nestedScope = AccountingScope(runId: childRunId, subgraphId: some(effSubId))
  let estFn =
    if accCfg.sinkOpt.isSome: makeRoleEstimateMicroUsd(deps.roles, deps.defaultModel)
    else: nil

  let childCfg = RunConfig(
    runId: childRunId,
    rng: makeSubChildRng(childRngSeed),
    clock: defaultClock(),
    eventSink: childEventSink,
    executor: sequentialExecutor(),
    channelRouter: childRouterOpt,
    initialValues: childInit,
    resumeFrom: resumeDec.cpOpt,
    strictErrorPaths: deps.strictErrorPaths,
    accountingSink: accCfg.sinkOpt,
    accountingScope: some(nestedScope),
    skipAccountingWrap: accCfg.skipWrap,
    estimateMicroUsd: estFn,
    interruptAt: ctx.interruptAt,
    injectFault: ctx.injectFault
  )
  let childRes = runGraph(childGraph, childReg, childCfg)

  var forwardedInfo: seq[InfoEvent] = @[]
  for ev in childRes.trace.infoEvents:
    var fwd = ev
    fwd.seq = 0'i64
    fwd.timestampMs = 0'i64
    fwd.meta = cloneJson(ev.meta)
    forwardedInfo.add(fwd)

  let ckptPayload =
    if childRes.lastCheckpoint.isSome:
      some(canonicalJson(%*{
        "checkpoint": checkpointToJson(childRes.lastCheckpoint.get()),
        "subgraphId": effSubId
      }))
    else:
      none(JsonNode)

  if childRes.status == rsRunning and childRes.error.isNone:
    result = NodeOutcome(
      deltas: @[],
      outbound: @[],
      info: forwardedInfo,
      err: none(RuntimeError),
      subgraphCheckpoint: ckptPayload,
      subgraphInterrupted: true
    )
    return

  if childRes.status != rsCompleted or childRes.error.isSome:
    let cErr = if childRes.error.isSome: childRes.error.get()
               else: makeError(ekNode, "errSubgraphFailed", "Subgraph failed", ctx.node.id, ctx.step)
    result = NodeOutcome(
      deltas: @[],
      outbound: @[],
      info: forwardedInfo,
      err: some(makeError(
        cErr.kind,
        cErr.code,
        cErr.message,
        ctx.node.id,
        ctx.step,
        cErr.recoverable,
        canonicalJson(%*{"childNodeId": $cErr.nodeId, "childError": runtimeErrorToJson(cErr)})
      )),
      subgraphCheckpoint: ckptPayload,
      subgraphInterrupted: false
    )
    return

  var deltas: seq[Delta] = @[]
  var deltaSeq = 0
  var writtenParentSlots: seq[string] = @[]

  let outputMapNode = getSubNodeField(ctx.node, "outputMap")
  if not outputMapNode.isNil:
    if outputMapNode.kind != JObject:
      result = NodeOutcome(
        info: forwardedInfo,
        err: some(makeError(ekValidation, "errInvalidSubgraphOutputMap",
          "outputMap must be a JSON object", ctx.node.id, ctx.step))
      )
      return
    var keys: seq[string] = @[]
    for k in outputMapNode.keys:
      keys.add(k)
    sort(keys)
    for parentSlotStr in keys:
      if outputMapNode[parentSlotStr].kind != JString:
        result = NodeOutcome(
          info: forwardedInfo,
          err: some(makeError(ekValidation, "errInvalidSubgraphOutputMap",
            "outputMap values must be slot name strings", ctx.node.id, ctx.step))
        )
        return
      let childSlotId = SlotId(outputMapNode[parentSlotStr].getStr())
      let vOpt = childRes.finalState.getSlot(childSlotId)
      if vOpt.isSome:
        deltas.add(Delta(
          sourceNode: ctx.node.id,
          seqInNode: deltaSeq,
          slotId: SlotId(parentSlotStr),
          op: doSet,
          value: cloneJson(vOpt.get()),
          step: ctx.step,
          reason: "subgraph_output"
        ))
        deltaSeq = deltaSeq + 1
        writtenParentSlots.add(parentSlotStr)

  let sortedWrites = collectNodeSlotList(ctx.node.writes, getSubNodeField(ctx.node, "writes"))
  for w in sortedWrites:
    if not ($w in writtenParentSlots):
      let vOpt = childRes.finalState.getSlot(w)
      if vOpt.isSome:
        deltas.add(Delta(
          sourceNode: ctx.node.id,
          seqInNode: deltaSeq,
          slotId: w,
          op: doSet,
          value: cloneJson(vOpt.get()),
          step: ctx.step,
          reason: "subgraph_output"
        ))
        deltaSeq = deltaSeq + 1
        writtenParentSlots.add($w)

  var outPayload = newJObject()
  for d in deltas:
    outPayload[$d.slotId] = cloneJson(d.value)
  let outEnvs = buildSubOutbound(
    ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, canonicalJson(outPayload)
  )
  result = NodeOutcome(
    deltas: deltas,
    outbound: outEnvs,
    info: forwardedInfo,
    err: none(RuntimeError),
    subgraphCheckpoint: none(JsonNode),
    subgraphInterrupted: false
  )
