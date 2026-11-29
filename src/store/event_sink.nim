## Écriture et lecture NDJSON thread-safe sur disque sans dépendance noyau (C6, R2, D6, BR-10).
import std/[os, locks, strutils]

type
  NdjsonFileWriter* = ref object
    lock: Lock
    path: string
    file: File
    opened: bool
    closed: bool

proc openNdjsonWriter*(path: string, append: bool = false):
    tuple[ok: bool, writer: NdjsonFileWriter, errCode: string, errMsg: string] =
  ## Ouvre un fichier NDJSON en écriture ou ajout avec échec fermé si le dossier est absent ou non inscriptible.
  if path.strip().len == 0:
    result = (false, nil, "errInvalidEventSinkPath", "NDJSON output path must not be empty")
    return
  var absPath = ""
  try:
    absPath = normalizedPath(absolutePath(path))
  except CatchableError as e:
    result = (false, nil, "errInvalidEventSinkPath", "Invalid NDJSON path '" & path & "': " & e.msg)
    return

  let parent = parentDir(absPath)
  if parent.len == 0 or not dirExists(parent):
    result = (false, nil, "errEventSinkDirMissing",
      "NDJSON destination directory does not exist: " & parent)
    return
  try:
    if dirExists(absPath) or symlinkExists(absPath):
      result = (false, nil, "errInvalidEventSinkPath",
        "NDJSON destination cannot be a directory or symlink: " & path)
      return
  except CatchableError as e:
    result = (false, nil, "errEventSinkIoFailed",
      "Failed checking NDJSON destination '" & path & "': " & e.msg)
    return

  let mode = if append and fileExists(absPath): fmAppend else: fmWrite
  var f: File
  try:
    f = open(absPath, mode)
  except CatchableError as e:
    result = (false, nil, "errEventSinkOpenFailed",
      "Failed to open NDJSON file '" & path & "': " & e.msg)
    return

  var w = NdjsonFileWriter(
    path: absPath,
    file: f,
    opened: true,
    closed: false
  )
  initLock(w.lock)
  result = (true, w, "", "")

proc writeLine*(w: NdjsonFileWriter, line: string):
    tuple[ok: bool, errCode: string, errMsg: string] {.gcsafe.} =
  ## Écrit et flush une ligne NDJSON unique sous verrou exclusif.
  if w.isNil:
    result = (false, "errEventSinkNotOpen", "NdjsonFileWriter is nil")
    return
  if '\n' in line or '\r' in line:
    result = (false, "errInvalidNdjsonLine", "NDJSON line must not contain newline characters")
    return
  acquire(w.lock)
  try:
    if not w.opened or w.closed:
      result = (false, "errEventSinkClosed", "NdjsonFileWriter is closed")
      return
    try:
      write(w.file, line & "\n")
      flushFile(w.file)
      result = (true, "", "")
    except CatchableError as e:
      result = (false, "errEventSinkWriteFailed",
        "Failed writing NDJSON line to '" & w.path & "': " & e.msg)
  finally:
    release(w.lock)

proc close*(w: NdjsonFileWriter) {.gcsafe.} =
  ## Flush et ferme proprement le flux NDJSON sous verrou exclusif.
  if w.isNil:
    return
  acquire(w.lock)
  try:
    if w.opened and not w.closed:
      try:
        flushFile(w.file)
      except CatchableError:
        discard
      try:
        close(w.file)
      except CatchableError:
        discard
      w.closed = true
      w.opened = false
  finally:
    release(w.lock)

proc readNdjsonFile*(path: string): tuple[ok: bool, content: string, errMsg: string] =
  ## Lit le contenu complet d'un fichier NDJSON en échec fermé.
  if path.strip().len == 0:
    result = (false, "", "NDJSON file path must not be empty")
    return
  try:
    if not fileExists(path) or dirExists(path):
      result = (false, "", "NDJSON file not found: " & path)
      return
    result = (true, readFile(path), "")
  except CatchableError as e:
    result = (false, "", "Failed reading NDJSON file '" & path & "': " & e.msg)
