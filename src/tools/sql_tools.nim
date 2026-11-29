# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Outils de vérification SQLite3 en lecture seule via std/dynlib sur libsqlite3.so.0 (SPEC 8.3, R12, R21).
import std/[algorithm, dynlib, json, math, os, strutils]
import ./types

const
  SQLITE_OK = 0.cint
  SQLITE_ROW = 100.cint
  SQLITE_DONE = 101.cint

  SQLITE_INTEGER = 1.cint
  SQLITE_FLOAT = 2.cint
  SQLITE_TEXT = 3.cint
  SQLITE_BLOB = 4.cint
  SQLITE_NULL = 5.cint

  SQLITE_OPEN_READONLY = 0x00000001.cint
  SQLITE_OPEN_READWRITE = 0x00000002.cint
  SQLITE_OPEN_CREATE = 0x00000004.cint
  SQLITE_OPEN_MEMORY = 0x00000080.cint

  DefaultMaxQueryRows = 1000
  MaxQueryRowsCap = 10_000

type
  Sqlite3OpenV2 = proc(filename: cstring, ppDb: ptr pointer, flags: cint, zVfs: cstring): cint {.cdecl, gcsafe.}
  Sqlite3CloseV2 = proc(db: pointer): cint {.cdecl, gcsafe.}
  Sqlite3BusyTimeout = proc(db: pointer, ms: cint): cint {.cdecl, gcsafe.}
  Sqlite3Errmsg = proc(db: pointer): cstring {.cdecl, gcsafe.}
  Sqlite3PrepareV2 = proc(db: pointer, zSql: cstring, nByte: cint, ppStmt: ptr pointer, pzTail: ptr cstring): cint {.cdecl, gcsafe.}
  Sqlite3Step = proc(stmt: pointer): cint {.cdecl, gcsafe.}
  Sqlite3Finalize = proc(stmt: pointer): cint {.cdecl, gcsafe.}
  Sqlite3ColumnCount = proc(stmt: pointer): cint {.cdecl, gcsafe.}
  Sqlite3ColumnName = proc(stmt: pointer, iCol: cint): cstring {.cdecl, gcsafe.}
  Sqlite3ColumnType = proc(stmt: pointer, iCol: cint): cint {.cdecl, gcsafe.}
  Sqlite3ColumnInt64 = proc(stmt: pointer, iCol: cint): int64 {.cdecl, gcsafe.}
  Sqlite3ColumnDouble = proc(stmt: pointer, iCol: cint): cdouble {.cdecl, gcsafe.}
  Sqlite3ColumnText = proc(stmt: pointer, iCol: cint): cstring {.cdecl, gcsafe.}
  Sqlite3ColumnBytes = proc(stmt: pointer, iCol: cint): cint {.cdecl, gcsafe.}
  Sqlite3StmtReadonly = proc(stmt: pointer): cint {.cdecl, gcsafe.}
  Sqlite3Libversion = proc(): cstring {.cdecl, gcsafe.}

  SqliteApi = object
    lib: LibHandle
    openV2: Sqlite3OpenV2
    closeV2: Sqlite3CloseV2
    busyTimeout: Sqlite3BusyTimeout
    errmsg: Sqlite3Errmsg
    prepareV2: Sqlite3PrepareV2
    step: Sqlite3Step
    finalize: Sqlite3Finalize
    colCount: Sqlite3ColumnCount
    colName: Sqlite3ColumnName
    colType: Sqlite3ColumnType
    colInt64: Sqlite3ColumnInt64
    colDouble: Sqlite3ColumnDouble
    colText: Sqlite3ColumnText
    colBytes: Sqlite3ColumnBytes
    stmtReadonly: Sqlite3StmtReadonly
    libversion: Sqlite3Libversion

