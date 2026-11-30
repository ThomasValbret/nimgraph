## Suite de tests hors-ligne des outils SQLite3 en lecture seule via std/dynlib (T10, R2, R12, R21).
import std/[unittest, dynlib, json, os, strutils]
import tools/[types, provider]

when compileOption("threads"):
  type
    SqlWorkerArg = object
      prov: ToolProvider
      dbName: string
      ok: bool

  proc sqlWorker(arg: ptr SqlWorkerArg) {.thread.} =
    let res = arg[].prov.run("sql_query", %*{
      "db": arg[].dbName,
      "sql": "SELECT id, name FROM users ORDER BY id"
    })
    arg[].ok = res.ok and res.output["rows"].len == 2

proc makeTempRoot(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_sql_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

proc seedRealSqliteFile(dbPath: string, sqlScript: string) =
  type
    OpenFn = proc(filename: cstring, ppDb: ptr pointer, flags: cint, zVfs: cstring): cint {.cdecl, gcsafe.}
    ExecFn = proc(db: pointer, sql: cstring, cb: pointer, arg: pointer, errmsg: ptr cstring): cint {.cdecl, gcsafe.}
    CloseFn = proc(db: pointer): cint {.cdecl, gcsafe.}

  let lib = loadLib("libsqlite3.so.0")
  doAssert not lib.isNil, "libsqlite3.so.0 must be installed on host"
  defer: unloadLib(lib)
  let openFn = cast[OpenFn](symAddr(lib, "sqlite3_open_v2"))
  let execFn = cast[ExecFn](symAddr(lib, "sqlite3_exec"))
  let closeFn = cast[CloseFn](symAddr(lib, "sqlite3_close_v2"))
  var db: pointer = nil
  doAssert openFn(cstring(dbPath), addr db, 0x00000006.cint, nil) == 0.cint
  defer: discard closeFn(db)
  if sqlScript.len > 0:
    var errMsg: cstring = nil
    let rc = execFn(db, cstring(sqlScript), nil, nil, addr errMsg)
    doAssert rc == 0.cint, (if errMsg.isNil: "sqlite3_exec failed" else: $errMsg)

suite "Tools SQL (T10, R2, R12, R21)":
  test "T1/D7: static audit of zero forbidden imports and zero inheritance in sql_tools":
    const sqlFiles = [
      staticRead("../src/tools/sql_tools.nim"),
      staticRead("../src/tools/sql_sqlite.nim")
    ]
    for sqlSrc in sqlFiles:
      for pat in ["of RootObj", "of CatchableError", "of Exception"]:
        check(not sqlSrc.contains(pat))
      for line in sqlSrc.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in ["core", "channels", "roles", "motifs", "llm", "store", "cli", "re", "db_sqlite"]:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))

  test ":memory: with setupSql, type mapping, sql_schema, and sql_check string + object assertions":
    let tmp = makeTempRoot("mem")
    try:
      let prov = defaultToolProvider(tmp)
      let setup = @[
        "CREATE TABLE items(id INTEGER PRIMARY KEY, score REAL, label TEXT, note TEXT, raw BLOB);",
        "CREATE INDEX idx_items_label ON items(label);",
        "INSERT INTO items VALUES (1, 3.5, 'alpha', NULL, X'CAFE');"
      ]

      let sch = prov.run("sql_schema", %*{"db": ":memory:", "setupSql": setup})
      check(sch.ok)
      check(sch.output["tables"].len == 1)
      check(sch.output["tables"][0]["table"].getStr() == "items")
      check(sch.output["tables"][0]["columns"].len == 5)
      check(sch.output["tables"][0]["indexes"].len == 1)
      check(sch.output["tables"][0]["indexes"][0]["name"].getStr() == "idx_items_label")

      let q = prov.run("sql_query", %*{
        "db": ":memory:",
        "setupSql": setup,
        "sql": "SELECT id, score, label, note, raw FROM items;"
      })
      check(q.ok)
      check(q.output["columns"].len == 5)
      let row = q.output["rows"][0]
      check(row[0].kind == JInt and row[0].getInt() == 1)
      check(row[1].kind == JFloat and row[1].getFloat() == 3.5)
      check(row[2].kind == JString and row[2].getStr() == "alpha")
      check(row[3].kind == JNull)
      check(row[4].kind == JString and row[4].getStr() == "<blob>")

      # String + object assertions passing
      let chkOk = prov.run("sql_check", %*{
        "db": ":memory:",
        "setupSql": setup,
        "assertions": [
          "SELECT count(*) = 1 FROM items",
          {"name": "min_score", "query": "SELECT score FROM items WHERE id = 1", "expectOp": "gte", "expected": 3.5},
          {"name": "label_eq", "query": "SELECT label FROM items WHERE id = 1", "expectOp": "eq", "expected": "alpha"}
        ]
      })
      check(chkOk.ok)
      check(chkOk.output["integrity"].getStr() == "ok")
      check(chkOk.output["assertionsPassed"].getInt() == 3)

      # Object assertion failing
      let chkFail = prov.run("sql_check", %*{
        "db": ":memory:",
        "setupSql": setup,
        "assertions": [
          {"name": "too_high", "query": "SELECT count(*) FROM items", "expectOp": "gt", "expected": 5}
        ]
      })
      check(not chkFail.ok)
      check(chkFail.output["integrity"].getStr() == "ok")
      check(chkFail.output["failures"].len == 1)
      check(chkFail.output["failures"][0]["name"].getStr() == "too_high")
    finally:
      removeDir(tmp)

  test "Real SQLite file DB: schema, read-only queries, 4-layer write/DDL/injection guard, jail & corrupt DB":
    let tmp = makeTempRoot("file")
    try:
      let ws = tmp / "ws"
      let outside = tmp / "outside"
      createDir(ws)
      createDir(outside)

      seedRealSqliteFile(ws / "app.db", """
        CREATE TABLE accounts(id INTEGER PRIMARY KEY, balance REAL);
        CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT, role TEXT);
        CREATE INDEX idx_users_name ON users(name);
        CREATE INDEX idx_users_role ON users(role);
        INSERT INTO users VALUES (1, 'Alice', 'arch'), (2, 'Bob', 'dev');
        INSERT INTO accounts VALUES (1, 100.0);
      """)
      seedRealSqliteFile(ws / "bad.db", """
        CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT);
        INSERT INTO users VALUES (1, NULL);
      """)
      seedRealSqliteFile(ws / "empty.db", "")
      seedRealSqliteFile(outside / "ext.db", "CREATE TABLE s(x INT);")
      writeFile(ws / "corrupt.db", "NOT A SQLITE DATABASE FILE AT ALL 1234567890")

      let prov = defaultToolProvider(ws)

      # Ordered tables & ordered indexes
      let sch = prov.run("sql_schema", %*{"db": "app.db"})
      check(sch.ok)
      check(sch.output["tables"].len == 2)
      check(sch.output["tables"][0]["table"].getStr() == "accounts")
      check(sch.output["tables"][1]["table"].getStr() == "users")
      check(sch.output["tables"][1]["indexes"][0]["name"].getStr() == "idx_users_name")
      check(sch.output["tables"][1]["indexes"][1]["name"].getStr() == "idx_users_role")

      let emptySch = prov.run("sql_schema", %*{"db": "empty.db"})
      check(emptySch.ok)
      check(emptySch.output["tables"].len == 0)

      # Valid WITH / SELECT queries including string literal containing 'DROP'
      let sel = prov.run("sql_query", %*{"db": "app.db", "sql": "SELECT id, name FROM users ORDER BY id"})
      check(sel.ok)
      check(sel.output["rows"].len == 2)
      check(sel.output["rows"][0][1].getStr() == "Alice")

      let cte = prov.run("sql_query", %*{"db": "app.db", "sql": "WITH u AS (SELECT name FROM users) SELECT 'DROP TABLE users', count(*) FROM u;"})
      check(cte.ok)
      check(cte.output["rows"][0][1].getInt() == 2)

      # Read-only guard rejects writes, DDL, PRAGMA setter, PRAGMA(arg) bypass, multi-statement, and setupSql on file DB
      for badSql in [
        "INSERT INTO users VALUES (9, 'X', 'dev')",
        "UPDATE users SET name='Z'",
        "DELETE FROM users",
        "DROP TABLE users",
        "ALTER TABLE users ADD COLUMN age INT",
        "ATTACH DATABASE 'other.db' AS oth",
        "PRAGMA writable_schema = ON",
        "PRAGMA writable_schema(1);",
        "PRAGMA query_only(0);",
        "PRAGMA main.writable_schema(1);",
        "PRAGMA \"writable_schema\"(1);",
        "PRAGMA cache_size(-2000000);",
        "PRAGMA user_version(42);",
        "EXPLAIN PRAGMA writable_schema(1);",
        "SELECT 1; DROP TABLE users;",
        "SELECT 1 /* ok */; DELETE FROM users",
        ""
      ]:
        check(not prov.run("sql_query", %*{"db": "app.db", "sql": badSql}).ok)

      for badMemSql in [
        "PRAGMA writable_schema(1);",
        "PRAGMA query_only(0);",
        "PRAGMA user_version(42);"
      ]:
        check(not prov.run("sql_query", %*{"db": ":memory:", "sql": badMemSql}).ok)

      # Allowlisted read-only PRAGMA queries continue to work
      let tiRes = prov.run("sql_query", %*{"db": "app.db", "sql": "PRAGMA table_info('users');"})
      check(tiRes.ok)
      check(tiRes.output["rows"].len == 3)
      let icRes = prov.run("sql_query", %*{"db": "app.db", "sql": "PRAGMA integrity_check;"})
      check(icRes.ok)
      check(icRes.output["rows"][0][0].getStr().toLowerAscii() == "ok")
      let mainTiRes = prov.run("sql_query", %*{"db": "app.db", "sql": "PRAGMA main.table_info('users');"})
      check(mainTiRes.ok)
      check(mainTiRes.output["rows"].len == 3)

      check(not prov.run("sql_query", %*{"db": "app.db", "sql": "SELECT 1", "setupSql": "CREATE TABLE t(x INT)"}).ok)
      check(not prov.run("sql_query", %*{"db": "file:app.db?mode=rw", "sql": "SELECT 1"}).ok)
      check(not prov.run("sql_schema", %*{"db": "../outside/ext.db"}).ok)
      check(not prov.run("sql_schema", %*{"db": "missing.db"}).ok)
      check(not prov.run("sql_check", %*{"db": "corrupt.db"}).ok)

      # sql_check on clean vs violating DB
      let chkClean = prov.run("sql_check", %*{
        "db": "app.db",
        "assertions": ["SELECT count(*) = 0 FROM users WHERE name IS NULL"]
      })
      check(chkClean.ok)

      let chkBad = prov.run("sql_check", %*{
        "db": "bad.db",
        "assertions": ["SELECT count(*) = 0 FROM users WHERE name IS NULL"]
      })
      check(not chkBad.ok)
      check(chkBad.output["failures"].len == 1)
    finally:
      removeDir(tmp)

  test "Concurrent sql_query execution under std/typedthreads":
    when compileOption("threads"):
      let tmp = makeTempRoot("threads")
      try:
        let ws = tmp / "ws"
        createDir(ws)
        seedRealSqliteFile(ws / "app.db", """
          CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT);
          INSERT INTO users VALUES (1, 'Alice'), (2, 'Bob');
        """)
        let prov = defaultToolProvider(ws)
        var args: array[4, SqlWorkerArg]
        var threads: array[4, Thread[ptr SqlWorkerArg]]
        for i in 0 ..< 4:
          args[i] = SqlWorkerArg(prov: prov, dbName: "app.db", ok: false)
          createThread(threads[i], sqlWorker, addr args[i])
        joinThreads(threads)
        for i in 0 ..< 4:
          check(args[i].ok)
      finally:
        removeDir(tmp)

  test "Cross-LLM schema portability across all 17 built-in tools":
    proc checkPortableSchema(node: JsonNode, path: string) =
      if node.isNil or node.kind != JObject:
        return
      if node.hasKey("type"):
        check(node["type"].kind == JString)
        let t = node["type"].getStr()
        if t == "array":
          check(node.hasKey("items") and node["items"].kind == JObject)
          check(node["items"].hasKey("type") and node["items"]["type"].kind == JString)
        elif t == "object":
          check(node.hasKey("properties") and node["properties"].kind == JObject)
      for k, v in node.pairs:
        if v.kind == JObject:
          checkPortableSchema(v, path & "." & k)
        elif v.kind == JArray:
          var idx = 0
          for item in v.items:
            if item.kind == JObject:
              checkPortableSchema(item, path & "." & k & "[" & $idx & "]")
            idx = idx + 1

    let tmp = makeTempRoot("schemas")
    try:
      let prov = defaultToolProvider(tmp)
      let specs = prov.listTools()
      check(specs.len == 17)
      for spec in specs:
        check(not spec.inputSchema.isNil and spec.inputSchema.kind == JObject)
        check(spec.inputSchema.hasKey("type") and spec.inputSchema["type"].kind == JString and
              spec.inputSchema["type"].getStr() == "object")
        check(spec.inputSchema.hasKey("properties") and spec.inputSchema["properties"].kind == JObject)
        checkPortableSchema(spec.inputSchema, spec.name)
    finally:
      removeDir(tmp)
