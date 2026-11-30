## Façade de réexportation des outils SQLite et enregistrement sql_* (SPEC 8.3, R12, R21, C11.3, SI-21).
import std/[algorithm, dynlib, json, strutils]
import ./[types, sql_sqlite]

export sql_sqlite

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