proc loadSqliteApi(): tuple[ok: bool, api: SqliteApi, error: string] =
  var lib = loadLib("libsqlite3.so.0")
  if lib.isNil:
    lib = loadLib("libsqlite3.so")
  if lib.isNil:
    return (false, SqliteApi(), "Failed to load libsqlite3.so.0 via dynlib")

  template bindSym(field: untyped, symName: string, T: typedesc) =
    let p = symAddr(lib, symName)
    if p.isNil:
      unloadLib(lib)
      return (false, SqliteApi(), "Missing SQLite symbol: " & symName)
    api.field = cast[T](p)

  var api = SqliteApi(lib: lib)
  bindSym(openV2, "sqlite3_open_v2", Sqlite3OpenV2)
  bindSym(closeV2, "sqlite3_close_v2", Sqlite3CloseV2)
  bindSym(busyTimeout, "sqlite3_busy_timeout", Sqlite3BusyTimeout)
  bindSym(errmsg, "sqlite3_errmsg", Sqlite3Errmsg)
  bindSym(prepareV2, "sqlite3_prepare_v2", Sqlite3PrepareV2)
  bindSym(step, "sqlite3_step", Sqlite3Step)
  bindSym(finalize, "sqlite3_finalize", Sqlite3Finalize)
  bindSym(colCount, "sqlite3_column_count", Sqlite3ColumnCount)
  bindSym(colName, "sqlite3_column_name", Sqlite3ColumnName)
  bindSym(colType, "sqlite3_column_type", Sqlite3ColumnType)
  bindSym(colInt64, "sqlite3_column_int64", Sqlite3ColumnInt64)
  bindSym(colDouble, "sqlite3_column_double", Sqlite3ColumnDouble)
  bindSym(colText, "sqlite3_column_text", Sqlite3ColumnText)
  bindSym(colBytes, "sqlite3_column_bytes", Sqlite3ColumnBytes)
  bindSym(stmtReadonly, "sqlite3_stmt_readonly", Sqlite3StmtReadonly)
  bindSym(libversion, "sqlite3_libversion", Sqlite3Libversion)
  result = (true, api, "")

proc sqliteErrMsg(api: SqliteApi, db: pointer): string =
  if db.isNil or api.errmsg.isNil:
    return "unknown sqlite error"
  let msg = api.errmsg(db)
  if msg.isNil:
    return "unknown sqlite error"
  result = $msg

type
  SqlTokenKind = enum
    stkWord
    stkString
    stkSemi
    stkEquals
    stkOther

  SqlToken = object
    kind: SqlTokenKind
    text: string

proc tokenizeSql(sql: string): tuple[ok: bool, tokens: seq[SqlToken], error: string] =
  var tokens: seq[SqlToken] = @[]
  var i = 0
  while i < sql.len:
    let ch = sql[i]
    if ch in {' ', '\t', '\r', '\n', '\f', '\v'}:
      i = i + 1
      continue
    # Commentaire -- ...
    if ch == '-' and i + 1 < sql.len and sql[i + 1] == '-':
      i = i + 2
      while i < sql.len and sql[i] != '\n':
        i = i + 1
      continue
    # Commentaire /* ... */
    if ch == '/' and i + 1 < sql.len and sql[i + 1] == '*':
      let endIdx = sql.find("*/", i + 2)
      if endIdx < 0:
        return (false, @[], "Unterminated SQL block comment")
      i = endIdx + 2
      continue
    # Chaînes / identifiants quotés
    if ch in {'\'', '"', '`'}:
      let quote = ch
      var j = i + 1
      var closed = false
      while j < sql.len:
        if sql[j] == quote:
          if j + 1 < sql.len and sql[j + 1] == quote:
            j = j + 2
            continue
          closed = true
          j = j + 1
          break
        j = j + 1
      if not closed:
        return (false, @[], "Unterminated SQL quoted literal")
      tokens.add(SqlToken(kind: stkString, text: sql[i ..< j]))
      i = j
      continue
    if ch == '[':
      let endBr = sql.find(']', i + 1)
      if endBr < 0:
        return (false, @[], "Unterminated SQL bracketed identifier")
      tokens.add(SqlToken(kind: stkString, text: sql[i .. endBr]))
      i = endBr + 1
      continue
    if ch == ';':
      tokens.add(SqlToken(kind: stkSemi, text: ";"))
      i = i + 1
      continue
    if ch == '=':
      tokens.add(SqlToken(kind: stkEquals, text: "="))
      i = i + 1
      continue
    if ch in {'A'..'Z', 'a'..'z', '_'}:
      var j = i + 1
      while j < sql.len and sql[j] in {'A'..'Z', 'a'..'z', '0'..'9', '_'}:
        j = j + 1
      tokens.add(SqlToken(kind: stkWord, text: sql[i ..< j].toUpperAscii()))
      i = j
      continue
    tokens.add(SqlToken(kind: stkOther, text: $ch))
    i = i + 1
  result = (true, tokens, "")

