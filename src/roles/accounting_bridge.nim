## Pont entre AccountingSink (core) et LlmAccountingPort (llm) sans dépendance inverse (C5, BR-3, BR-10, SI-15).
import std/[json, options, strutils]
import ../core/[ids, types, state, accounting]
import ../llm/types as llmTypes
import ../llm/budget

proc runtimeErrorToLlmError*(err: RuntimeError): LlmError =
  ## Convertit un RuntimeError du noyau en LlmError sans perte de code ni de méta (C5, D6).
  let kind = case err.kind
    of ekBudget: lekBudget
    of ekTimeout: lekTimeout
    of ekVersion: lekVersion
    of ekValidation, ekContract: lekInvalidRequest
    else: lekProvider
  var metaNode = if err.meta.isNil or err.meta.kind == JNull: newJObject() else: cloneJson(err.meta)
  if err.kind == ekChannel and metaNode.kind == JObject and not metaNode.hasKey("runtimeErrorKind"):
    metaNode["runtimeErrorKind"] = %($err.kind)
  result = makeLlmError(kind, err.code, err.message, meta = canonicalJson(metaNode))

proc llmErrorToRuntimeError*(err: LlmError, nodeId: NodeId = NodeId(""), step: int = 0): RuntimeError =
  ## Convertit un LlmError en RuntimeError typé du noyau (C5, D6).
  let isChan = err.code.startsWith("errEventSink") or err.code.startsWith("errNdjson") or
    (not err.meta.isNil and err.meta.kind == JObject and
     err.meta.hasKey("runtimeErrorKind") and err.meta["runtimeErrorKind"].kind == JString and
     err.meta["runtimeErrorKind"].getStr() == $ekChannel)
  let kind = if isChan: ekChannel
             else:
               case err.kind
               of lekBudget: ekBudget
               of lekTimeout: ekTimeout
               of lekVersion: ekVersion
               of lekInvalidRequest: ekContract
               else: ekNode
  var metaNode = %*{
    "httpStatus": err.httpStatus,
    "llmErrorKind": $err.kind,
    "retryable": err.retryable
  }
  if not err.meta.isNil and err.meta.kind == JObject:
    for k, v in err.meta.pairs:
      if not metaNode.hasKey(k):
        metaNode[k] = cloneJson(v)
  elif not err.meta.isNil and err.meta.kind != JNull:
    metaNode["llmMeta"] = cloneJson(err.meta)
  result = makeError(kind, err.code, err.message, nodeId, step, meta = canonicalJson(metaNode))

proc toLlmAttemptKey*(id: AttemptId): LlmAttemptKey =
  ## Convertit un AttemptId du noyau en LlmAttemptKey sans dépendance sur core (BR-10).
  result = LlmAttemptKey(
    runId: $id.runId,
    nodeId: $id.nodeId,
    branch: id.branch,
    attempt: int(id.attempt)
  )

proc toAttemptId*(key: LlmAttemptKey): AttemptId =
  ## Convertit un LlmAttemptKey en AttemptId du noyau.
  let att = if key.attempt >= 0: Natural(key.attempt) else: Natural(0)
  result = AttemptId(
    runId: RunId(key.runId),
    nodeId: NodeId(key.nodeId),
    branch: key.branch,
    attempt: att
  )

proc toAccountingScope*(runId: RunId, subgraphId: string): AccountingScope =
  ## Construit un AccountingScope à partir du runId et d'un éventuel subgraphId (C8.3).
  result = AccountingScope(
    runId: runId,
    subgraphId: if subgraphId.len > 0: some(subgraphId) else: none(string)
  )

proc isEmptySink(sink: AccountingSink): bool =
  result = sink.reserve.isNil and sink.settle.isNil and
           sink.markUnknown.isNil and sink.releaseBeforeSend.isNil

