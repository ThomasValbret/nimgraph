import std/[json, os, strutils, streams, parsecsv, sequtils]
import posix

const sqlLib = "libsqlite3.so.0"
proc sqlite3_open_v2(filename: cstring, db: ptr pointer, flags: cint, vfs: cstring): cint {.cdecl, importc, dynlib: sqlLib.}
proc sqlite3_close(db: pointer): cint {.cdecl, importc, dynlib: sqlLib.}
proc sqlite3_exec(db: pointer, sql: cstring, callback: pointer, context: pointer, error: ptr cstring): cint {.cdecl, importc, dynlib: sqlLib.}
proc sqlite3_errmsg(db: pointer): cstring {.cdecl, importc, dynlib: sqlLib.}
proc sqlite3_prepare_v2(db: pointer, sql: cstring, size: cint, stmt: ptr pointer, tail: pointer): cint {.cdecl, importc, dynlib: sqlLib.}
proc sqlite3_step(stmt: pointer): cint {.cdecl, importc, dynlib: sqlLib.}
proc sqlite3_column_text(stmt: pointer, col: cint): cstring {.cdecl, importc, dynlib: sqlLib.}
proc sqlite3_finalize(stmt: pointer): cint {.cdecl, importc, dynlib: sqlLib.}

proc quoteText(s: string): string =
  result = "'" & s.replace("'", "''") & "'"
proc runSql(db: pointer, sql: string) =
  if sqlite3_exec(db, sql.cstring, nil, nil, nil) != 0:
    raise newException(ValueError, $sqlite3_errmsg(db))
proc openDb(path: string): pointer =
  var db: pointer
  if sqlite3_open_v2(path.cstring, addr db, 6, nil) != 0:
    let msg = if db == nil: "SQLite indisponible" else: $sqlite3_errmsg(db)
    if db != nil: discard sqlite3_close(db)
    raise newException(ValueError, msg)
  result = db
proc required(j: JsonNode, key: string, maximum: int): string =
  if not j.hasKey(key) or j[key].kind != JString:
    raise newException(ValueError, "Champ manquant : " & key)
  result = j[key].getStr
  if result.len == 0 or result.len > maximum or '\0' in result:
    raise newException(ValueError, "Champ invalide : " & key)
proc memoryPath(): string =
  let root = getEnv("XDG_DATA_HOME", getHomeDir() / ".local" / "share") / "sylve"
  createDir(root)
  setFilePermissions(root, {fpUserRead, fpUserWrite, fpUserExec})
  result = root / "conversations.sqlite3"
proc memory(j: JsonNode): JsonNode =
  let graph = required(j, "graph", 160)
  let mode = required(j, "mode", 16)
  if mode notin ["live", "mock"]: raise newException(ValueError, "Mode invalide")
  let path = memoryPath()
  let db = openDb(path)
  setFilePermissions(path, {fpUserRead, fpUserWrite})
  defer: discard sqlite3_close(db)
  runSql(db, "CREATE TABLE IF NOT EXISTS turns (graph TEXT NOT NULL, mode TEXT NOT NULL, number INTEGER NOT NULL, messages TEXT NOT NULL, PRIMARY KEY(graph,mode,number));")
  let op = required(j, "op", 32)
  if op == "append":
    if not j.hasKey("messages") or j["messages"].kind != JArray or j["messages"].len == 0 or ($j["messages"]).len > 200000:
      raise newException(ValueError, "Messages invalides")
    let g = quoteText(graph); let m = quoteText(mode)
    runSql(db, "BEGIN IMMEDIATE;")
    try:
      runSql(db, "INSERT INTO turns SELECT " & g & "," & m & ",COALESCE(MAX(number),0)+1," & quoteText($j["messages"]) & " FROM turns WHERE graph=" & g & " AND mode=" & m & ";")
      runSql(db, "COMMIT;")
    except CatchableError:
      try: runSql(db, "ROLLBACK;")
      except CatchableError: discard
      raise
  elif op == "clear":
    runSql(db, "DELETE FROM turns WHERE graph=" & quoteText(graph) & " AND mode=" & quoteText(mode) & ";")
  elif op != "load": raise newException(ValueError, "Opération inconnue")
  var stmt: pointer
  let sql = "SELECT number,messages FROM turns WHERE graph=" & quoteText(graph) & " AND mode=" & quoteText(mode) & " ORDER BY number DESC LIMIT 100;"
  if sqlite3_prepare_v2(db, sql.cstring, -1, addr stmt, nil) != 0: raise newException(ValueError, $sqlite3_errmsg(db))
  defer: discard sqlite3_finalize(stmt)
  var rows = newJArray()
  while sqlite3_step(stmt) == 100:
    rows.add(%*{"number": parseInt($sqlite3_column_text(stmt, 0)), "messages": parseJson($sqlite3_column_text(stmt, 1))})
  var ordered = newJArray()
  for i in countdown(rows.len - 1, 0): ordered.add(rows[i])
  result = %*{"turns": ordered}