proc validateReadOnlySql*(sql: string): tuple[ok: bool, error: string] =
  ## Valide lexicalement qu'une requête SQL est une unique instruction en lecture seule.
  if sql.strip().len == 0:
    return (false, "Empty SQL query")
  let tokRes = tokenizeSql(sql)
  if not tokRes.ok:
    return (false, tokRes.error)
  let tokens = tokRes.tokens
  if tokens.len == 0:
    return (false, "Empty SQL query")

  for idx, tok in tokens:
    if tok.kind == stkSemi and idx < tokens.len - 1:
      return (false, "Multi-statement SQL rejected by read-only guard")

  if tokens[0].kind != stkWord or tokens[0].text notin ["SELECT", "WITH", "PRAGMA", "EXPLAIN"]:
    return (false, "Only SELECT/WITH/PRAGMA/EXPLAIN read-only queries allowed")

  const ForbiddenKeywords = [
    "INSERT", "UPDATE", "DELETE", "DROP", "ALTER", "CREATE", "REPLACE",
    "ATTACH", "DETACH", "VACUUM", "REINDEX", "BEGIN", "COMMIT", "ROLLBACK",
    "SAVEPOINT", "RELEASE", "ANALYZE", "TRIGGER"
  ]

  # Liste blanche explicite des PRAGMA strictement en lecture seule (aucun PRAGMA mutant autorisé)
  const ReadOnlyPragmas = [
    "TABLE_INFO", "TABLE_XINFO", "INDEX_LIST", "INDEX_INFO", "INDEX_XINFO",
    "FOREIGN_KEY_LIST", "FOREIGN_KEY_CHECK", "INTEGRITY_CHECK", "QUICK_CHECK",
    "COMPILE_OPTIONS", "DATABASE_LIST", "COLLATION_LIST", "FUNCTION_LIST",
    "MODULE_LIST", "PRAGMA_LIST", "TABLE_LIST"
  ]

  let isPragma = tokens[0].text == "PRAGMA"
  let isExplain = tokens[0].text == "EXPLAIN"
  for idx, tok in tokens:
    if tok.kind == stkWord and tok.text in ForbiddenKeywords:
      return (false, "Write/DDL SQL keyword '" & tok.text & "' rejected by read-only guard")
    if isPragma and idx > 0 and tok.kind == stkEquals:
      return (false, "PRAGMA assignment rejected by read-only guard")
    if isExplain and idx > 0 and tok.kind == stkWord and tok.text == "PRAGMA":
      return (false, "EXPLAIN PRAGMA rejected by read-only guard")

  if isPragma:
    let limitIdx = if tokens[^1].kind == stkSemi: tokens.len - 1 else: tokens.len
    if limitIdx < 2 or tokens[1].kind != stkWord:
      return (false, "Invalid or quoted PRAGMA syntax rejected by read-only guard")
    var pragmaName = tokens[1].text
    var argStart = 2
    if limitIdx >= 4 and tokens[2].kind == stkOther and tokens[2].text == ".":
      if tokens[3].kind != stkWord:
        return (false, "Invalid qualified PRAGMA syntax rejected by read-only guard")
      pragmaName = tokens[3].text
      argStart = 4
    if pragmaName notin ReadOnlyPragmas:
      return (false, "PRAGMA '" & pragmaName & "' is not in the read-only PRAGMA allowlist")
    if argStart < limitIdx:
      if tokens[argStart].kind != stkOther or tokens[argStart].text != "(":
        return (false, "PRAGMA arguments must be parenthesized for allowlisted PRAGMA")
      var depth = 0
      var closedAt = -1
      for j in argStart ..< limitIdx:
        if tokens[j].kind == stkOther and tokens[j].text == "(":
          depth = depth + 1
        elif tokens[j].kind == stkOther and tokens[j].text == ")":
          depth = depth - 1
          if depth == 0:
            closedAt = j
            break
          elif depth < 0:
            return (false, "Unbalanced parentheses in PRAGMA")
      if closedAt != limitIdx - 1:
        return (false, "Unexpected trailing tokens in PRAGMA statement")

  result = (true, "")

