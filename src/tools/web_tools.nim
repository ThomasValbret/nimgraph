## Façade de réexportation des outils web et enregistrement web_search/web_fetch (SPEC 8.3, R21, R29, C11.3, SI-21).
import std/[json, options, strutils]
import ./[types, web_ssrf, web_html, web_transport]

export web_ssrf, web_html, web_transport

proc registerWebTools*(provider: var ToolProvider, searchBackend: WebSearchBackend, fetcher: HttpFetcher) =
  ## Enregistre les outils web_search et web_fetch sans fuite d'exception (R21, R29).
  let sb = searchBackend
  let hf = fetcher

  provider.registerTool(
    ToolSpec(
      name: "web_search",
      description: "Search web documentation via injected offline fixture or guarded live search backend.",
      category: "web",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "required": ["query"],
        "properties": {
          "query": {"type": "string"},
          "limit": {"type": "integer", "minimum": 1}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      if args.isNil or args.kind != JObject or not args.hasKey("query") or args["query"].kind != JString:
        result = toolErr("Missing or invalid string argument 'query'")
        return
      let query = args["query"].getStr().strip()
      if query.len == 0:
        result = toolErr("Empty web_search query")
        return

      var limit = 5
      if args.hasKey("limit") and args["limit"].kind != JNull:
        if args["limit"].kind != JInt:
          result = toolErr("Argument 'limit' must be an integer")
          return
        limit = args["limit"].getInt()
        if limit <= 0:
          result = toolErr("web_search limit must be > 0")
          return
      limit = min(limit, 50)

      if sb.search.isNil:
        result = toolErr("Web search backend is not configured")
        return
      try:
        let sRes = sb.search(query, limit)
        if not sRes.ok:
          result = toolErr(if sRes.error.len > 0: sRes.error else: "web_search backend failed")
          return
        var arr = newJArray()
        let take = min(limit, sRes.hits.len)
        for i in 0 ..< take:
          arr.add(%*{
            "title": sRes.hits[i].title,
            "url": sRes.hits[i].url,
            "snippet": sRes.hits[i].snippet
          })
        result = toolOk(%*{"results": arr})
      except CatchableError as e:
        result = toolErr("web_search failed: " & e.msg)
  )

  provider.registerTool(
    ToolSpec(
      name: "web_fetch",
      description: "Fetch an HTTP/HTTPS URL through SSRF guard and extract clean text.",
      category: "web",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "required": ["url"],
        "properties": {
          "url": {"type": "string"},
          "maxBytes": {"type": "integer", "minimum": 1},
          "maxChars": {"type": "integer", "minimum": 1},
          "timeoutMs": {"type": "integer", "minimum": 100}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      if args.isNil or args.kind != JObject or not args.hasKey("url") or args["url"].kind != JString:
        result = toolErr("Missing or invalid string argument 'url'")
        return
      let url = args["url"].getStr().strip()
      let ssrfErr = checkUrlSsrfStatic(url)
      if ssrfErr.isSome:
        result = toolErr(ssrfErr.get())
        return

      var maxBytes = DefaultMaxFetchBytes
      if args.hasKey("maxBytes") and args["maxBytes"].kind != JNull:
        if args["maxBytes"].kind != JInt:
          result = toolErr("Argument 'maxBytes' must be an integer")
          return
        maxBytes = args["maxBytes"].getInt()
        if maxBytes <= 0:
          result = toolErr("Argument 'maxBytes' must be > 0")
          return
        maxBytes = min(maxBytes, MaxFetchBytesCap)

      var maxChars = DefaultHtmlMaxChars
      if args.hasKey("maxChars") and args["maxChars"].kind != JNull:
        if args["maxChars"].kind != JInt:
          result = toolErr("Argument 'maxChars' must be an integer")
          return
        maxChars = args["maxChars"].getInt()
        if maxChars <= 0:
          result = toolErr("Argument 'maxChars' must be > 0")
          return

      var timeoutMs = DefaultFetchTimeoutMs
      if args.hasKey("timeoutMs") and args["timeoutMs"].kind != JNull:
        if args["timeoutMs"].kind != JInt:
          result = toolErr("Argument 'timeoutMs' must be an integer")
          return
        timeoutMs = args["timeoutMs"].getInt()
        if timeoutMs <= 0:
          result = toolErr("Argument 'timeoutMs' must be > 0")
          return
        timeoutMs = clamp(timeoutMs, 100, 60_000)

      if hf.fetch.isNil:
        result = toolErr("HTTP fetcher is not configured")
        return
      try:
        let resp = hf.fetch(url, maxBytes, timeoutMs)
        if not resp.ok:
          result = toolErr(if resp.error.len > 0: resp.error else: "web_fetch failed for " & url)
          return
        if resp.body.len > maxBytes:
          result = toolErr("Response body exceeds maxBytes limit (" & $maxBytes & ")")
          return
        if resp.status >= 400:
          result = toolErr("HTTP error status " & $resp.status & " for " & url)
          return

        let finalUrl = if resp.url.len > 0: resp.url else: url
        let ctLow = resp.contentType.toLowerAscii()
        let textOut =
          if ctLow.len == 0 or "html" in ctLow or "xml" in ctLow:
            htmlToText(resp.body, maxChars)
          else:
            truncateUtf8Chars(resp.body.strip(), maxChars)
        result = toolOk(%*{
          "url": finalUrl,
          "status": resp.status,
          "contentType": resp.contentType,
          "text": textOut
        })
      except CatchableError as e:
        result = toolErr("web_fetch failed: " & e.msg)
  )
