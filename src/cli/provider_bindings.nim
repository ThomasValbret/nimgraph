## Clients LLM hétérogènes déclarés par l'hôte (D6, I1, R36, R37, C5).
import std/[json, options, os, strutils, uri]
import ../llm/[types as llmTypes, keys, budget, gemini, openai_compat, role_router]
import ../core/[types as coreTypes, graph]
import ./subgraph_norm

type
  ProviderBinding* = object
    roleId*, model*, provider*, baseUrl*, envName*: string
    key*: SecretValue
    allowUnauthenticated*: bool

proc validSecretEnv(name: string): bool =
  ## N'autorise qu'un espace de noms de variables dédié et explicite.
  result = name.startsWith("NIMGRAPH_PROVIDER_") and name.len > "NIMGRAPH_PROVIDER_".len
  if result:
    for c in name:
      if not (c in {'A'..'Z', '0'..'9', '_'}):
        result = false
        return

proc readString(n: JsonNode, key: string): string =
  if not n.isNil and n.kind == JObject and n.hasKey(key) and n[key].kind == JString:
    result = n[key].getStr().strip()
  else:
    result = ""

proc isValidBase(raw: string): bool =
  ## HTTPS uniquement, sauf serveur local HTTP ; refuse identifiants et paramètres dans l'URL.
  try:
    let u = parseUri(raw)
    let local = u.hostname in ["127.0.0.1", "localhost", "::1"]
    result = u.hostname.len > 0 and u.username.len == 0 and u.password.len == 0 and
      u.query.len == 0 and u.anchor.len == 0 and (u.scheme == "https" or (u.scheme == "http" and local))
  except ValueError:
    result = false

proc buildProviderBindings*(doc: JsonNode, tracker: BudgetTracker,
                            transport: Option[HttpTransport] = none(HttpTransport)):
                            tuple[ok: bool, client: LlmClient, error: string] =
  ## Construit les clients déclarés sans exposer de secrets ni fournir de repli implicite.
  if doc.isNil or doc.kind != JObject or readString(doc, "schemaVersion") != "1.0" or
      not doc.hasKey("routes") or doc["routes"].kind != JArray or doc["routes"].len == 0 or tracker.isNil:
    result = (false, LlmClient(), "Invalid provider bindings or budget")
    return
  for k in doc.keys:
    if k notin ["schemaVersion", "routes"]:
      result = (false, LlmClient(), "Unknown provider bindings field")
      return
  var bindings: seq[ProviderBinding] = @[]
  var allSecrets: seq[string] = @[]
  for item in doc["routes"].items:
    if item.kind != JObject:
      result = (false, LlmClient(), "Invalid provider route")
      return
    for k in item.keys:
      if k notin ["roleId", "model", "provider", "baseUrl", "keyEnv", "allowUnauthenticated"]:
        result = (false, LlmClient(), "Unknown provider route field")
        return
    let rid = readString(item, "roleId")
    let model = readString(item, "model")
    let provider = readString(item, "provider")
    let base = readString(item, "baseUrl")
    let envName = readString(item, "keyEnv")
    var anon = false
    if item.hasKey("allowUnauthenticated"):
      if item["allowUnauthenticated"].kind != JBool:
        result = (false, LlmClient(), "Invalid unauthenticated setting")
        return
      anon = item["allowUnauthenticated"].getBool()
    if rid.len == 0 or model.len == 0 or provider notin ["gemini", "openai_compat"] or not isValidBase(base):
      result = (false, LlmClient(), "Invalid role, model, provider or endpoint")
      return
    for existing in bindings:
      if existing.roleId == rid:
        result = (false, LlmClient(), "Duplicate provider role")
        return
    let parsed = parseUri(base)
    if anon and (provider != "openai_compat" or parsed.hostname notin ["127.0.0.1", "localhost", "::1"]):
      result = (false, LlmClient(), "Anonymous access is restricted to local compatible endpoints")
      return
    var keyText = ""
    if envName.len > 0:
      if not validSecretEnv(envName):
        result = (false, LlmClient(), "Invalid secret reference")
        return
      keyText = getEnv(envName).strip()
    if keyText.len == 0 and not anon:
      result = (false, LlmClient(), "Provider credential is unavailable")
      return
    if keyText.len > 0 and keyText notin allSecrets:
      allSecrets.add(keyText)
    bindings.add(ProviderBinding(roleId: rid, model: model, provider: provider,
      baseUrl: base, envName: envName, key: initSecret(keyText), allowUnauthenticated: anon))
  var routes: seq[LlmRoleRoute] = @[]
  for binding in bindings:
    var client: LlmClient
    if binding.provider == "gemini":
      client = newGeminiLlmClient(GeminiConfig(apiKey: binding.key, model: binding.model,
        baseUrl: binding.baseUrl, budget: tracker, transport: transport, extraSecrets: allSecrets,
        retryEnabled: false, maxTransportRetries: 0))
    else:
      client = newOpenAiCompatibleLlmClient(OpenAiCompatConfig(apiKey: binding.key, model: binding.model,
        baseUrl: binding.baseUrl, budget: tracker, transport: transport, extraSecrets: allSecrets,
        allowUnauthenticated: binding.allowUnauthenticated, retryEnabled: false, maxTransportRetries: 0))
    routes.add(LlmRoleRoute(roleId: binding.roleId, model: binding.model, client: client))
  result = newRoleRoutedClient(routes)

proc validateProviderCoverage*(g: GraphDef, roles: seq[RoleSpec], doc: JsonNode,
                               depth: int = 0): tuple[ok: bool, error: string] =
  ## Vérifie tous les rôles et modèles avant toute émission, y compris les sous-graphes inline.
  if depth > 32:
    result = (false, "Provider binding depth exceeded")
    return
  for n in g.nodes:
    if n.category == ncLlm:
      let rid = n.roleId.strip()
      var declaredModel = ""
      for r in roles:
        if r.id == rid:
          declaredModel = r.model.strip()
          break
      var boundModel = ""
      for entry in doc["routes"].items:
        if readString(entry, "roleId") == rid:
          boundModel = readString(entry, "model")
          break
      if rid.len == 0 or declaredModel.len == 0 or boundModel.len == 0 or declaredModel != boundModel:
        result = (false, "Every LLM node needs a matching explicit role and model binding")
        return
    elif n.category == ncSubgraph:
      let sub = getInlineSubgraphJson(n)
      if not sub.present:
        result = (false, "Routed mode requires an inline subgraph for preflight")
        return
      let decoded = graphFromJson(sub.node)
      if decoded.issue.isSome:
        result = (false, "Invalid subgraph in provider preflight")
        return
      let subResult = validateProviderCoverage(decoded.graph, roles, doc, depth + 1)
      if not subResult.ok:
        result = subResult
        return
  result = (true, "")