proc hasTrailingSqlTokens(tailCStr: cstring): bool =
  if tailCStr.isNil:
    return false
  let tailStr = $tailCStr
  if tailStr.strip().len == 0:
    return false
  let tokRes = tokenizeSql(tailStr)
  if not tokRes.ok:
    return true
  for t in tokRes.tokens:
    if t.kind != stkSemi:
      return true
  result = false

proc extractColJson(api: SqliteApi, stmt: pointer, colIdx: cint): tuple[ok: bool, val: JsonNode, error: string] =
  let ctype = api.colType(stmt, colIdx)
  case ctype
  of SQLITE_INTEGER:
    result = (true, newJInt(api.colInt64(stmt, colIdx)), "")
  of SQLITE_FLOAT:
    let f = float(api.colDouble(stmt, colIdx))
    let cls = classify(f)
    if cls in {fcNan, fcInf, fcNegInf}:
      result = (false, newJNull(), "Non-finite SQLite float value (NaN/Inf) is not valid JSON")
    else:
      result = (true, newJFloat(f), "")
  of SQLITE_TEXT:
    let nBytes = int(api.colBytes(stmt, colIdx))
    let pText = api.colText(stmt, colIdx)
    if pText.isNil or nBytes <= 0:
      result = (true, newJString(""), "")
    else:
      var s = newString(nBytes)
      copyMem(addr s[0], pText, nBytes)
      result = (true, newJString(s), "")
  of SQLITE_NULL:
    result = (true, newJNull(), "")
  of SQLITE_BLOB:
    result = (true, newJString("<blob>"), "")
  else:
    result = (true, newJNull(), "")

proc execReadOnlyStmt(
  api: SqliteApi,
  db: pointer,
  sql: string,
  maxRows: int
): tuple[ok: bool, columns: seq[string], rows: seq[seq[JsonNode]], error: string] =
  let guardRes = validateReadOnlySql(sql)
  if not guardRes.ok:
    return (false, @[], @[], guardRes.error)

  var stmt: pointer = nil
  var tail: cstring = nil
  let prepRc = api.prepareV2(db, cstring(sql), cint(sql.len), addr stmt, addr tail)
  if prepRc != SQLITE_OK:
    if not stmt.isNil:
      discard api.finalize(stmt)
    return (false, @[], @[], "SQLite error: " & sqliteErrMsg(api, db))

  try:
    if hasTrailingSqlTokens(tail):
      return (false, @[], @[], "Multi-statement SQL rejected by engine tail guard")
    if stmt.isNil:
      return (false, @[], @[], "Empty SQL statement")
    if api.stmtReadonly(stmt) == 0:
      return (false, @[], @[], "Non-read-only SQL statement rejected by sqlite3_stmt_readonly")

    let colCount = int(api.colCount(stmt))
    var cols: seq[string] = @[]
    for c in 0 ..< colCount:
      let cname = api.colName(stmt, cint(c))
      cols.add(if cname.isNil: "col_" & $c else: $cname)

    var rows: seq[seq[JsonNode]] = @[]
    while true:
      let stepRc = api.step(stmt)
      if stepRc == SQLITE_ROW:
        if rows.len >= maxRows:
          break
        var rowVals: seq[JsonNode] = @[]
        for c in 0 ..< colCount:
          let colRes = extractColJson(api, stmt, cint(c))
          if not colRes.ok:
            return (false, @[], @[], colRes.error)
          rowVals.add(colRes.val)
        rows.add(rowVals)
      elif stepRc == SQLITE_DONE:
        break
      else:
        return (false, @[], @[], "SQLite error: " & sqliteErrMsg(api, db))

    result = (true, cols, rows, "")
  finally:
    if not stmt.isNil:
      discard api.finalize(stmt)

