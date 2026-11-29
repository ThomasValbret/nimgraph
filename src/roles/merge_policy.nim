## Exécution des politiques de jointure fermées pour ncMerge sans import de channels (C7.1-C7.4, BR-3, BR-10, R12, R31).
import std/[json, options, algorithm, strutils]
import ../core/[ids, types, state, joins]
import ./contract_checks

proc getMergeCfgNode(n: NodeDef, key: string): JsonNode =
  if not n.config.isNil and n.config.kind == JObject and n.config.hasKey(key) and n.config[key].kind != JNull:
    result = n.config[key]
  elif not n.meta.isNil and n.meta.kind == JObject and n.meta.hasKey(key) and n.meta[key].kind != JNull:
    result = n.meta[key]
  else:
    result = nil

proc getMergeCfgStr(n: NodeDef, key: string, defaultVal: string = ""): string =
  let node = getMergeCfgNode(n, key)
  if not node.isNil and node.kind == JString:
    result = node.getStr()
  else:
    result = defaultVal

proc getMergeCfgInt(n: NodeDef, key: string, defaultVal: int = 0): int =
  let node = getMergeCfgNode(n, key)
  if not node.isNil and node.kind == JInt:
    result = node.getInt()
  else:
    result = defaultVal

proc resolveMergeOutputSlot(n: NodeDef): string =
  let cfgOut = getMergeCfgStr(n, "outputSlot").strip()
  if cfgOut.len > 0:
    result = cfgOut
  elif n.writes.len > 0:
    result = $n.writes[0]
  else:
    result = ""

proc getMergeSlotType(s: State, slotId: SlotId): Option[SlotType] =
  for d in s.declaredSlots():
    if d.id == slotId:
      result = some(d.slotType)
      return
  result = none(SlotType)

proc mergeJsonToText(v: JsonNode): string =
  if v.isNil or v.kind == JNull:
    result = ""
  elif v.kind == JString:
    result = v.getStr()
  elif v.kind == JInt:
    result = $v.getBiggestInt()
  elif v.kind == JFloat:
    result = $v.getFloat()
  elif v.kind == JBool:
    result = $v.getBool()
  else:
    result = toCanonicalJsonString(v)

proc sortEnvelopesCanon(inbox: seq[Envelope]): seq[Envelope] =
  var res = inbox
  sort(res, proc(a, b: Envelope): int =
    result = cmp(a.fromNode, b.fromNode)
    if result == 0:
      result = cmp(a.id, b.id)
  )
  result = res

proc buildMergeOutbound(fromNode: NodeId, step: int, interlocutor: InterlocutorId,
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

proc extractInboxError(env: Envelope, defaultCode, defaultMsg: string,
                       nid: NodeId, step: int): RuntimeError =
  var code = defaultCode
  var msg = defaultMsg
  if not env.payload.isNil and env.payload.kind == JObject:
    if env.payload.hasKey("code") and env.payload["code"].kind == JString and
       env.payload["code"].getStr().strip().len > 0:
      code = env.payload["code"].getStr()
    if env.payload.hasKey("message") and env.payload["message"].kind == JString and
       env.payload["message"].getStr().strip().len > 0:
      msg = env.payload["message"].getStr()
  let metaNode = if env.payload.isNil: newJNull() else: canonicalJson(env.payload)
  result = makeError(ekNode, code, msg, nid, step, meta = metaNode)

proc appendLoopDeltas(ctx: NodeContext, iterSlot, approvedSlot: string,
                      approveOn: int, deltas: var seq[Delta],
                      deltaSeq: var int): Option[RuntimeError] =
  if iterSlot.len == 0:
    result = none(RuntimeError)
    return
  if approvedSlot.len > 0 and approveOn <= 0:
    result = some(makeError(ekValidation, "errInvalidLoopConfig",
      "Merge node '" & $ctx.node.id & "' with iterationSlot/approvedSlot requires maxIterations > 0 or approveOnIteration > 0",
      ctx.node.id, ctx.step))
    return
  var curIter = 0
  let iterOpt = ctx.stateSnapshot.getSlot(SlotId(iterSlot))
  if iterOpt.isSome and iterOpt.get().kind == JInt:
    curIter = iterOpt.get().getInt()
  let nextIter = curIter + 1
  deltas.add(Delta(
    sourceNode: ctx.node.id,
    seqInNode: deltaSeq,
    slotId: SlotId(iterSlot),
    op: doSet,
    value: %nextIter,
    step: ctx.step,
    reason: "merge_iteration"
  ))
  deltaSeq = deltaSeq + 1
  if approvedSlot.len > 0:
    let isApproved = (approveOn > 0 and nextIter >= approveOn)
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: deltaSeq,
      slotId: SlotId(approvedSlot),
      op: doSet,
      value: %isApproved,
      step: ctx.step,
      reason: "merge_approved"
    ))
    deltaSeq = deltaSeq + 1
  result = none(RuntimeError)

