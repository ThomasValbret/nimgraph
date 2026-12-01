## Routage multi-fournisseurs : séparation des rôles et échec fermé (D6, I1, R36, R37).
import std/[unittest, json, options]
import llm/[types, role_router]

proc fakeClient(tag: string, kind: LlmProviderKind): LlmClient =
  ## Fournisseur injectable déterministe : aucune opération réseau.
  let captured = tag
  result = LlmClient(
    kind: kind,
    model: tag,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      result = llmOk(LlmResponse(content: captured, model: req.model))
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      if not onChunk.isNil:
        onChunk(captured)
      result = llmOk(LlmResponse(content: captured, model: req.model))
  )

proc makeCountingPort(): tuple[port: LlmAccountingPort, count: ref int] =
  ## Construit un compteur local capturé par le port de libération.
  let counter = new(int)
  let port = LlmAccountingPort(
    releaseBeforeSend: proc(id: LlmAttemptKey, subgraphId: string): Option[LlmError] {.gcsafe.} =
      discard id
      discard subgraphId
      counter[] = counter[] + 1
      result = none(LlmError)
  )
  result = (port, counter)

suite "Role-bound LLM routing (D6, I1, R36, R37)":
  test "each role uses only its assigned provider and model":
    let router = newRoleRoutedClient(@[
      LlmRoleRoute(roleId: "first", model: "model-a", client: fakeClient("A", lpGemini)),
      LlmRoleRoute(roleId: "second", model: "model-b", client: fakeClient("B", lpOpenAiCompat))
    ])
    check router.ok
    let a = router.client.generate(LlmRequest(model: "model-a", meta: %*{"roleId": "first"}))
    let b = router.client.generate(LlmRequest(model: "model-b", meta: %*{"roleId": "second"}))
    check a.ok and a.response.content == "A"
    check b.ok and b.response.content == "B"
    let stream = router.client.generateStream(LlmRequest(model: "model-b", meta: %*{"roleId": "second"}), nil)
    check stream.ok and stream.response.content == "B"
  test "missing, duplicate or unbound routes fail without fallback":
    check not newRoleRoutedClient(@[]).ok
    let c = fakeClient("A", lpGemini)
    check not newRoleRoutedClient(@[
      LlmRoleRoute(roleId: "same", model: "model-a", client: c),
      LlmRoleRoute(roleId: "same", model: "model-b", client: c)
    ]).ok
    let router = newRoleRoutedClient(@[LlmRoleRoute(roleId: "one", model: "model-a", client: c)])
    check router.ok
    let missing = router.client.generate(LlmRequest(model: "model-a", meta: %*{"roleId": "other"}))
    check not missing.ok
    check missing.error.get().code == "errUnboundLlmRole"
    let mismatch = router.client.generate(LlmRequest(model: "other-model", meta: %*{"roleId": "one"}))
    check not mismatch.ok
    check mismatch.error.get().code == "errLlmRoleModelMismatch"
  test "unmatched route releases an existing reservation before failing":
    let router = newRoleRoutedClient(@[
      LlmRoleRoute(roleId: "one", model: "model-a", client: fakeClient("A", lpGemini))
    ])
    let counter = makeCountingPort()
    let req = LlmRequest(model: "model-a", meta: %*{"roleId": "other"},
      preReservedAttempt0: true, attemptKey: some(LlmAttemptKey()), accountingPort: some(counter.port))
    let answer = router.client.generate(req)
    check not answer.ok
    check counter.count[] == 1
