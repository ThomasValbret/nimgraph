## Façade de réexportation des outils documentaires et enregistrement doc_* (SPEC 8.3, R12, R21, C11.3, SI-21).
import std/[json]
import ./[types, doc_parse, doc_query, doc_verify]

export doc_parse, doc_query, doc_verify

proc registerDocTools*(provider: var ToolProvider, workspaceRoot: string) =
  ## Enregistre les 4 outils documentaires (doc_index, doc_search, doc_extract, doc_check).
  let wsRoot = workspaceRoot

  provider.registerTool(
    ToolSpec(
      name: "doc_index",
      description: "Index Markdown headings/clauses and Nim exported symbols in the workspace.",
      category: "doc",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "properties": {
          "path": {"type": "string"}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      var relPath = "."
      if not args.isNil and args.kind == JObject and args.hasKey("path") and args["path"].kind != JNull:
        if args["path"].kind != JString:
          return toolErr("Argument 'path' must be a string")
        relPath = args["path"].getStr()
      result = indexDocs(wsRoot, relPath)
  )

  provider.registerTool(
    ToolSpec(
      name: "doc_search",
      description: "Search documentation and Nim files using safe case-insensitive literal matching.",
      category: "doc",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "required": ["query"],
        "properties": {
          "query": {"type": "string"},
          "path": {"type": "string"},
          "limit": {"type": "integer", "minimum": 1}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      if args.isNil or args.kind != JObject or not args.hasKey("query") or args["query"].kind != JString:
        return toolErr("Missing or invalid string argument 'query'")
      let query = args["query"].getStr()
      var relPath = "."
      if args.hasKey("path") and args["path"].kind != JNull:
        if args["path"].kind != JString:
          return toolErr("Argument 'path' must be a string")
        relPath = args["path"].getStr()
      var limit = 50
      if args.hasKey("limit") and args["limit"].kind != JNull:
        if args["limit"].kind != JInt:
          return toolErr("Argument 'limit' must be an integer")
        limit = args["limit"].getInt()
      result = searchDocs(wsRoot, relPath, query, limit)
  )

  provider.registerTool(
    ToolSpec(
      name: "doc_extract",
      description: "Extract a Markdown section by heading or clause identifier.",
      category: "doc",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "required": ["target"],
        "properties": {
          "target": {"type": "string"},
          "path": {"type": "string"}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      if args.isNil or args.kind != JObject or not args.hasKey("target") or args["target"].kind != JString:
        return toolErr("Missing or invalid string argument 'target'")
      let target = args["target"].getStr()
      var relPath = "."
      if args.hasKey("path") and args["path"].kind != JNull:
        if args["path"].kind != JString:
          return toolErr("Argument 'path' must be a string")
        relPath = args["path"].getStr()
      result = extractDoc(wsRoot, relPath, target)
  )

  provider.registerTool(
    ToolSpec(
      name: "doc_check",
      description: "Validate Markdown links/anchors, Nim exported proc doc-comments, and optional SPEC clauses.",
      category: "doc",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "properties": {
          "path": {"type": "string"},
          "specPath": {"type": "string"}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      var relPath = "."
      var specPath = ""
      if not args.isNil and args.kind == JObject:
        if args.hasKey("path") and args["path"].kind != JNull:
          if args["path"].kind != JString:
            return toolErr("Argument 'path' must be a string")
          relPath = args["path"].getStr()
        if args.hasKey("specPath") and args["specPath"].kind != JNull:
          if args["specPath"].kind != JString:
            return toolErr("Argument 'specPath' must be a string")
          specPath = args["specPath"].getStr()
      result = checkDocs(wsRoot, relPath, specPath)
  )
