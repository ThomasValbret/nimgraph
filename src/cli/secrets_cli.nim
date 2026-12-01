## Collecte des secrets locaux et caviardage JSON/ToolProvider pour la CLI (R12, R37, C11.1).
import std/[algorithm, json, os, strutils]
import ../core/types
import ../llm/keys
import ../tools/types as toolTypes

proc collectSecretsFromKeysFile(path: string, secrets: var seq[string]) =
  if path.len == 0 or not fileExists(path):
    return
  let res = loadKeysFile(path)
  if res.ok:
    for s in collectSecretValues(res.keys):
      if s.len > 0 and not (s in secrets):
        secrets.add(s)
    return
  try:
    for rawLine in readFile(path).splitLines():
      let line = rawLine.strip()
      if line.len == 0 or line.startsWith("#"):
        continue
      let colonIdx = line.find(':')
      if colonIdx > 0:
        let val = line[(colonIdx + 1) .. ^1].strip().strip(chars = {'"', '\''})
        if val.len > 0 and not (val in secrets):
          secrets.add(val)
      else:
        let eqIdx = line.find('=')
        if eqIdx > 0:
          let val = line[(eqIdx + 1) .. ^1].strip().strip(chars = {'"', '\''})
          if val.len > 0 and not (val in secrets):
            secrets.add(val)
  except CatchableError:
    discard

proc collectKeysDirFiles(dirPath: string, secrets: var seq[string]) =
  if dirPath.len == 0 or not dirExists(dirPath):
    return
  var keyFiles: seq[string] = @[]
  try:
    for kind, entryPath in walkDir(dirPath):
      if kind in {pcFile, pcLinkToFile}:
        let name = extractFilename(entryPath)
        if name == ".keys" or name.endsWith(".keys"):
          keyFiles.add(entryPath)
  except CatchableError:
    return
  sort(keyFiles)
  for kf in keyFiles:
    collectSecretsFromKeysFile(kf, secrets)

proc collectRedactionSecrets*(workspaceRoots: openArray[string], explicitKeysPaths: openArray[string]): seq[string] =
  ## Collecte les secrets locaux des workspaces, clés explicites et variables d'environnement pour caviardage (R37).
  var secrets: seq[string] = @[]
  for kp in explicitKeysPaths:
    if kp.len > 0:
      collectSecretsFromKeysFile(kp, secrets)
  let envKeysPath = getEnv("NIMGRAPH_KEYS", "").strip()
  if envKeysPath.len > 0:
    collectSecretsFromKeysFile(envKeysPath, secrets)
  for wsRoot in workspaceRoots:
    if wsRoot.len > 0:
      collectSecretsFromKeysFile(wsRoot / ".keys", secrets)
      collectSecretsFromKeysFile(wsRoot / "docs" / ".keys", secrets)
      collectKeysDirFiles(wsRoot, secrets)
      collectKeysDirFiles(wsRoot / "docs", secrets)
  for envName in [
    "GEMINI_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
    "NIMGRAPH_API_KEY", "GOOGLE_API_KEY", "API_KEY"
  ]:
    let v = getEnv(envName, "").strip()
    if v.len > 0 and not (v in secrets):
      secrets.add(v)
  for envName, envValue in envPairs():
    if envName.startsWith("NIMGRAPH_PROVIDER_"):
      let v = envValue.strip()
      if v.len > 0 and not (v in secrets):
        secrets.add(v)
  result = secrets

proc collectRedactionSecrets*(workspaceRoot: string, explicitKeysPath: string = ""): seq[string] =
  ## Collecte les secrets locaux du workspace et variables d'environnement pour caviardage (R37).
  var kpList: seq[string] = @[]
  if explicitKeysPath.len > 0:
    kpList.add(explicitKeysPath)
  result = collectRedactionSecrets(@[workspaceRoot], kpList)

proc redactJsonNode*(node: JsonNode, secrets: openArray[string]): JsonNode =
  ## Caviarde récursivement toutes les chaînes d'un JsonNode de manière canonique (R12, R37).
  if node.isNil:
    result = newJNull()
  else:
    case node.kind
    of JString:
      result = newJString(redactSecrets(node.getStr(), secrets))
    of JArray:
      var arr = newJArray()
      for item in node.items:
        arr.add(redactJsonNode(item, secrets))
      result = canonicalJson(arr)
    of JObject:
      var obj = newJObject()
      var keysList: seq[string] = @[]
      for k in node.keys:
        keysList.add(k)
      sort(keysList)
      for k in keysList:
        obj[k] = redactJsonNode(node[k], secrets)
      result = obj
    else:
      result = cloneJson(node)

proc wrapToolProviderWithRedaction*(base: ToolProvider, secrets: seq[string]): ToolProvider =
  ## Enveloppe un ToolProvider pour caviarder les secrets dans ses sorties et erreurs (R37).
  if secrets.len == 0:
    result = base
    return
  let secCopy = secrets
  result = ToolProvider(
    registerTool: base.registerTool,
    hasTool: base.hasTool,
    listTools: base.listTools,
    run: proc(name: string, args: JsonNode): ToolResult {.gcsafe.} =
      var res = base.run(name, args)
      res.error = redactSecrets(res.error, secCopy)
      res.output = redactJsonNode(res.output, secCopy)
      res.meta = redactJsonNode(res.meta, secCopy)
      result = res
  )

proc mergeSecretLists*(baseSecrets: seq[string], extraSecrets: openArray[string]): seq[string] =
  ## Fusionne deux listes de secrets sans doublon ni chaîne vide (R37).
  var merged = baseSecrets
  for s in extraSecrets:
    if s.len > 0 and not (s in merged):
      merged.add(s)
  result = merged