proc toLlmAccountingPort*(sink: AccountingSink): LlmAccountingPort =
  ## Adapte un AccountingSink du noyau en LlmAccountingPort consommé par src/llm (C5.3, BR-10).
  let effectiveSink = if isEmptySink(sink): noopAccountingSink() else: sink
  result = LlmAccountingPort(
    reserve: proc(id: LlmAttemptKey, subgraphId: string, estMicroUsd: int64): Option[LlmError] {.gcsafe.} =
      if effectiveSink.reserve.isNil:
        result = some(makeLlmError(lekInvalidRequest, "errInvalidAccountingSink", "AccountingSink.reserve is nil"))
        return
      let aid = toAttemptId(id)
      let scope = toAccountingScope(aid.runId, subgraphId)
      let errOpt = effectiveSink.reserve(aid, scope, estMicroUsd)
      if errOpt.isSome:
        result = some(runtimeErrorToLlmError(errOpt.get()))
      else:
        result = none(LlmError)
    ,
    settle: proc(id: LlmAttemptKey, subgraphId: string, actualMicroUsd: int64, usageJson: JsonNode): Option[LlmError] {.gcsafe.} =
      if effectiveSink.settle.isNil:
        result = some(makeLlmError(lekInvalidRequest, "errInvalidAccountingSink", "AccountingSink.settle is nil"))
        return
      let aid = toAttemptId(id)
      let scope = toAccountingScope(aid.runId, subgraphId)
      let errOpt = effectiveSink.settle(aid, scope, actualMicroUsd, usageJson)
      if errOpt.isSome:
        result = some(runtimeErrorToLlmError(errOpt.get()))
      else:
        result = none(LlmError)
    ,
    markUnknown: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
      if effectiveSink.markUnknown.isNil:
        result = some(makeLlmError(lekInvalidRequest, "errInvalidAccountingSink", "AccountingSink.markUnknown is nil"))
        return
      let aid = toAttemptId(id)
      let scope = toAccountingScope(aid.runId, subgraphId)
      let errOpt = effectiveSink.markUnknown(aid, scope)
      if errOpt.isSome:
        result = some(runtimeErrorToLlmError(errOpt.get()))
      else:
        result = none(LlmError)
    ,
    releaseBeforeSend: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
      if effectiveSink.releaseBeforeSend.isNil:
        result = some(makeLlmError(lekInvalidRequest, "errInvalidAccountingSink", "AccountingSink.releaseBeforeSend is nil"))
        return
      let aid = toAttemptId(id)
      let scope = toAccountingScope(aid.runId, subgraphId)
      let errOpt = effectiveSink.releaseBeforeSend(aid, scope)
      if errOpt.isSome:
        result = some(runtimeErrorToLlmError(errOpt.get()))
      else:
        result = none(LlmError)
    ,
    snapshotMicroUsd: proc(): LlmAccountingSnapshot {.gcsafe.} =
      if effectiveSink.snapshot.isNil:
        result = (
          capMicroUsd: -1'i64,
          spentMicroUsd: 0'i64,
          reservedMicroUsd: 0'i64,
          unknownMicroUsd: 0'i64,
          settledCount: 0,
          unknownCount: 0,
          releasedCount: 0
        )
      else:
        let snap = effectiveSink.snapshot()
        result = (
          capMicroUsd: if snap.capMicroUsd.isSome: snap.capMicroUsd.get() else: -1'i64,
          spentMicroUsd: snap.spentMicroUsd,
          reservedMicroUsd: snap.reservedMicroUsd,
          unknownMicroUsd: snap.unknownHeldMicroUsd,
          settledCount: snap.settledCount,
          unknownCount: snap.unknownCount,
          releasedCount: snap.releasedCount
        )
  )

