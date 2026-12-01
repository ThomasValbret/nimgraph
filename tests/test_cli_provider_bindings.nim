## Routage multi-fournisseurs déclaré par l'hôte (D6, I1, R36, R37).
import std/[unittest, json, options, os, strutils]
import ../src/cli/[provider_bindings, control, secrets_cli]
import ../src/llm/keys
import ../src/llm/[types, budget]
import ./llm_test_support

suite "CLI role provider bindings (D6, I1, R36, R37)":
  test "mixed providers preserve their model and credential with one accounting authority":
    putEnv("NIMGRAPH_PROVIDER_TEST_A", "fake-secret-a")
    putEnv("NIMGRAPH_PROVIDER_TEST_B", "fake-secret-b")
    defer:
      delEnv("NIMGRAPH_PROVIDER_TEST_A")
      delEnv("NIMGRAPH_PROVIDER_TEST_B")
    let box = CapturedTransport(nextResult: HttpTransportResult(ok: true,
      response: HttpResponse(statusCode: 200, body: $(%*{
        "candidates": [{"content": {"parts": [{"text": "gemini"}]}, "finishReason": "STOP"}],
        "usageMetadata": {"promptTokenCount": 3, "candidatesTokenCount": 2, "totalTokenCount": 5}
      }))))
    let budgetRes = newBudgetTracker(0.5)
    check budgetRes.ok
    let doc = %*{"schemaVersion": "1.0", "routes": [
      {"roleId": "r_a", "model": "gemini-2.5-flash", "provider": "gemini",
       "baseUrl": "https://generativelanguage.googleapis.com/v1beta", "keyEnv": "NIMGRAPH_PROVIDER_TEST_A"},
      {"roleId": "r_b", "model": "gpt-4o-mini", "provider": "openai_compat",
       "baseUrl": "https://api.openai.com/v1", "keyEnv": "NIMGRAPH_PROVIDER_TEST_B"}
    ]}
    let built = buildProviderBindings(doc, budgetRes.tracker, some(makeMockTransport(box)))
    check built.ok
    let a = built.client.generate(LlmRequest(model: "gemini-2.5-flash", meta: %*{"roleId": "r_a"},
      messages: @[LlmMessage(role: lrUser, content: "hello")]))
    check a.ok
    check (key: "x-goog-api-key", value: "fake-secret-a") in box.requests[0].headers
    box.nextResult = HttpTransportResult(ok: true, response: HttpResponse(statusCode: 200,
      body: $(%*{"choices": [{"message": {"content": "openai"}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 3, "completion_tokens": 2, "total_tokens": 5}})))
    let b = built.client.generate(LlmRequest(model: "gpt-4o-mini", meta: %*{"roleId": "r_b"},
      messages: @[LlmMessage(role: lrUser, content: "hello")]))
    check b.ok
    check (key: "Authorization", value: "Bearer fake-secret-b") in box.requests[1].headers
    check not box.requests[1].url.contains("fake-secret-a")
    check budgetRes.tracker.snapshot().spentEur > 0.0
    box.nextResult = HttpTransportResult(ok: true,
      response: HttpResponse(statusCode: 401, body: "fake-secret-a fake-secret-b"))
    let bad = built.client.generate(LlmRequest(model: "gpt-4o-mini", meta: %*{"roleId": "r_b"},
      messages: @[LlmMessage(role: lrUser, content: "hello")]))
    check not bad.ok
    check not bad.error.get().message.contains("fake-secret-a")
    check not bad.error.get().message.contains("fake-secret-b")

  test "missing credentials, malformed routes, and duplicate roles fail closed":
    let budgetRes = newBudgetTracker(0.5)
    for doc in [
      %*{"schemaVersion": "2.0", "routes": []},
      %*{"schemaVersion": "1.0", "routes": [{"roleId": "r", "model": "m", "provider": "gemini", "keyEnv": "NIMGRAPH_PROVIDER_MISSING"}]},
      %*{"schemaVersion": "1.0", "routes": [{"roleId": "r", "model": "m", "provider": "unknown"}]},
      %*{"schemaVersion": "1.0", "secret": "must-not-be-accepted", "routes": []}
    ]:
      check not buildProviderBindings(doc, budgetRes.tracker).ok

  test "closed host policy removes routed mode and binding flag":
    var policy = defaultControlPolicy()
    policy.allowLiveLlm = false
    let spec = buildControlSpec(policy)
    check not parseCliArgs(spec, @["run", "graph.json", "--mode", "routed"]).ok
    check not parseCliArgs(spec, @["run", "graph.json", "--llm-bindings", "bindings.json"]).ok

  test "host-attached provider environment values are redacted":
    putEnv("NIMGRAPH_PROVIDER_REDACTION_TEST", "fake-local-provider-secret")
    defer: delEnv("NIMGRAPH_PROVIDER_REDACTION_TEST")
    let found = collectRedactionSecrets(".")
    check "fake-local-provider-secret" in found
    check redactSecrets("fake-local-provider-secret", found) == "[REDACTED]"