proc importCsv(j: JsonNode): JsonNode =
  let title = required(j, "name", 80)
  if title in [".", ".."] or title.anyIt(not (it.isAlphaNumeric or it in {'-', '_'})):
    raise newException(ValueError, "Nom : lettres ASCII, chiffres, tirets uniquement")
  let content = required(j, "csv", 4_000_000)
  let delimiter = if j.hasKey("separator") and j["separator"].kind == JString and j["separator"].getStr == ";": ';' else: ','
  let base = getEnv("XDG_DATA_HOME", getHomeDir() / ".local" / "share") / "sylve" / "databases"
  createDir(base)
  let target = base / (title & ".sqlite3")
  if fileExists(target) or symlinkExists(target): raise newException(ValueError, "Une base porte déjà ce nom")
  var parser: CsvParser
  let stream = newStringStream(content)
  open(parser, stream, "document.csv", separator=delimiter)
  defer: close(parser)
  if not readRow(parser): raise newException(ValueError, "Document vide")
  let headers = parser.row
  if headers.len == 0 or headers.len > 100: raise newException(ValueError, "Nombre de colonnes invalide")
  var names: seq[string] = @[]
  for i, h in headers:
    let name = h.strip
    if name.len == 0 or name.len > 120 or '\0' in name: raise newException(ValueError, "Nom de colonne invalide")
    for old in names:
      if old.toLowerAscii == name.toLowerAscii: raise newException(ValueError, "Colonnes en double")
    names.add(name)
  let fd = posix.open(target.cstring, O_WRONLY or O_CREAT or O_EXCL, Mode(0o600))
  if fd < 0: raise newException(ValueError, "Impossible de créer la base ; elle existe peut-être déjà")
  discard posix.close(fd)
  var db: pointer
  try: db = openDb(target)
  except CatchableError:
    removeFile(target)
    raise
  var ok = false
  defer:
    discard sqlite3_close(db)
    if not ok and fileExists(target): removeFile(target)
  var cols: seq[string] = @[]
  for name in names: cols.add('"' & name.replace("\"", "\"\"") & "\" TEXT")
  runSql(db, "BEGIN IMMEDIATE; CREATE TABLE document (" & cols.join(",") & ");")
  var count = 0
  while readRow(parser):
    if parser.row.len != names.len: raise newException(ValueError, "Nombre de colonnes incohérent à la ligne " & $(count+2))
    if count >= 20000: raise newException(ValueError, "Document trop long")
    var values: seq[string] = @[]
    for value in parser.row:
      if '\0' in value: raise newException(ValueError, "Caractère nul interdit")
      values.add(quoteText(value))
    runSql(db, "INSERT INTO document VALUES (" & values.join(",") & ");")
    inc count
  runSql(db, "COMMIT;")
  ok = true
  result = %*{"path": target, "rows": count, "columns": names}
try:
  let input = stdin.readAll()
  if input.len > 5_000_000: raise newException(ValueError, "Requête trop volumineuse")
  let j = parseJson(input)
  if j.kind != JObject: raise newException(ValueError, "Requête invalide")
  let operation = required(j, "op", 32)
  let output = if operation == "import_csv": importCsv(j) else: memory(j)
  stdout.writeLine($( %*{"ok": true, "result": output} ))
except CatchableError as e:
  stdout.writeLine($( %*{"ok": false, "error": e.msg} ))
  quit(1)