proc toAccountingSink*(port: LlmAccountingPort): AccountingSink =
  ## Adapte un LlmAccountingPort en AccountingSink du noyau (C5.1, BR-10).
  let captured = port
  result = AccountingSink(
    reserve: proc(id: AttemptId, scope: AccountingScope, estimateMicroUsd: int64): Option[RuntimeError] {.gcsafe.} =
      if captured.reserve.isNil:
        result = none(RuntimeError)
        return
      let subId = if scope.subgraphId.isSome: scope.subgraphId.get() else: ""
      let errOpt = captured.reserve(toLlmAttemptKey(id), subId, estimateMicroUsd)
      if errOpt.isSome:
        result = some(llmErrorToRuntimeError(errOpt.get(), id.nodeId))
      else:
        result = none(RuntimeError)
    ,
    settle: proc(id: AttemptId, scope: AccountingScope, actualMicroUsd: int64, usage: JsonNode): Option[RuntimeError] {.gcsafe.} =
      if captured.settle.isNil:
        result = none(RuntimeError)
        return
      let subId = if scope.subgraphId.isSome: scope.subgraphId.get() else: ""
      let errOpt = captured.settle(toLlmAttemptKey(id), subId, actualMicroUsd, usage)
      if errOpt.isSome:
        result = some(llmErrorToRuntimeError(errOpt.get(), id.nodeId))
      else:
        result = none(RuntimeError)
    ,
    markUnknown: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
      if captured.markUnknown.isNil:
        result = none(RuntimeError)
        return
      let subId = if scope.subgraphId.isSome: scope.subgraphId.get() else: ""
      let errOpt = captured.markUnknown(toLlmAttemptKey(id), subId)
      if errOpt.isSome:
        result = some(llmErrorToRuntimeError(errOpt.get(), id.nodeId))
      else:
        result = none(RuntimeError)
    ,
    releaseBeforeSend: proc(id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.} =
      if captured.releaseBeforeSend.isNil:
        result = none(RuntimeError)
        return
      let subId = if scope.subgraphId.isSome: scope.subgraphId.get() else: ""
      let errOpt = captured.releaseBeforeSend(toLlmAttemptKey(id), subId)
      if errOpt.isSome:
        result = some(llmErrorToRuntimeError(errOpt.get(), id.nodeId))
      else:
        result = none(RuntimeError)
    ,
    snapshot: proc(): AccountingSnapshot {.gcsafe.} =
      if captured.snapshotMicroUsd.isNil:
        result = AccountingSnapshot(capMicroUsd: none(int64))
      else:
        let s = captured.snapshotMicroUsd()
        result = AccountingSnapshot(
          capMicroUsd: if s.capMicroUsd >= 0'i64: some(s.capMicroUsd) else: none(int64),
          spentMicroUsd: s.spentMicroUsd,
          reservedMicroUsd: s.reservedMicroUsd,
          unknownHeldMicroUsd: s.unknownMicroUsd,
          settledCount: s.settledCount,
          unknownCount: s.unknownCount,
          releasedCount: s.releasedCount
        )
  )

proc estimateLlmRequestMicroUsd*(req: LlmRequest, model: string,
                                 rate: float = DefaultEurToUsdRate): int64 =
  ## Calcule l'estimation pire-cas en micro-USD pour une requête LLM (SI-15, C5.4).
  let effectiveModel = if req.model.len > 0: req.model else: model
  let est = estimateRequestWorstCase(req, pricingForModel(effectiveModel))
  let conv = eurToMicroUsd(est.worstEur, rate)
  if conv.ok:
    result = conv.microUsd
  else:
    result = high(int64)

