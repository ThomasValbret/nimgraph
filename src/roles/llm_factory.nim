## Fabrique sans état pour les nœuds ncLlm : résolution de rôle, comptabilité et contrats (C11.2, I8, R31, SPEC 5.4).
import std/[json, options, algorithm, strutils, locks]
import ../core/[ids, types, state, runtime]
import ../llm/types as llmTypes
from ../llm/budget import eurToMicroUsd
import ./[contract_checks, accounting_bridge, factory_isolation, factory_common]

proc executeLlmNode*(depsPtr: ptr RoleDepsBoxObj, nodeEdges: seq[EdgeDef], ctx: NodeContext): NodeOutcome {.gcsafe.} =
  ## Exécute un nœud ncLlm sans état inter-tours et valide son outputContract (I8, R31, C1.4, C5).
  let roleId = ctx.node.roleId.strip()
  var roleIdx = -1
  if roleId.len > 0:
    roleIdx = findRoleIdx(depsPtr[].roles, roleId)
    if roleIdx < 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errUnknownRole",
          "Unknown roleId '" & roleId & "' on node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
      )
      return

  if depsPtr[].llmClient.generate.isNil:
    result = NodeOutcome(
      err: some(makeError(ekContract, "errMissingLlmClient",
        "LlmClient.generate is nil for node '" & $ctx.node.id & "'", ctx.node.id, ctx.step))
    )
    return

  let iid = resolveInterlocutor(ctx.node, depsPtr[].roles, roleIdx)
  let rawRoleModel = if roleIdx >= 0 and depsPtr[].roles[roleIdx].model.len > 0: depsPtr[].roles[roleIdx].model
                     else: getConfigStr(ctx.node, "model", depsPtr[].llmClient.model)
  # Évite d'envoyer le modèle fictif "mock-model" vers un fournisseur LLM live (Gemini, OpenAI-compat, etc.)
  let roleModel = if depsPtr[].llmClient.kind notin {lpMock, lpReplay} and
                     rawRoleModel == "mock-model" and depsPtr[].llmClient.model.len > 0:
                    depsPtr[].llmClient.model
                  else:
                    rawRoleModel
  let sysPrompt = if roleIdx >= 0: depsPtr[].roles[roleIdx].systemPrompt
                  else: getConfigStr(ctx.node, "systemPrompt")
  let tempOpt = if roleIdx >= 0 and depsPtr[].roles[roleIdx].temperature >= 0.0: some(depsPtr[].roles[roleIdx].temperature)
                else: none(float)
  let maxTokOpt = if roleIdx >= 0 and depsPtr[].roles[roleIdx].maxTokens > 0: some(depsPtr[].roles[roleIdx].maxTokens)
                  else: none(int)

  var toolSpecsSer: seq[tuple[name, description, schemaJson: string]] = @[]
  if roleIdx >= 0 and depsPtr[].roles[roleIdx].allowedTools.len > 0:
    acquire(depsPtr[].toolLock.lock)
    try:
      if not depsPtr[].toolProvider.listTools.isNil:
        var available = depsPtr[].toolProvider.listTools()
        try:
          for spec in available:
            if spec.name in depsPtr[].roles[roleIdx].allowedTools:
              let sJson = if spec.inputSchema.isNil: "{}" else: toCanonicalJsonString(spec.inputSchema)
              toolSpecsSer.add((name: spec.name, description: spec.description, schemaJson: sJson))
        finally:
          available = @[]
    finally:
      release(depsPtr[].toolLock.lock)

  var reqTools: seq[LlmToolSpec] = @[]
  for ts in toolSpecsSer:
    var schemaNode: JsonNode
    try:
      schemaNode = parseJson(ts.schemaJson)
    except CatchableError:
      schemaNode = newJObject()
    reqTools.add(LlmToolSpec(
      name: ts.name,
      description: ts.description,
      parameters: canonicalJson(schemaNode)
    ))
  sort(reqTools, proc(a, b: LlmToolSpec): int = cmp(a.name, b.name))

  let tmpl = getConfigStr(ctx.node, "promptTemplate")
  let promptText = renderPromptTemplate(tmpl, ctx)
  let timeoutMs = getConfigInt(ctx.node, "timeoutMs", 60000)

  let baseReq = LlmRequest(
    model: roleModel,
    systemPrompt: sysPrompt,
    messages: @[LlmMessage(role: lrUser, content: promptText)],
    tools: reqTools,
    temperature: tempOpt,
    maxTokens: maxTokOpt,
    timeoutMs: timeoutMs,
    responseSchema: newJNull(),
    meta: canonicalJson(%*{"nodeId": $ctx.node.id, "roleId": roleId})
  )
  var req = buildLlmAccountingRequest(ctx, baseReq)

  if depsPtr[].llmClient.kind == lpReplay and ctx.preReservedMicroUsd == 0'i64 and
     not ctx.accounting.reserve.isNil:
    let rRes = reserveForLlmContext(ctx, req, roleModel)
    if not rRes.ok:
      result = NodeOutcome(err: rRes.err)
      return

  let portMarkedUnknown = new(bool)
  portMarkedUnknown[] = false
  if req.accountingPort.isSome:
    var wrappedPort = req.accountingPort.get()
    let origMarkUnknown = wrappedPort.markUnknown
    if not origMarkUnknown.isNil:
      wrappedPort.markUnknown = proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
        portMarkedUnknown[] = true
        result = origMarkUnknown(id, subgraphId)
      req.accountingPort = some(wrappedPort)

  var llmCallRaised = false
  var llmCallErrMsg = ""
  var llmOkFlag = false
  var errKind = lekProvider
  var errCode = "errLlmFailed"
  var errMsg = "LLM call failed without error details"
  var errHttpStatus = 0
  var errMeta = newJNull()
  var respContent = ""
  var respModel = ""
  var respFinishReason = ""
  var respUsage = LlmUsage()
  var respToolCalls: seq[tuple[id, name, argsJson: string]] = @[]

  # C5/AC5.1 : Mock/Replay partagent des JsonNode en mémoire sans deep-copy ; verrou local pour lpMock/lpReplay (R11)
  let useMockReplayLock = depsPtr[].llmClient.kind in {lpMock, lpReplay}
  if useMockReplayLock:
    acquire(depsPtr[].llmLock.lock)
  var llmRes: LlmResult
  try:
    try:
      llmRes = depsPtr[].llmClient.generate(req)
      llmOkFlag = llmRes.ok
      if not llmRes.ok:
        if llmRes.error.isSome:
          let lErr = llmRes.error.get()
          errKind = lErr.kind
          errCode = lErr.code
          errMsg = lErr.message
          errHttpStatus = lErr.httpStatus
          errMeta = if lErr.meta.isNil: newJNull() else: cloneJson(lErr.meta)
      else:
        respContent = llmRes.response.content
        respModel = llmRes.response.model
        respFinishReason = llmRes.response.finishReason
        respUsage = llmRes.response.usage
        for tc in llmRes.response.toolCalls:
          let aJson = if tc.arguments.isNil: "{}" else: toCanonicalJsonString(tc.arguments)
          respToolCalls.add((id: tc.id, name: tc.name, argsJson: aJson))
    except CatchableError as e:
      llmCallRaised = true
      llmCallErrMsg = e.msg
  finally:
    llmRes = LlmResult()
    if useMockReplayLock:
      release(depsPtr[].llmLock.lock)

  if llmCallRaised:
    var callErr = makeError(ekNode, "errLlmCallException", llmCallErrMsg, ctx.node.id, ctx.step)
    if not ctx.accounting.releaseBeforeSend.isNil:
      let relErr = releaseBeforeSendForLlmContext(ctx, 0)
      if relErr.isSome and relErr.get().kind == ekChannel:
        callErr = relErr.get()
    result = NodeOutcome(err: some(callErr))
    return

  let attKeyJson = if not ctx.activationId.nodeId.isEmpty(): activationIdToJson(ctx.activationId)
                   else: newJNull()
  if not llmOkFlag:
    let isUnknownEffect = (errKind == lekTimeout) or portMarkedUnknown[]
    var metaObj = %*{
      "attemptId": attKeyJson,
      "httpStatus": errHttpStatus,
      "llmErrorKind": $errKind,
      "model": roleModel,
      "roleId": roleId,
      "status": (if isUnknownEffect: "unknown" else: "failed")
    }
    if not errMeta.isNil and errMeta.kind == JObject:
      for k, v in errMeta.pairs:
        if not metaObj.hasKey(k):
          metaObj[k] = cloneJson(v)
    elif not errMeta.isNil and errMeta.kind != JNull:
      metaObj["llmMeta"] = cloneJson(errMeta)
    let rErr = makeError(
      mapLlmErrorKind(errKind, errCode, errMeta),
      errCode,
      errMsg,
      ctx.node.id,
      ctx.step,
      meta = canonicalJson(metaObj)
    )
    if rErr.kind == ekChannel:
      result = NodeOutcome(err: some(rErr))
    elif isUnknownEffect:
      if not portMarkedUnknown[] and not ctx.accounting.markUnknown.isNil:
        let mkErr = markUnknownForLlmContext(ctx, 0)
        if mkErr.isSome and mkErr.get().kind == ekChannel:
          result = NodeOutcome(err: mkErr)
          return
      result = NodeOutcome(
        err: some(rErr),
        unknownEffects: @[buildUnknownEffectOutcome(ctx, 0'i64, "llm", rErr)]
      )
    else:
      if depsPtr[].llmClient.kind == lpReplay and not ctx.accounting.releaseBeforeSend.isNil:
        let relErr = releaseBeforeSendForLlmContext(ctx, 0)
        if relErr.isSome and relErr.get().kind == ekChannel:
          result = NodeOutcome(err: relErr)
          return
      result = NodeOutcome(err: some(rErr))
    return

  if depsPtr[].llmClient.kind == lpReplay and not ctx.accounting.settle.isNil:
    let actConv = eurToMicroUsd(max(0.0, respUsage.estimatedCostEur))
    let actMicro = if actConv.ok: actConv.microUsd else: 0'i64
    let sErr = settleForLlmContext(ctx, 0, actMicro, canonicalJson(%*{
      "actualMicroUsd": actMicro,
      "inputTokens": respUsage.inputTokens,
      "outputTokens": respUsage.outputTokens,
      "totalTokens": respUsage.totalTokens,
      "estimatedCostEur": respUsage.estimatedCostEur
    }))
    if sErr.isSome:
      result = NodeOutcome(err: sErr)
      return

  let roleName = if roleIdx >= 0 and depsPtr[].roles[roleIdx].name.len > 0: depsPtr[].roles[roleIdx].name
                 elif roleId.len > 0: roleId
                 else: $iid
  let color = if roleIdx >= 0: depsPtr[].roles[roleIdx].color else: ""

  var effectiveContent = respContent
  if effectiveContent.strip().len == 0 and respToolCalls.len > 0:
    var tcSummaries: seq[string] = @[]
    for tc in respToolCalls:
      tcSummaries.add(tc.name & "(" & tc.argsJson & ")")
    effectiveContent = "[tool_call] " & tcSummaries.join(", ")

  let utteranceEv = InfoEvent(
    nodeId: ctx.node.id,
    interlocutorId: iid,
    kind: "utterance",
    text: effectiveContent,
    meta: canonicalJson(%*{
      "color": color,
      "estimatedCostEur": respUsage.estimatedCostEur,
      "finishReason": respFinishReason,
      "inputTokens": respUsage.inputTokens,
      "model": respModel,
      "outputTokens": respUsage.outputTokens,
      "roleId": roleId,
      "roleName": roleName,
      "totalTokens": respUsage.totalTokens
    })
  )
  let usageEv = InfoEvent(
    nodeId: ctx.node.id,
    interlocutorId: iid,
    kind: "usage",
    text: "tokens=" & $respUsage.totalTokens,
    meta: canonicalJson(%*{
      "attemptId": attKeyJson,
      "estimatedCostEur": respUsage.estimatedCostEur,
      "inputTokens": respUsage.inputTokens,
      "model": respModel,
      "outputTokens": respUsage.outputTokens,
      "roleId": roleId,
      "status": "ok",
      "totalTokens": respUsage.totalTokens,
      "usage": {
        "estimatedCostEur": respUsage.estimatedCostEur,
        "inputTokens": respUsage.inputTokens,
        "outputTokens": respUsage.outputTokens,
        "totalTokens": respUsage.totalTokens
      }
    })
  )

  var deltas: seq[Delta] = @[]
  var deltaSeq = 0
  let outSlot = resolveOutputSlot(ctx.node)
  if outSlot.len > 0:
    deltas.add(Delta(
      sourceNode: ctx.node.id,
      seqInNode: deltaSeq,
      slotId: SlotId(outSlot),
      op: doSet,
      value: %effectiveContent,
      step: ctx.step,
      reason: "llm_output"
    ))
    deltaSeq = deltaSeq + 1

  var iterSlot = getConfigStr(ctx.node, "iterationSlot").strip()
  var approvedSlot = getConfigStr(ctx.node, "approvedSlot").strip()
  let maxIter = getConfigInt(ctx.node, "maxIterations", 0)
  let approveOn = getConfigInt(ctx.node, "approveOnIteration", maxIter)

  if maxIter > 0:
    if iterSlot.len == 0 and hasDeclaredSlot(ctx.stateSnapshot, SlotId("iteration")):
      iterSlot = "iteration"
    if approvedSlot.len == 0 and hasDeclaredSlot(ctx.stateSnapshot, SlotId("approved")):
      approvedSlot = "approved"

  var isApproved = true
  if iterSlot.len > 0:
    if approvedSlot.len > 0 and approveOn <= 0:
      result = NodeOutcome(
        err: some(makeError(ekValidation, "errInvalidLoopConfig",
          "Loop node '" & $ctx.node.id & "' with iterationSlot/approvedSlot requires maxIterations > 0 or approveOnIteration > 0",
          ctx.node.id, ctx.step))
      )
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
      reason: "loop_iteration"
    ))
    deltaSeq = deltaSeq + 1
    isApproved = (approveOn > 0 and nextIter >= approveOn)
    if approvedSlot.len > 0:
      deltas.add(Delta(
        sourceNode: ctx.node.id,
        seqInNode: deltaSeq,
        slotId: SlotId(approvedSlot),
        op: doSet,
        value: %isApproved,
        step: ctx.step,
        reason: "loop_approved"
      ))
      deltaSeq = deltaSeq + 1

  var hasLoopMeta = false
  for e in nodeEdges:
    if e.kind != mkError and not e.isErrorEdge and not e.meta.isNil and e.meta.kind == JObject:
      if e.meta.hasKey("loopBack") or e.meta.hasKey("onApproved"):
        hasLoopMeta = true
        break

  var selectedEdges: seq[EdgeDef] = @[]
  if hasLoopMeta and maxIter > 0:
    for e in nodeEdges:
      if e.kind == mkError or e.isErrorEdge:
        continue
      let isLoopBack = not e.meta.isNil and e.meta.kind == JObject and
                       e.meta.hasKey("loopBack") and e.meta["loopBack"].kind == JBool and
                       e.meta["loopBack"].getBool()
      if (isLoopBack and not isApproved) or (not isLoopBack and isApproved):
        selectedEdges.add(e)
  else:
    selectedEdges = nonErrorEdgesFor(nodeEdges)

  var toolCallsArr = newJArray()
  for tc in respToolCalls:
    var argsNode: JsonNode
    try:
      argsNode = parseJson(tc.argsJson)
    except CatchableError:
      argsNode = newJObject()
    toolCallsArr.add(canonicalJson(%*{
      "arguments": argsNode,
      "id": tc.id,
      "name": tc.name
    }))

  let outPayload = canonicalJson(%*{
    "content": respContent,
    "finishReason": respFinishReason,
    "model": respModel,
    "roleId": roleId,
    "slot": outSlot,
    "toolCalls": toolCallsArr
  })
  let roleContract = if roleIdx >= 0: thawPayloadContract(depsPtr[].roles[roleIdx].outputContractJson)
                     else: none(PayloadContract)
  let outContractErr = validateRoleOutputContract(
    roleContract, ctx.node.payloadContract, outPayload, ctx.node.id, ctx.step, roleId
  )
  if outContractErr.isSome:
    result = NodeOutcome(err: outContractErr)
    return
  let outEnvs = buildNonErrorOutbound(ctx.node.id, ctx.step, iid, selectedEdges, outPayload)

  result = NodeOutcome(
    deltas: deltas,
    outbound: outEnvs,
    info: @[utteranceEv, usageEv],
    err: none(RuntimeError)
  )

proc makeLlmRunner*(deps: RoleRuntimeDeps, edges: seq[EdgeDef]): NodeRunner =
  ## Construit un NodeRunner sans état pour ncLlm (I8, R31, SPEC 5.4).
  let depsBox = newDepsBox(deps)
  let fixedBox = newFixedEdgesBox(edges)
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(nil, addr fixedBox[], ctx.node.id)
      result = executeLlmNode(addr depsBox[], nodeEdges, ctx)
  )

proc makeLlmRunnerWithMap*(depsBox: RoleDepsBox, mapBox: EdgeLookupBox): NodeRunner =
  ## Construit un NodeRunner ncLlm indexé par EdgeLookupBox.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeLlmNode(addr depsBox[], nodeEdges, ctx)
  )

proc makeLlmRunnerWithPtr*(depsPtr: ptr RoleDepsBoxObj, mapBox: EdgeLookupBox): NodeRunner =
  ## Construit un NodeRunner ncLlm utilisant un pointeur RoleDepsBoxObj pour sous-graphes.
  result = NodeRunner(
    run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      let nodeEdges = lookupEdgesFor(addr mapBox[], nil, ctx.node.id)
      result = executeLlmNode(depsPtr, nodeEdges, ctx)
  )