proc executeMergeNodeWithPolicy*(nodeEdges, inEdges: seq[EdgeDef],
                                 ctx: NodeContext): NodeOutcome {.gcsafe.} =
  ## Exécute un nœud ncMerge selon JoinPolicy (all_required, quorum, first_success) et mergeMode (C7.1-C7.4).
  let joinRes = parseNodeJoinConfig(ctx.node)
  if joinRes.err.isSome:
    result = NodeOutcome(err: joinRes.err)
    return
  let joinCfg = joinRes.cfg

  let inboxSorted = sortEnvelopesCanon(ctx.inbox)
  var okEnvs: seq[Envelope] = @[]
  var errEnvs: seq[Envelope] = @[]
  for env in inboxSorted:
    if env.kind == mkError:
      errEnvs.add(env)
    else:
      okEnvs.add(env)

  if joinCfg.policy == jpAllRequired and errEnvs.len > 0:
    let fErr = extractInboxError(
      errEnvs[0], "errJoinAllRequiredFailed",
      "Required branch failed on '" & $ctx.node.id & "'", ctx.node.id, ctx.step
    )
    result = NodeOutcome(err: some(fErr))
    return

  let inErr = validateInboxContracts(inEdges, okEnvs, ctx.node.id, ctx.step)
  if inErr.isSome:
    result = NodeOutcome(err: inErr)
    return

  if joinCfg.policy == jpQuorum:
    if okEnvs.len < joinCfg.quorum:
      if errEnvs.len > 0 or inboxSorted.len > 0 or ctx.node.reads.len == 0:
        result = NodeOutcome(err: some(makeError(ekNode, "errJoinQuorumUnreachable",
          "quorum(" & $joinCfg.quorum & ") unreachable on '" & $ctx.node.id & "'",
          ctx.node.id, ctx.step)))
        return
      var nonNullReads = 0
      for r in ctx.node.reads:
        let vOpt = ctx.stateSnapshot.getSlot(r)
        if vOpt.isSome and not vOpt.get().isNil and vOpt.get().kind != JNull:
          nonNullReads = nonNullReads + 1
      if nonNullReads < joinCfg.quorum:
        result = NodeOutcome(err: some(makeError(ekNode, "errJoinQuorumUnreachable",
          "quorum(" & $joinCfg.quorum & ") unreachable on '" & $ctx.node.id & "'",
          ctx.node.id, ctx.step)))
        return
  elif joinCfg.policy == jpFirstSuccess:
    if okEnvs.len == 0:
      if errEnvs.len > 0 or ctx.node.reads.len == 0:
        result = NodeOutcome(err: some(makeError(ekNode, "errJoinAllBranchesFailed",
          "All branches failed on '" & $ctx.node.id & "'", ctx.node.id, ctx.step)))
        return
      var nonNullReads = 0
      for r in ctx.node.reads:
        let vOpt = ctx.stateSnapshot.getSlot(r)
        if vOpt.isSome and not vOpt.get().isNil and vOpt.get().kind != JNull:
          nonNullReads = nonNullReads + 1
      if nonNullReads == 0:
        result = NodeOutcome(err: some(makeError(ekNode, "errJoinAllBranchesFailed",
          "All branches failed on '" & $ctx.node.id & "'", ctx.node.id, ctx.step)))
        return

  let mergeModeNode = getMergeCfgNode(ctx.node, "mergeMode")
  var mergeMode = "object"
  if not mergeModeNode.isNil:
    if mergeModeNode.kind != JString:
      result = NodeOutcome(err: some(makeError(ekValidation, "errInvalidMergeMode",
        "mergeMode must be a string on node '" & $ctx.node.id & "'", ctx.node.id, ctx.step)))
      return
    mergeMode = mergeModeNode.getStr().strip()

  let outSlot = resolveMergeOutputSlot(ctx.node)
  let iterSlot = getMergeCfgStr(ctx.node, "iterationSlot").strip()
  let approvedSlot = getMergeCfgStr(ctx.node, "approvedSlot").strip()
  let maxIter = getMergeCfgInt(ctx.node, "maxIterations", 0)
  let approveOn = getMergeCfgInt(ctx.node, "approveOnIteration", maxIter)

  var deltas: seq[Delta] = @[]
  var deltaSeq = 0

  if mergeMode == "passthrough":
    let loopErr = appendLoopDeltas(ctx, iterSlot, approvedSlot, approveOn, deltas, deltaSeq)
    if loopErr.isSome:
      result = NodeOutcome(err: loopErr)
      return
    let fwdPayload = if okEnvs.len > 0: cloneJson(okEnvs[0].payload) else: newJObject()
    let outEnvs = buildMergeOutbound(ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, fwdPayload)
    result = NodeOutcome(deltas: deltas, outbound: outEnvs)
    return

  if not (mergeMode in ["object", "", "array", "concat"]):
    result = NodeOutcome(err: some(makeError(ekValidation, "errInvalidMergeMode",
      "Unknown mergeMode '" & mergeMode & "' on node '" & $ctx.node.id & "'", ctx.node.id, ctx.step)))
    return

  var sourceSlots: seq[SlotId] = @[]
  if ctx.node.reads.len > 0:
    for r in ctx.node.reads:
      let rStr = $r
      if rStr != outSlot and rStr != iterSlot and rStr != approvedSlot:
        sourceSlots.add(r)
    sort(sourceSlots)
  else:
    let srcCfg = getMergeCfgNode(ctx.node, "sourceSlots")
    if not srcCfg.isNil and srcCfg.kind == JArray:
      for item in srcCfg.items:
        if item.kind == JString and item.getStr().strip().len > 0:
          sourceSlots.add(SlotId(item.getStr().strip()))
      sort(sourceSlots)
    elif joinCfg.policy == jpAllRequired:
      for sk in ctx.stateSnapshot.slotKeys():
        let sStr = $sk
        if sStr != outSlot and sStr != "prompt" and sStr != iterSlot and
           sStr != approvedSlot and not sStr.startsWith("__"):
          sourceSlots.add(sk)
      sort(sourceSlots)

  let skipNullSlots = (joinCfg.policy != jpAllRequired) and (okEnvs.len > 0)
  var mergedNode: JsonNode
  case mergeMode
  of "array":
    var arr = newJArray()
    for sk in sourceSlots:
      let vOpt = ctx.stateSnapshot.getSlot(sk)
      if vOpt.isSome and (not skipNullSlots or (not vOpt.get().isNil and vOpt.get().kind != JNull)):
        arr.add(canonicalJson(vOpt.get()))
    if arr.len == 0:
      for env in okEnvs:
        arr.add(canonicalJson(env.payload))
    mergedNode = arr
  of "concat":
    var parts: seq[string] = @[]
    for sk in sourceSlots:
      let vOpt = ctx.stateSnapshot.getSlot(sk)
      if vOpt.isSome and (not skipNullSlots or (not vOpt.get().isNil and vOpt.get().kind != JNull)):
        let txt = mergeJsonToText(vOpt.get())
        if txt.len > 0:
          parts.add(txt)
    if parts.len == 0:
      for env in okEnvs:
        let txt = mergeJsonToText(env.payload)
        if txt.len > 0:
          parts.add(txt)
    mergedNode = newJString(parts.join("\n"))
  of "object", "":
    var obj = newJObject()
    for sk in sourceSlots:
      let vOpt = ctx.stateSnapshot.getSlot(sk)
      if vOpt.isSome and (not skipNullSlots or (not vOpt.get().isNil and vOpt.get().kind != JNull)):
        obj[$sk] = canonicalJson(vOpt.get())
    if obj.len == 0:
      for idx, env in okEnvs:
        let k = if obj.hasKey($env.fromNode): $env.fromNode & "_" & $idx else: $env.fromNode
        obj[k] = canonicalJson(env.payload)
    mergedNode = canonicalJson(obj)
  else:
    result = NodeOutcome(err: some(makeError(ekValidation, "errInvalidMergeMode",
      "Unknown mergeMode '" & mergeMode & "' on node '" & $ctx.node.id & "'", ctx.node.id, ctx.step)))
    return

  if outSlot.len > 0:
    let explicitStrNode = getMergeCfgNode(ctx.node, "asJsonString")
    let declType = getMergeSlotType(ctx.stateSnapshot, SlotId(outSlot))
    let storedVal =
      if mergeMode == "concat":
        mergedNode
      elif not explicitStrNode.isNil and explicitStrNode.kind == JBool:
        if explicitStrNode.getBool(): newJString(toCanonicalJsonString(mergedNode))
        else: mergedNode
      elif declType == some(stJsonObject) or declType == some(stJsonArray):
        mergedNode
      else:
        newJString(toCanonicalJsonString(mergedNode))
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: deltaSeq,
      slotId: SlotId(outSlot),
      op: doSet,
      value: storedVal,
      step: ctx.step,
      reason: "merge_output"
    ))
    deltaSeq = deltaSeq + 1

  let loopErr = appendLoopDeltas(ctx, iterSlot, approvedSlot, approveOn, deltas, deltaSeq)
  if loopErr.isSome:
    result = NodeOutcome(err: loopErr)
    return

  let outPayload = canonicalJson(%*{
    "merged": mergedNode,
    "slot": outSlot
  })
  let outEnvs = buildMergeOutbound(ctx.node.id, ctx.step, ctx.node.interlocutorId, nodeEdges, outPayload)
  result = NodeOutcome(deltas: deltas, outbound: outEnvs)
