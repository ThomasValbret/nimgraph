## Chargement sécurisé des secrets .keys et caviardage des sorties (R37, SPEC 8.3).
import std/[os, strutils, algorithm, options]
import ./types

type
  SecretValue* = object
    raw: string

  KeysConfig* = object
    githubKey*: SecretValue
    githubName*: string
    geminiKey*: SecretValue
    openaiKey*: SecretValue
    extra*: seq[tuple[key: string, value: SecretValue]]

  KeysLoadResult* = object
    ok*: bool
    keys*: KeysConfig
    error*: Option[LlmError]

proc initSecret*(value: string): SecretValue =
  ## Encapsule une valeur secrète sans l'exposer dans les rendus texte.
  result = SecretValue(raw: value)

proc isEmpty*(s: SecretValue): bool =
  ## Indique si le secret est vide.
  result = s.raw.len == 0

proc secretLen*(s: SecretValue): int =
  ## Retourne la longueur du secret sans en révéler le contenu.
  result = s.raw.len

proc unsafeReveal*(s: SecretValue): string =
  ## Accesseur explicite réservé aux frontières d'authentification HTTP (R37).
  result = s.raw

proc `$`*(s: SecretValue): string =
  ## Masque systématiquement la valeur secrète lors de la conversion en chaîne (R37).
  if s.raw.len == 0:
    result = "<empty>"
  else:
    result = "<redacted>"

proc repr*(s: SecretValue): string =
  ## Masque systématiquement la valeur secrète lors de l'inspection repr (R37).
  result = "SecretValue(" & $s & ")"

proc `$`*(k: KeysConfig): string =
  ## Formate KeysConfig sans jamais exposer les secrets contenus (R37).
  var extraParts: seq[string] = @[]
  for item in k.extra:
    extraParts.add(item.key & "=" & $item.value)
  result = "KeysConfig(githubName=" & k.githubName &
    ", githubKey=" & $k.githubKey &
    ", geminiKey=" & $k.geminiKey &
    ", openaiKey=" & $k.openaiKey &
    ", extra=[" & extraParts.join(", ") & "])"

proc repr*(k: KeysConfig): string =
  ## Formate repr(KeysConfig) sans jamais exposer les secrets contenus (R37).
  result = $k

proc `$`*(r: KeysLoadResult): string =
  ## Formate KeysLoadResult sans jamais exposer les secrets contenus (R37).
  let errPart = if r.error.isSome: $r.error.get().kind & ":" & r.error.get().code else: "none"
  result = "KeysLoadResult(ok=" & $r.ok & ", keys=" & $r.keys & ", error=" & errPart & ")"

proc repr*(r: KeysLoadResult): string =
  ## Formate repr(KeysLoadResult) sans jamais exposer les secrets contenus (R37).
  result = $r

proc collectSecretValues*(k: KeysConfig): seq[string] =
  ## Collecte tous les secrets non vides pour le caviardage des logs et erreurs (R37).
  var secrets: seq[string] = @[]
  if not k.githubKey.isEmpty:
    secrets.add(k.githubKey.unsafeReveal())
  if not k.geminiKey.isEmpty:
    secrets.add(k.geminiKey.unsafeReveal())
  if not k.openaiKey.isEmpty:
    secrets.add(k.openaiKey.unsafeReveal())
  for item in k.extra:
    if not item.value.isEmpty:
      secrets.add(item.value.unsafeReveal())
  result = secrets

proc redactSecrets*(text: string, secrets: openArray[string]): string =
  ## Remplace toutes les occurrences de secrets non vides par [REDACTED] en une passe gauche-droite (R37).
  var ordered: seq[string] = @[]
  for sec in secrets:
    if sec.len > 0 and sec notin ordered:
      ordered.add(sec)
  sort(ordered, proc(a, b: string): int =
    let lenCmp = cmp(b.len, a.len)
    if lenCmp != 0:
      result = lenCmp
    else:
      result = cmp(a, b)
  )
  if text.len == 0 or ordered.len == 0:
    result = text
    return
  var outStr = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    var matchedLen = 0
    for sec in ordered:
      if sec.len <= text.len - i and text.continuesWith(sec, i):
        matchedLen = sec.len
        break
    if matchedLen > 0:
      outStr.add("[REDACTED]")
      i = i + matchedLen
    else:
      outStr.add(text[i])
      i = i + 1
  result = outStr