proc execSetupStatements(api: SqliteApi, db: pointer, setupNode: JsonNode): tuple[ok: bool, error: string] =
  var stmts: seq[string] = @[]
  if setupNode.kind == JString:
    stmts.add(setupNode.getStr())
  elif setupNode.kind == JArray:
    for item in setupNode:
      if item.kind != JString:
        return (false, "Argument 'setupSql' array elements must be strings")
      stmts.add(item.getStr())
  else:
    return (false, "Argument 'setupSql' must be a string or array of strings")

  for rawSql in stmts:
    var curPtr = cstring(rawSql)
    var remaining = rawSql.len
    while remaining > 0:
      var stmt: pointer = nil
      var tail: cstring = nil
      let rc = api.prepareV2(db, curPtr, cint(remaining), addr stmt, addr tail)
      if rc != SQLITE_OK:
        if not stmt.isNil:
          discard api.finalize(stmt)
        return (false, "SQLite setupSql error: " & sqliteErrMsg(api, db))
      if not stmt.isNil:
        while true:
          let sRc = api.step(stmt)
          if sRc == SQLITE_ROW:
            continue
          if sRc == SQLITE_DONE:
            break
          let msg = sqliteErrMsg(api, db)
          discard api.finalize(stmt)
          return (false, "SQLite setupSql error: " & msg)
        discard api.finalize(stmt)
      if tail.isNil:
        break
      let consumed = cast[int](tail) - cast[int](curPtr)
      if consumed <= 0:
        break
      remaining = remaining - consumed
      curPtr = tail
  result = (true, "")

proc openGuardedDatabase(
  api: SqliteApi,
  workspaceRoot: string,
  args: JsonNode
): tuple[ok: bool, db: pointer, error: string] =
  var dbArg = ":memory:"
  if not args.isNil and args.kind == JObject and args.hasKey("db") and args["db"].kind != JNull:
    if args["db"].kind != JString:
      return (false, nil, "Argument 'db' must be a string")
    dbArg = args["db"].getStr().strip()
    if dbArg.len == 0:
      return (false, nil, "Argument 'db' must not be empty")

  let hasSetup = (not args.isNil and args.kind == JObject and args.hasKey("setupSql") and args["setupSql"].kind != JNull)

  var target = ""
  var flags: cint = 0
  if dbArg == ":memory:":
    target = ":memory:"
    flags = SQLITE_OPEN_READWRITE or SQLITE_OPEN_CREATE or SQLITE_OPEN_MEMORY
  else:
    if dbArg.toLowerAscii().startsWith("file:"):
      return (false, nil, "SQLite URI 'file:' paths are forbidden")
    if hasSetup:
      return (false, nil, "Argument 'setupSql' is only allowed for ':memory:' databases")
    let resolved = resolveWorkspacePath(workspaceRoot, dbArg)
    if not resolved.ok:
      return (false, nil, resolved.error)
    if dirExists(resolved.path) or not fileExists(resolved.path):
      return (false, nil, "SQLite DB not found: " & dbArg)
    target = resolved.path
    flags = SQLITE_OPEN_READONLY

  var db: pointer = nil
  let openRc = api.openV2(cstring(target), addr db, flags, nil)
  if openRc != SQLITE_OK or db.isNil:
    let msg = if not db.isNil: sqliteErrMsg(api, db) else: "sqlite3_open_v2 failed"
    if not db.isNil:
      discard api.closeV2(db)
    return (false, nil, "Failed to open SQLite database: " & msg)

  discard api.busyTimeout(db, 1000.cint)

  if hasSetup:
    let setupRes = execSetupStatements(api, db, args["setupSql"])
    if not setupRes.ok:
      discard api.closeV2(db)
      return (false, nil, setupRes.error)

  result = (true, db, "")

