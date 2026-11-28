## Persistance JSON déterministe, atomique et versionnée indépendante du noyau (D6, D7, I1, I2, R2, R9, R12, SPEC 8.3).
import std/[json, options, algorithm, strutils, os, atomics, math]

const StoreSchemaVersion* = "1.0"

type
  StoreErrorKind* = enum
    sekInvalidKey = "invalid_key"
    sekSchemaVersion = "schema_version"
    sekNotFound = "not_found"
    sekCorruptJson = "corrupt_json"
    sekIo = "io_error"

  StoreError* = object
    kind*: StoreErrorKind
    code*: string
    message*: string
    key*: string

  StoreOpResult* = object
    ok*: bool
    error*: Option[StoreError]

  StoreLoadResult* = object
    ok*: bool
    payload*: JsonNode
    error*: Option[StoreError]

  StoreListResult* = object
    ok*: bool
    keys*: seq[string]
    error*: Option[StoreError]

  # I1 : interface de persistance par enregistrement de closures sans héritage (D7)
  Store* = object
    rootDir*: string
    saveJson*: proc(path: string, payload: JsonNode): StoreOpResult {.gcsafe.}
    loadJson*: proc(path: string, expectedSchemaVersion: string): StoreLoadResult {.gcsafe.}
    exists*: proc(path: string): bool {.gcsafe.}
    listKeys*: proc(): StoreListResult {.gcsafe.}
    deleteKey*: proc(path: string): StoreOpResult {.gcsafe.}

  FileStoreStateObj = object
    absRoot: string
    prettyJson: bool
    initError: Option[StoreError]

  FileStoreState = ref FileStoreStateObj