proc redactSecrets*(text: string, keys: KeysConfig): string =
  ## Caviarde dans text tous les secrets présents dans KeysConfig (R37).
  result = redactSecrets(text, collectSecretValues(keys))

proc parseKeysValue(s: string, lineNum: int): tuple[ok: bool, val: string, err: Option[LlmError]] =
  let trimmed = s.strip()
  if trimmed.len == 0:
    result = (true, "", none(LlmError))
    return
  if trimmed[0] in {'"', '\''}:
    let q = trimmed[0]
    let closeIdx = if trimmed.len > 1: trimmed.find(q, start = 1) else: -1
    if closeIdx < 0:
      result = (
        false,
        "",
        some(makeLlmError(lekParse, "errMalformedKeysQuote", "Unclosed quote at line " & $lineNum))
      )
      return
    let tail = trimmed[(closeIdx + 1) .. ^1].strip()
    if tail.len > 0 and not tail.startsWith("#"):
      result = (
        false,
        "",
        some(makeLlmError(
          lekParse,
          "errMalformedKeysTrailingText",
          "Unexpected trailing text after closing quote at line " & $lineNum
        ))
      )
      return
    result = (true, trimmed[1 ..< closeIdx], none(LlmError))
    return
  let hashIdx = trimmed.find('#')
  if hashIdx >= 0:
    result = (true, trimmed[0 ..< hashIdx].strip(), none(LlmError))
  else:
    result = (true, trimmed, none(LlmError))

proc parseKeysContent*(content: string): KeysLoadResult =
  ## Parse le contenu d'un fichier .keys sans jamais inclure la ligne brute dans les erreurs (R37).
  var cfg = KeysConfig()
  var cleanContent = content
  if cleanContent.startsWith("\xEF\xBB\xBF"):
    cleanContent = cleanContent[3 .. ^1]
  var lineNum = 0
  for rawLine in cleanContent.splitLines():
    lineNum = lineNum + 1
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    let colonIdx = line.find(':')
    if colonIdx <= 0:
      result = KeysLoadResult(
        ok: false,
        keys: KeysConfig(),
        error: some(makeLlmError(
          lekParse,
          "errMalformedKeysLine",
          "Malformed entry at line " & $lineNum & ": expected 'key: value'"
        ))
      )
      return
    let keyName = line[0 ..< colonIdx].strip()
    let normKey = toLowerAscii(keyName)
    let valRes = parseKeysValue(line[(colonIdx + 1) .. ^1], lineNum)
    if not valRes.ok:
      result = KeysLoadResult(
        ok: false,
        keys: KeysConfig(),
        error: valRes.err
      )
      return
    let val = valRes.val
    case normKey
    of "githubkey", "github_key":
      cfg.githubKey = initSecret(val)
    of "githubname", "github_name":
      cfg.githubName = val
    of "geminikey", "gemini_key":
      cfg.geminiKey = initSecret(val)
    of "openaikey", "openai_key":
      cfg.openaiKey = initSecret(val)
    else:
      cfg.extra.add((key: keyName, value: initSecret(val)))

  result = KeysLoadResult(
    ok: true,
    keys: cfg,
    error: none(LlmError)
  )

proc loadKeysFile*(path: string): KeysLoadResult =
  ## Charge et parse un fichier .keys en mode fermé sans lever d'exception (D6, R37).
  if path.len == 0:
    result = KeysLoadResult(
      ok: false,
      keys: KeysConfig(),
      error: some(makeLlmError(lekInvalidRequest, "errEmptyKeysPath", "Keys file path must not be empty"))
    )
    return
  try:
    if not fileExists(path):
      result = KeysLoadResult(
        ok: false,
        keys: KeysConfig(),
        error: some(makeLlmError(lekNotFound, "errKeysFileNotFound", "Keys file not found: " & path))
      )
      return
    let content = readFile(path)
    result = parseKeysContent(content)
  except CatchableError as e:
    result = KeysLoadResult(
      ok: false,
      keys: KeysConfig(),
      error: some(makeLlmError(lekNetwork, "errKeysReadFailed", e.msg))
    )