proc isTruthyJson(v: JsonNode): bool =
  if v.isNil or v.kind == JNull:
    return false
  case v.kind
  of JNull:
    result = false
  of JBool:
    result = v.getBool()
  of JInt:
    result = v.getInt() != 0
  of JFloat:
    result = v.getFloat() != 0.0
  of JString:
    let s = v.getStr().strip().toLowerAscii()
    result = s.len > 0 and s != "0" and s != "false"
  of JArray, JObject:
    result = v.len > 0

proc jsonNumVal(v: JsonNode): tuple[ok: bool, val: float] =
  if v.isNil:
    return (false, 0.0)
  case v.kind
  of JInt:
    result = (true, float(v.getBiggestInt()))
  of JFloat:
    let f = v.getFloat()
    if classify(f) in {fcNan, fcInf, fcNegInf}:
      result = (false, 0.0)
    else:
      result = (true, f)
  else:
    result = (false, 0.0)

proc hasNonFiniteFloat(node: JsonNode): bool =
  if node.isNil:
    return false
  case node.kind
  of JFloat:
    let cls = classify(node.getFloat())
    result = cls in {fcNan, fcInf, fcNegInf}
  of JArray:
    for item in node.items:
      if hasNonFiniteFloat(item):
        return true
    result = false
  of JObject:
    for _, v in node.pairs:
      if hasNonFiniteFloat(v):
        return true
    result = false
  else:
    result = false

proc jsonValuesEqual(a, b: JsonNode): bool =
  if a.isNil or b.isNil:
    return a.isNil and b.isNil
  let na = jsonNumVal(a)
  let nb = jsonNumVal(b)
  if na.ok and nb.ok:
    return na.val == nb.val
  result = a == b

proc evaluateObjectAssertion(
  op: string,
  actual: JsonNode,
  expected: JsonNode,
  rowCount: int
): tuple[ok: bool, passed: bool, error: string] =
  case op
  of "eq":
    result = (true, jsonValuesEqual(actual, expected), "")
  of "ne":
    result = (true, not jsonValuesEqual(actual, expected), "")
  of "gt", "gte", "lt", "lte":
    let na = jsonNumVal(actual)
    let nb = jsonNumVal(expected)
    if na.ok and nb.ok:
      case op
      of "gt": return (true, na.val > nb.val, "")
      of "gte": return (true, na.val >= nb.val, "")
      of "lt": return (true, na.val < nb.val, "")
      of "lte": return (true, na.val <= nb.val, "")
      else: discard
    elif not actual.isNil and not expected.isNil and actual.kind == JString and expected.kind == JString:
      let sa = actual.getStr()
      let sb = expected.getStr()
      case op
      of "gt": return (true, sa > sb, "")
      of "gte": return (true, sa >= sb, "")
      of "lt": return (true, sa < sb, "")
      of "lte": return (true, sa <= sb, "")
      else: discard
    result = (true, false, "")
  of "truthy":
    result = (true, isTruthyJson(actual), "")
  of "nonEmpty":
    result = (true, rowCount > 0 and isTruthyJson(actual), "")
  else:
    result = (false, false, "Unsupported expectOp '" & op & "'")

proc quoteSqlIdent(ident: string): string =
  result = "\"" & ident.replace("\"", "\"\"") & "\""