proc reserveForLlmContext*(ctx: NodeContext, req: LlmRequest,
                           model: string): tuple[ok: bool, reservedMicroUsd: int64, err: Option[RuntimeError]] =
  ## Réserve le budget pire-cas sur ctx.accounting avant appel fournisseur (C5.4).
  if ctx.accounting.reserve.isNil:
    result = (true, 0'i64, none(RuntimeError))
    return
  let estMicro = estimateLlmRequestMicroUsd(req, model)
  let rErr = ctx.accounting.reserve(ctx.activationId, ctx.accountingScope, estMicro)
  if rErr.isSome:
    result = (false, 0'i64, rErr)
  else:
    result = (true, estMicro, none(RuntimeError))

proc settleForLlmContext*(ctx: NodeContext, attemptIdx: int, actualMicroUsd: int64,
                          usageJson: JsonNode): Option[RuntimeError] =
  ## Règle une tentative LLM réussie sur ctx.accounting (C5.4).
  if ctx.accounting.settle.isNil:
    result = none(RuntimeError)
    return
  let aid = AttemptId(
    runId: ctx.activationId.runId,
    nodeId: ctx.activationId.nodeId,
    branch: ctx.activationId.branch,
    attempt: Natural(int(ctx.activationId.attempt) + max(0, attemptIdx))
  )
  result = ctx.accounting.settle(aid, ctx.accountingScope, actualMicroUsd, usageJson)

proc markUnknownForLlmContext*(ctx: NodeContext, attemptIdx: int): Option[RuntimeError] =
  ## Marque une tentative LLM comme issue inconnue après timeout post-émission (C5.4, AC5.2).
  if ctx.accounting.markUnknown.isNil:
    result = none(RuntimeError)
    return
  let aid = AttemptId(
    runId: ctx.activationId.runId,
    nodeId: ctx.activationId.nodeId,
    branch: ctx.activationId.branch,
    attempt: Natural(int(ctx.activationId.attempt) + max(0, attemptIdx))
  )
  result = ctx.accounting.markUnknown(aid, ctx.accountingScope)

proc releaseBeforeSendForLlmContext*(ctx: NodeContext, attemptIdx: int): Option[RuntimeError] =
  ## Libère une réservation LLM avant émission (C5.4).
  if ctx.accounting.releaseBeforeSend.isNil:
    result = none(RuntimeError)
    return
  let aid = AttemptId(
    runId: ctx.activationId.runId,
    nodeId: ctx.activationId.nodeId,
    branch: ctx.activationId.branch,
    attempt: Natural(int(ctx.activationId.attempt) + max(0, attemptIdx))
  )
  result = ctx.accounting.releaseBeforeSend(aid, ctx.accountingScope)

proc buildLlmAccountingRequest*(ctx: NodeContext, baseReq: LlmRequest): LlmRequest =
  ## Enrichit une LlmRequest avec AttemptKey, subgraphId et LlmAccountingPort depuis NodeContext (C5.3, C5.4).
  var req = baseReq
  if not ctx.activationId.runId.isEmpty() and not ctx.activationId.nodeId.isEmpty():
    req.attemptKey = some(toLlmAttemptKey(ctx.activationId))
  if ctx.accountingScope.subgraphId.isSome:
    req.subgraphId = ctx.accountingScope.subgraphId.get()
  if ctx.preReservedMicroUsd > 0'i64:
    req.preReservedAttempt0 = true
  if not isEmptySink(ctx.accounting):
    req.accountingPort = some(toLlmAccountingPort(ctx.accounting))
  result = req

proc makeRoleEstimateMicroUsd*(roles: seq[RoleSpec], defaultModel: string):
    proc(ctx: NodeContext): int64 {.gcsafe.} =
  ## Construit l'estimateur pire-cas en micro-USD pour ncLlm avant acquisition de bail (C5.4, C8.3, SI-15).
  let capturedRoles = roles
  let capturedModel = defaultModel
  result = proc(ctx: NodeContext): int64 {.gcsafe.} =
    var roleModel = capturedModel
    var sysPrompt = ""
    var maxTok = none(int)
    let rid = ctx.node.roleId.strip()
    if rid.len > 0:
      for r in capturedRoles:
        if r.id == rid:
          if r.model.len > 0:
            roleModel = r.model
          sysPrompt = r.systemPrompt
          if r.maxTokens > 0:
            maxTok = some(r.maxTokens)
          break
    if roleModel.len == 0 and not ctx.node.config.isNil and ctx.node.config.kind == JObject and
       ctx.node.config.hasKey("model") and ctx.node.config["model"].kind == JString:
      roleModel = ctx.node.config["model"].getStr()
    if sysPrompt.len == 0 and not ctx.node.config.isNil and ctx.node.config.kind == JObject and
       ctx.node.config.hasKey("systemPrompt") and ctx.node.config["systemPrompt"].kind == JString:
      sysPrompt = ctx.node.config["systemPrompt"].getStr()
    var promptText = ""
    if not ctx.node.config.isNil and ctx.node.config.kind == JObject and
       ctx.node.config.hasKey("promptTemplate") and ctx.node.config["promptTemplate"].kind == JString:
      promptText = ctx.node.config["promptTemplate"].getStr()
    let req = LlmRequest(
      model: roleModel,
      systemPrompt: sysPrompt,
      messages: @[LlmMessage(role: lrUser, content: promptText)],
      maxTokens: maxTok
    )
    result = estimateLlmRequestMicroUsd(req, roleModel)

proc buildUnknownEffectOutcome*(ctx: NodeContext, epoch: int64,
                                effectKind: string, err: RuntimeError): ExternalEffectOutcome =
  ## Construit un ExternalEffectOutcome J03/eesUnknown lors d'un timeout post-émission (C4.3, C5.4).
  result = ExternalEffectOutcome(
    activationId: ctx.activationId,
    epoch: epoch,
    effectKind: effectKind,
    status: eesUnknown,
    reason: err.message
  )
