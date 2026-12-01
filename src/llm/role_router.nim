## Routage de clients LLM par rôle explicite sans élargir les énumérations (D6, I1, R36).
import std/[json, options, strutils]
import ./types

type
  LlmRoleRoute* = object
    roleId*: string
    model*: string
    client*: LlmClient

proc releaseUnsent(req: LlmRequest): Option[LlmError] {.gcsafe.} =
  ## Libère une réservation existante si aucun fournisseur n'a reçu l'appel.
  if req.preReservedAttempt0 and req.attemptKey.isSome and req.accountingPort.isSome:
    let port = req.accountingPort.get()
    if not port.releaseBeforeSend.isNil:
      result = port.releaseBeforeSend(req.attemptKey.get(), req.subgraphId)
      return
  result = none(LlmError)

proc rejectUnsent(req: LlmRequest, code, message: string): LlmResult {.gcsafe.} =
  ## Échoue fermé, avec priorité à une erreur de libération comptable.
  let releaseErr = releaseUnsent(req)
  if releaseErr.isSome:
    result = llmErr(releaseErr.get())
    return
  result = llmErr(makeLlmError(lekInvalidRequest, code, message))

proc routeRequest(routes: seq[LlmRoleRoute], req: LlmRequest,
                  onChunk: LlmChunkProc, streaming: bool): LlmResult {.gcsafe.} =
  ## Résout strictement roleId et vérifie le modèle avant tout appel.
  var roleId = ""
  if not req.meta.isNil and req.meta.kind == JObject and req.meta.hasKey("roleId") and
      req.meta["roleId"].kind == JString:
    roleId = req.meta["roleId"].getStr().strip()
  for route in routes:
    if route.roleId == roleId:
      if req.model != route.model:
        result = rejectUnsent(req, "errLlmRoleModelMismatch", "Model does not match the bound role")
        return
      if streaming:
        result = route.client.generateStream(req, onChunk)
      else:
        result = route.client.generate(req)
      return
  result = rejectUnsent(req, "errUnboundLlmRole", "No LLM provider is bound to this role")

proc newRoleRoutedClient*(routes: seq[LlmRoleRoute]): tuple[ok: bool, client: LlmClient, error: string] =
  ## Construit un client composite figé, sans fournisseur de repli implicite.
  if routes.len == 0:
    result = (false, LlmClient(), "At least one LLM route is required")
    return
  var captured: seq[LlmRoleRoute] = @[]
  for route in routes:
    let rid = route.roleId.strip()
    let model = route.model.strip()
    if rid.len == 0 or model.len == 0 or route.client.generate.isNil or route.client.generateStream.isNil:
      result = (false, LlmClient(), "Every route requires a role, model and complete client")
      return
    if route.client.kind in {lpMock, lpReplay}:
      result = (false, LlmClient(), "Role routing accepts live clients only")
      return
    for existing in captured:
      if existing.roleId == rid:
        result = (false, LlmClient(), "Duplicate LLM role binding")
        return
    captured.add(LlmRoleRoute(roleId: rid, model: model, client: route.client))
  let fixedRoutes = captured
  result = (true, LlmClient(
    kind: lpOpenAiCompat,
    model: "",
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      result = routeRequest(fixedRoutes, req, nil, false)
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      result = routeRequest(fixedRoutes, req, onChunk, true)
  ), "")