proc registerSqlTools*(provider: var ToolProvider, workspaceRoot: string) =
  ## Enregistre les 3 outils SQLite3 en lecture seule (sql_schema, sql_query, sql_check).
  let wsRoot = workspaceRoot

  provider.registerTool(
    ToolSpec(
      name: "sql_schema",
      description: "Inspect SQLite tables, columns, and indexes in deterministic sorted order.",
      category: "sql",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "properties": {
          "db": {"type": "string"},
          "setupSql": {"type": "array", "items": {"type": "string"}}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      let apiRes = loadSqliteApi()
      if not apiRes.ok:
        return toolErr(apiRes.error)
      let api = apiRes.api
      defer: unloadLib(api.lib)

      let openRes = openGuardedDatabase(api, wsRoot, args)
      if not openRes.ok:
        return toolErr(openRes.error)
      let db = openRes.db
      defer: discard api.closeV2(db)

      let tblRes = execReadOnlyStmt(
        api,
        db,
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name;",
        MaxQueryRowsCap
      )
      if not tblRes.ok:
        return toolErr(tblRes.error)

      var tablesArr = newJArray()
      for row in tblRes.rows:
        if row.len == 0 or row[0].kind != JString:
          continue
        let tname = row[0].getStr()
        let qIdent = quoteSqlIdent(tname)

        let colRes = execReadOnlyStmt(api, db, "PRAGMA table_info(" & qIdent & ");", MaxQueryRowsCap)
        if not colRes.ok:
          return toolErr(colRes.error)
        var colsArr = newJArray()
        for cr in colRes.rows:
          if cr.len >= 6:
            colsArr.add(%*{
              "name": cr[1],
              "type": cr[2],
              "notnull": cr[3],
              "pk": cr[5]
            })

        let idxRes = execReadOnlyStmt(api, db, "PRAGMA index_list(" & qIdent & ");", MaxQueryRowsCap)
        if not idxRes.ok:
          return toolErr(idxRes.error)
        var idxItems: seq[tuple[name: string, unique: bool]] = @[]
        for ir in idxRes.rows:
          if ir.len >= 3 and ir[1].kind == JString:
            let uniq = (ir[2].kind == JInt and ir[2].getInt() != 0)
            idxItems.add((ir[1].getStr(), uniq))
        sort(idxItems, proc(a, b: tuple[name: string, unique: bool]): int =
          result = cmp(a.name, b.name)
        )
        var idxsArr = newJArray()
        for it in idxItems:
          idxsArr.add(%*{"name": it.name, "unique": it.unique})

        tablesArr.add(%*{
          "table": tname,
          "columns": colsArr,
          "indexes": idxsArr
        })

      result = toolOk(%*{"tables": tablesArr})
  )

  provider.registerTool(
    ToolSpec(
      name: "sql_query",
      description: "Execute a single read-only SELECT/WITH/PRAGMA/EXPLAIN SQLite query.",
      category: "sql",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "required": ["sql"],
        "properties": {
          "db": {"type": "string"},
          "sql": {"type": "string"},
          "maxRows": {"type": "integer", "minimum": 1},
          "setupSql": {"type": "array", "items": {"type": "string"}}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      if args.isNil or args.kind != JObject or not args.hasKey("sql") or args["sql"].kind != JString:
        return toolErr("Missing or invalid string argument 'sql'")
      let sqlStr = args["sql"].getStr()
      let guardRes = validateReadOnlySql(sqlStr)
      if not guardRes.ok:
        return toolErr(guardRes.error)

      var maxRows = DefaultMaxQueryRows
      if args.hasKey("maxRows") and args["maxRows"].kind != JNull:
        if args["maxRows"].kind != JInt:
          return toolErr("Argument 'maxRows' must be an integer")
        maxRows = args["maxRows"].getInt()
        if maxRows <= 0:
          return toolErr("Argument 'maxRows' must be > 0")
        maxRows = min(maxRows, MaxQueryRowsCap)

      let apiRes = loadSqliteApi()
      if not apiRes.ok:
        return toolErr(apiRes.error)
      let api = apiRes.api
      defer: unloadLib(api.lib)

      let openRes = openGuardedDatabase(api, wsRoot, args)
      if not openRes.ok:
        return toolErr(openRes.error)
      let db = openRes.db
      defer: discard api.closeV2(db)

      let qRes = execReadOnlyStmt(api, db, sqlStr, maxRows)
      if not qRes.ok:
        return toolErr(qRes.error)

      var colsArr = newJArray()
      for c in qRes.columns:
        colsArr.add(newJString(c))
      var rowsArr = newJArray()
      for r in qRes.rows:
        var rArr = newJArray()
        for cell in r:
          rArr.add(cell)
        rowsArr.add(rArr)

      result = toolOk(%*{
        "columns": colsArr,
        "rows": rowsArr,
        "rowCount": qRes.rows.len
      })
  )

  provider.registerTool(
    ToolSpec(
      name: "sql_check",
      description: "Run PRAGMA integrity_check and evaluate read-only SQL invariant assertions.",
      category: "sql",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "properties": {
          "db": {"type": "string"},
          "assertions": {"type": "array", "items": {"type": "string"}},
          "setupSql": {"type": "array", "items": {"type": "string"}}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      var assertions: seq[JsonNode] = @[]
      if not args.isNil and args.kind == JObject and args.hasKey("assertions") and args["assertions"].kind != JNull:
        if args["assertions"].kind != JArray:
          return toolErr("Argument 'assertions' must be an array")
        for item in args["assertions"]:
          assertions.add(item)

      let apiRes = loadSqliteApi()
      if not apiRes.ok:
        return toolErr(apiRes.error)
      let api = apiRes.api
      defer: unloadLib(api.lib)

      let openRes = openGuardedDatabase(api, wsRoot, args)
      if not openRes.ok:
        return toolErr(openRes.error)
      let db = openRes.db
      defer: discard api.closeV2(db)

      let icRes = execReadOnlyStmt(api, db, "PRAGMA integrity_check;", 16)
      if not icRes.ok:
        return toolErr(icRes.error)
      let icOk = (
        icRes.rows.len == 1 and
        icRes.rows[0].len == 1 and
        icRes.rows[0][0].kind == JString and
        icRes.rows[0][0].getStr().toLowerAscii() == "ok"
      )
      if not icOk:
        var icMsg = ""
        if icRes.rows.len > 0 and icRes.rows[0].len > 0:
          icMsg = $icRes.rows[0][0]
        return toolErr("PRAGMA integrity_check failed: " & icMsg, %*{"integrity": icMsg})

      var failures = newJArray()
      for idx, item in assertions:
        if item.kind == JString:
          let q = item.getStr()
          let aRes = execReadOnlyStmt(api, db, q, 2)
          if not aRes.ok:
            return toolErr("Assertion #" & $idx & " failed to execute: " & aRes.error)
          let val = if aRes.rows.len > 0 and aRes.rows[0].len > 0: aRes.rows[0][0] else: newJNull()
          if not isTruthyJson(val):
            failures.add(%*{
              "index": idx,
              "query": q,
              "result": val
            })
        elif item.kind == JObject:
          if not item.hasKey("query") or item["query"].kind != JString:
            return toolErr("Assertion object #" & $idx & " missing string field 'query'")
          let q = item["query"].getStr()
          let aName =
            if item.hasKey("name") and item["name"].kind == JString: item["name"].getStr()
            else: "assertion_" & $idx
          let op =
            if item.hasKey("expectOp") and item["expectOp"].kind == JString: item["expectOp"].getStr()
            else: "eq"
          let expected =
            if item.hasKey("expected"): item["expected"]
            else: newJNull()
          if op notin ["truthy", "nonEmpty"] and not item.hasKey("expected"):
            return toolErr("Assertion object #" & $idx & " missing field 'expected'")
          if hasNonFiniteFloat(expected):
            return toolErr("Assertion '" & aName & "' invalid: non-finite float (NaN/Inf) in 'expected' is not valid JSON")

          let aRes = execReadOnlyStmt(api, db, q, 2)
          if not aRes.ok:
            return toolErr("Assertion '" & aName & "' failed to execute: " & aRes.error)
          let val = if aRes.rows.len > 0 and aRes.rows[0].len > 0: aRes.rows[0][0] else: newJNull()
          let evalRes = evaluateObjectAssertion(op, val, expected, aRes.rows.len)
          if not evalRes.ok:
            return toolErr("Assertion '" & aName & "' invalid: " & evalRes.error)
          if not evalRes.passed:
            failures.add(%*{
              "index": idx,
              "name": aName,
              "query": q,
              "expectOp": op,
              "expected": expected,
              "result": val
            })
        else:
          return toolErr("Assertion #" & $idx & " must be a SQL string or assertion object")

      if failures.len > 0:
        return toolErr(
          "SQL invariant assertion failed",
          %*{"integrity": "ok", "failures": failures}
        )

      result = toolOk(%*{
        "integrity": "ok",
        "assertionsPassed": assertions.len
      })
  )
