## Primitives OS atomiques et JSON canonique pour Store (C2.7, SI-11, R12, sans dépendance noyau).
import std/[json, algorithm, os, locks, atomics]
when defined(posix):
  import std/posix

type
  AtomicOpStatus* = enum
    aosOk, aosAlreadyExists, aosNotFound, aosConflict, aosCorruptJson, aosIo

var fallbackStoreLock: Lock
initLock(fallbackStoreLock)

proc nextGlobalTempSeq*(): int64 {.gcsafe.} =
  ## Retourne un identifiant séquentiel monotone thread-safe pour fichiers temporaires.
  var globalTempSeq {.global.}: Atomic[int64]
  {.cast(gcsafe).}:
    result = globalTempSeq.fetchAdd(1'i64, moRelaxed) + 1'i64

proc canonicalJson*(n: JsonNode): JsonNode =
  ## Retourne une copie JSON dont toutes les clés d'objet sont triées récursivement (R12).
  if n.isNil:
    result = newJNull()
  else:
    case n.kind
    of JNull: result = newJNull()
    of JBool: result = newJBool(n.getBool())
    of JInt: result = newJInt(n.getBiggestInt())
    of JFloat: result = newJFloat(n.getFloat())
    of JString: result = newJString(n.getStr())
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

proc writeTempJsonFile*(parent, tmpName, content: string): string =
  ## Écrit, flush et ferme un fichier temporaire dans parent.
  let tmpPath = parent / tmpName
  var f = open(tmpPath, fmWrite)
  try:
    write(f, content)
    flushFile(f)
  finally:
    close(f)
  result = tmpPath

proc tryLinkExclusive(tmpPath, fullPath: string): tuple[ok: bool, alreadyExists: bool, errMsg: string] =
  when defined(posix):
    let rc = posix.link(cstring(tmpPath), cstring(fullPath))
    if rc == 0:
      result = (true, false, "")
    else:
      let errNo = posix.errno
      if errNo == posix.EEXIST:
        result = (false, true, "Target already exists")
      else:
        result = (false, false, $posix.strerror(errNo))
  else:
    acquire(fallbackStoreLock)
    try:
      if fileExists(fullPath) or dirExists(fullPath):
        result = (false, true, "Target already exists")
      else:
        moveFile(tmpPath, fullPath)
        result = (true, false, "")
    finally:
      release(fallbackStoreLock)

proc acquireKeyLockfile(lockPath: string): tuple[ok: bool, errMsg: string] =
  when defined(posix):
    for attempt in 0 ..< 500:
      let fd = posix.open(cstring(lockPath), posix.O_WRONLY or posix.O_CREAT or posix.O_EXCL, Mode(0o600))
      if fd >= 0:
        discard posix.close(fd)
        result = (true, "")
        return
      let errNo = posix.errno
      if errNo != posix.EEXIST:
        result = (false, $posix.strerror(errNo))
        return
      if attempt < 499:
        sleep(1)
    result = (false, "Timed out waiting for store key lockfile")
  else:
    discard lockPath
    acquire(fallbackStoreLock)
    result = (true, "")

proc releaseKeyLockfile(lockPath: string) =
  when defined(posix):
    discard tryRemoveFile(lockPath)
  else:
    discard lockPath
    release(fallbackStoreLock)

proc atomicSaveIfAbsent*(fullPath, serialized: string): tuple[status: AtomicOpStatus, errMsg: string] =
  ## Crée atomiquement fullPath uniquement s'il n'existe pas encore (C2.7).
  var tmpPath = ""
  try:
    let parent = parentDir(fullPath)
    let seqId = nextGlobalTempSeq()
    tmpPath = writeTempJsonFile(parent, ".nimgraph_tmp_" & $getCurrentProcessId() & "_" & $seqId, serialized)
    let linkRes = tryLinkExclusive(tmpPath, fullPath)
    if linkRes.ok:
      result = (aosOk, "")
    elif linkRes.alreadyExists:
      result = (aosAlreadyExists, "Store key already exists")
    else:
      result = (aosIo, linkRes.errMsg)
  except CatchableError as e:
    result = (aosIo, e.msg)
  finally:
    if tmpPath.len > 0:
      discard tryRemoveFile(tmpPath)

proc atomicCompareAndSwap*(fullPath, expectedCanon, newSerialized: string,
                           casLock: var Lock): tuple[status: AtomicOpStatus, errMsg: string] =
  ## Remplace atomiquement fullPath sous verrou exclusif si le contenu canonique correspond (C2.7).
  var tmpPath = ""
  acquire(casLock)
  try:
    let parent = parentDir(fullPath)
    let lockPath = fullPath & ".nimgraph_lock"
    let lockRes = acquireKeyLockfile(lockPath)
    if not lockRes.ok:
      result = (aosIo, lockRes.errMsg)
      return
    try:
      if not fileExists(fullPath):
        result = (aosNotFound, "Store key not found")
        return
      var parsed: JsonNode = nil
      try:
        parsed = parseJson(readFile(fullPath))
      except JsonParsingError as e:
        result = (aosCorruptJson, e.msg)
        return
      if toCanonicalJsonString(parsed) != expectedCanon:
        result = (aosConflict, "Store compare-and-swap mismatch")
        return
      let seqId = nextGlobalTempSeq()
      tmpPath = writeTempJsonFile(parent, ".nimgraph_tmp_" & $getCurrentProcessId() & "_" & $seqId, newSerialized)
      moveFile(tmpPath, fullPath)
      tmpPath = ""
      result = (aosOk, "")
    finally:
      if tmpPath.len > 0:
        discard tryRemoveFile(tmpPath)
      releaseKeyLockfile(lockPath)
  except CatchableError as e:
    result = (aosIo, e.msg)
  finally:
    release(casLock)

proc atomicDeleteIfMatch*(fullPath, expectedCanon: string,
                          casLock: var Lock): tuple[status: AtomicOpStatus, errMsg: string] =
  ## Supprime atomiquement fullPath sous verrou exclusif si le contenu canonique correspond (C2.7).
  acquire(casLock)
  try:
    let lockPath = fullPath & ".nimgraph_lock"
    let lockRes = acquireKeyLockfile(lockPath)
    if not lockRes.ok:
      result = (aosIo, lockRes.errMsg)
      return
    try:
      if not fileExists(fullPath):
        result = (aosNotFound, "Store key not found")
        return
      var parsed: JsonNode = nil
      try:
        parsed = parseJson(readFile(fullPath))
      except JsonParsingError as e:
        result = (aosCorruptJson, e.msg)
        return
      if toCanonicalJsonString(parsed) != expectedCanon:
        result = (aosConflict, "Store delete condition mismatch")
        return
      removeFile(fullPath)
      result = (aosOk, "")
    finally:
      releaseKeyLockfile(lockPath)
  except CatchableError as e:
    result = (aosIo, e.msg)
  finally:
    release(casLock)