proc nextGlobalTempSeq(): int64 {.gcsafe.} =
  var globalTempSeq {.global.}: Atomic[int64]
  {.cast(gcsafe).}:
    result = globalTempSeq.fetchAdd(1'i64, moRelaxed) + 1'i64

proc makeStoreError*(kind: StoreErrorKind, code, message: string, key: string = ""): StoreError =
  ## Construit une erreur valeur de persistance sans héritage (D6, D7).
  result = StoreError(
    kind: kind,
    code: code,
    message: message,
    key: key
  )

proc canonicalJson*(n: JsonNode): JsonNode =
  ## Retourne une copie JSON dont toutes les clés d'objet sont triées récursivement (R12).
  if n.isNil:
    result = newJNull()
  else:
    case n.kind
    of JNull:
      result = newJNull()
    of JBool:
      result = newJBool(n.getBool())
    of JInt:
      result = newJInt(n.getBiggestInt())
    of JFloat:
      result = newJFloat(n.getFloat())
    of JString:
      result = newJString(n.getStr())
    of JArray:
      var arr = newJArray()
      for item in n.items:
        arr.add(canonicalJson(item))
      result = arr
    of JObject:
      var keys: seq[string] = @[]
      for k in n.keys:
        keys.add(k)
      sort(keys)
      var obj = newJObject()
      for k in keys:
        obj[k] = canonicalJson(n[k])
      result = obj

proc toCanonicalJsonString*(n: JsonNode, prettyMode: bool = false): string =
  ## Sérialise un JsonNode sous forme canonique triée déterministe (R12).
  let canon = canonicalJson(n)
  if prettyMode:
    result = pretty(canon, 2)
  else:
    result = $canon

proc validateJsonFinite(node: JsonNode, key: string): Option[StoreError] =
  if node.isNil:
    result = none(StoreError)
    return
  case node.kind
  of JFloat:
    let fc = classify(node.getFloat())
    if fc in {fcNan, fcInf, fcNegInf}:
      result = some(makeStoreError(
        sekCorruptJson,
        "errNonFiniteFloat",
        "Non-finite float value (NaN/Inf) is not valid JSON",
        key
      ))
    else:
      result = none(StoreError)
  of JArray:
    for item in node.items:
      let itemErr = validateJsonFinite(item, key)
      if itemErr.isSome:
        result = itemErr
        return
    result = none(StoreError)
  of JObject:
    var keys: seq[string] = @[]
    for k in node.keys:
      keys.add(k)
    sort(keys)
    for k in keys:
      let valErr = validateJsonFinite(node[k], key)
      if valErr.isSome:
        result = valErr
        return
    result = none(StoreError)
  else:
    result = none(StoreError)

proc validateSchemaVersion(node: JsonNode, expectedVersion: string, key: string): Option[StoreError] =
  if expectedVersion.len == 0 or expectedVersion != StoreSchemaVersion:
    result = some(makeStoreError(
      sekSchemaVersion,
      "errUnsupportedExpectedSchemaVersion",
      "Expected schemaVersion must be '" & StoreSchemaVersion & "'",
      key
    ))
  elif node.isNil or node.kind != JObject:
    result = some(makeStoreError(
      sekSchemaVersion,
      "errInvalidJsonObject",
      "Expected JSON object with schemaVersion",
      key
    ))
  elif not node.hasKey("schemaVersion"):
    result = some(makeStoreError(
      sekSchemaVersion,
      "errMissingSchemaVersion",
      "Missing required field 'schemaVersion'",
      key
    ))
  elif node["schemaVersion"].kind != JString:
    result = some(makeStoreError(
      sekSchemaVersion,
      "errInvalidSchemaVersionType",
      "Field 'schemaVersion' must be a string",
      key
    ))
  elif node["schemaVersion"].getStr() != expectedVersion:
    result = some(makeStoreError(
      sekSchemaVersion,
      "errUnsupportedSchemaVersion",
      "Unsupported schemaVersion '" & node["schemaVersion"].getStr() &
      "', expected '" & expectedVersion & "'",
      key
    ))
  else:
    result = none(StoreError)

proc resolveSafePath(absRoot, key: string): tuple[fullPath: string, error: Option[StoreError]] =
  if absRoot.len == 0:
    result = ("", some(makeStoreError(sekIo, "errInvalidStoreRoot", "Store rootDir must not be empty", key)))
    return
  if key.len == 0 or ('\0' in key) or ('\\' in key):
    result = ("", some(makeStoreError(sekInvalidKey, "errInvalidStoreKey", "Invalid store key", key)))
    return
  if key.startsWith("/") or isAbsolute(key):
    result = ("", some(makeStoreError(sekInvalidKey, "errPathEscape", "Absolute store keys are forbidden", key)))
    return

  let segments = key.split('/')
  for seg in segments:
    if seg.len == 0 or seg == "." or seg == "..":
      result = ("", some(makeStoreError(sekInvalidKey, "errPathTraversal", "Invalid path segment in store key", key)))
      return

  let candidate = normalizedPath(absRoot / key)
  if not (isRelativeTo(candidate, absRoot) and candidate != absRoot):
    result = ("", some(makeStoreError(sekInvalidKey, "errPathEscape", "Resolved store path escapes rootDir", key)))
    return

  try:
    if fileExists(absRoot) or symlinkExists(absRoot):
      result = ("", some(makeStoreError(sekIo, "errInvalidStoreRoot", "Store rootDir cannot be a file or symlink", key)))
      return
    var cur = absRoot
    for seg in segments:
      cur = cur / seg
      if symlinkExists(cur):
        result = ("", some(makeStoreError(sekInvalidKey, "errSymlinkEscape", "Symlinks are forbidden inside store rootDir", key)))
        return
  except CatchableError as e:
    result = ("", some(makeStoreError(sekIo, "errStorePathCheckFailed", e.msg, key)))
    return

  result = (candidate, none(StoreError))

proc walkRelKeys(dirAbs, prefix: string, acc: var seq[string]) =
  for kind, name in walkDir(dirAbs, relative = true):
    if name.startsWith(".nimgraph_tmp_"):
      continue
    if kind == pcLinkToFile or kind == pcLinkToDir:
      continue
    let rel = if prefix.len == 0: name else: prefix & "/" & name
    if kind == pcDir:
      walkRelKeys(dirAbs / name, rel, acc)
    elif kind == pcFile:
      acc.add(rel)

proc newFileStore*(rootDir: string, prettyJson: bool = true): Store =
  ## Construit un Store fichier atomique et déterministe confiné dans rootDir (I1, I2, R9, R12).
  var st = FileStoreState(
    prettyJson: prettyJson
  )

  if rootDir.len == 0:
    st.absRoot = ""
    st.initError = some(makeStoreError(sekIo, "errInvalidStoreRoot", "Store rootDir must not be empty"))
  else:
    try:
      st.absRoot = normalizedPath(absolutePath(rootDir))
      st.initError = none(StoreError)
    except CatchableError as e:
      st.absRoot = ""
      st.initError = some(makeStoreError(sekIo, "errInvalidStoreRoot", e.msg))

  result = Store(
    rootDir: rootDir,
    saveJson: proc(path: string, payload: JsonNode): StoreOpResult {.gcsafe.} =
      if st.initError.isSome:
        result = StoreOpResult(ok: false, error: st.initError)
        return
      let pathRes = resolveSafePath(st.absRoot, path)
      if pathRes.error.isSome:
        result = StoreOpResult(ok: false, error: pathRes.error)
        return
      let schemaErr = validateSchemaVersion(payload, StoreSchemaVersion, path)
      if schemaErr.isSome:
        result = StoreOpResult(ok: false, error: schemaErr)
        return
      let finiteErr = validateJsonFinite(payload, path)
      if finiteErr.isSome:
        result = StoreOpResult(ok: false, error: finiteErr)
        return

      let fullPath = pathRes.fullPath
      var tmpPath = ""
      try:
        if dirExists(fullPath):
          result = StoreOpResult(
            ok: false,
            error: some(makeStoreError(sekInvalidKey, "errTargetIsDirectory", "Target store key is a directory", path))
          )
          return
        let serialized = toCanonicalJsonString(payload, st.prettyJson) & "\n"
        let parent = parentDir(fullPath)
        createDir(parent)
        # Re-vérifier l'absence de lien symbolique après création des répertoires
        let recheck = resolveSafePath(st.absRoot, path)
        if recheck.error.isSome:
          result = StoreOpResult(ok: false, error: recheck.error)
          return

        let seqId = nextGlobalTempSeq()

        tmpPath = parent / (".nimgraph_tmp_" & $getCurrentProcessId() & "_" & $seqId)
        var f = open(tmpPath, fmWrite)
        try:
          write(f, serialized)
          flushFile(f)
        finally:
          close(f)

        moveFile(tmpPath, fullPath)
        tmpPath = ""
        result = StoreOpResult(ok: true, error: none(StoreError))
      except CatchableError as e:
        if tmpPath.len > 0:
          discard tryRemoveFile(tmpPath)
        result = StoreOpResult(
          ok: false,
          error: some(makeStoreError(sekIo, "errStoreWriteFailed", e.msg, path))
        )
    ,
    loadJson: proc(path: string, expectedSchemaVersion: string): StoreLoadResult {.gcsafe.} =
      if st.initError.isSome:
        result = StoreLoadResult(ok: false, payload: newJNull(), error: st.initError)
        return
      let pathRes = resolveSafePath(st.absRoot, path)
      if pathRes.error.isSome:
        result = StoreLoadResult(ok: false, payload: newJNull(), error: pathRes.error)
        return
      if expectedSchemaVersion.len == 0 or expectedSchemaVersion != StoreSchemaVersion:
        result = StoreLoadResult(
          ok: false,
          payload: newJNull(),
          error: some(makeStoreError(
            sekSchemaVersion,
            "errUnsupportedExpectedSchemaVersion",
            "Expected schemaVersion must be '" & StoreSchemaVersion & "'",
            path
          ))
        )
        return

      let fullPath = pathRes.fullPath
      try:
        if dirExists(fullPath):
          result = StoreLoadResult(
            ok: false,
            payload: newJNull(),
            error: some(makeStoreError(sekInvalidKey, "errTargetIsDirectory", "Target store key is a directory", path))
          )
          return
        if not fileExists(fullPath):
          result = StoreLoadResult(
            ok: false,
            payload: newJNull(),
            error: some(makeStoreError(sekNotFound, "errStoreNotFound", "Store key not found", path))
          )
          return
        let raw = readFile(fullPath)
        var parsed: JsonNode = nil
        try:
          parsed = parseJson(raw)
        except JsonParsingError as e:
          result = StoreLoadResult(
            ok: false,
            payload: newJNull(),
            error: some(makeStoreError(sekCorruptJson, "errCorruptJson", e.msg, path))
          )
          return
        let schemaErr = validateSchemaVersion(parsed, expectedSchemaVersion, path)
        if schemaErr.isSome:
          result = StoreLoadResult(ok: false, payload: newJNull(), error: schemaErr)
          return
        result = StoreLoadResult(ok: true, payload: canonicalJson(parsed), error: none(StoreError))
      except CatchableError as e:
        result = StoreLoadResult(
          ok: false,
          payload: newJNull(),
          error: some(makeStoreError(sekIo, "errStoreReadFailed", e.msg, path))
        )
    ,
    exists: proc(path: string): bool {.gcsafe.} =
      if st.initError.isSome:
        result = false
        return
      let pathRes = resolveSafePath(st.absRoot, path)
      if pathRes.error.isSome:
        result = false
        return
      try:
        result = fileExists(pathRes.fullPath) and not symlinkExists(pathRes.fullPath)
      except CatchableError:
        result = false
    ,
    listKeys: proc(): StoreListResult {.gcsafe.} =
      if st.initError.isSome:
        result = StoreListResult(ok: false, keys: @[], error: st.initError)
        return
      try:
        if fileExists(st.absRoot) or symlinkExists(st.absRoot):
          result = StoreListResult(
            ok: false,
            keys: @[],
            error: some(makeStoreError(sekIo, "errInvalidStoreRoot", "Store rootDir cannot be a file or symlink"))
          )
          return
        if not dirExists(st.absRoot):
          result = StoreListResult(ok: true, keys: @[], error: none(StoreError))
          return
        var keys: seq[string] = @[]
        walkRelKeys(st.absRoot, "", keys)
        sort(keys)
        result = StoreListResult(ok: true, keys: keys, error: none(StoreError))
      except CatchableError as e:
        result = StoreListResult(
          ok: false,
          keys: @[],
          error: some(makeStoreError(sekIo, "errStoreListFailed", e.msg))
        )
    ,
    deleteKey: proc(path: string): StoreOpResult {.gcsafe.} =
      if st.initError.isSome:
        result = StoreOpResult(ok: false, error: st.initError)
        return
      let pathRes = resolveSafePath(st.absRoot, path)
      if pathRes.error.isSome:
        result = StoreOpResult(ok: false, error: pathRes.error)
        return
      let fullPath = pathRes.fullPath
      try:
        if dirExists(fullPath):
          result = StoreOpResult(
            ok: false,
            error: some(makeStoreError(sekInvalidKey, "errTargetIsDirectory", "Target store key is a directory", path))
          )
          return
        if not fileExists(fullPath):
          result = StoreOpResult(
            ok: false,
            error: some(makeStoreError(sekNotFound, "errStoreNotFound", "Store key not found", path))
          )
          return
        removeFile(fullPath)
        result = StoreOpResult(ok: true, error: none(StoreError))
      except CatchableError as e:
        result = StoreOpResult(
          ok: false,
          error: some(makeStoreError(sekIo, "errStoreDeleteFailed", e.msg, path))
        )
  )
