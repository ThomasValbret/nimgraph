## Backends web hors-ligne/live, redirections et lecture bornée (SPEC 8.3, R21, R29, C11.3, SI-21).
import std/[algorithm, httpclient, json, options, os, parseutils, streams, strutils, uri]
import ./[types, web_ssrf]

proc resolveFixturePath(fixturePath: string): string =
  if fixturePath.strip().len > 0:
    result = fixturePath.strip()
  else:
    result = getEnv("NIMGRAPH_WEB_FIXTURES", "").strip()

proc loadWebFixtures(path: string): tuple[ok: bool, root: JsonNode, error: string] =
  if path.len == 0 or not fileExists(path):
    result = (false, nil, "Offline web fixtures not configured")
    return
  try:
    let parsed = parseJson(readFile(path))
    if parsed.kind != JObject:
      result = (false, nil, "Invalid web fixtures JSON: expected object")
      return
    if not parsed.hasKey("schemaVersion") or parsed["schemaVersion"].kind != JString or
       parsed["schemaVersion"].getStr() != "1.0":
      result = (false, nil, "Invalid web fixtures schemaVersion (expected \"1.0\")")
      return
    result = (true, parsed, "")
  except CatchableError as e:
    result = (false, nil, "Failed to read web fixtures: " & e.msg)

proc defaultWebSearchBackend*(fixturePath: string = ""): WebSearchBackend =
  ## Construit le backend de recherche web hors-ligne lisant le fichier fixture JSON v1.0.
  let explicitPath = fixturePath
  result = WebSearchBackend(
    search: proc(query: string, limit: int): tuple[ok: bool, hits: seq[WebSearchHit], error: string] {.gcsafe.} =
      let fxPath = resolveFixturePath(explicitPath)
      let fx = loadWebFixtures(fxPath)
      if not fx.ok:
        result = (false, @[], fx.error)
        return
      if not fx.root.hasKey("searchResults") or fx.root["searchResults"].kind != JArray:
        result = (true, @[], "")
        return

      let qLow = query.strip().toLowerAscii()
      var scored: seq[tuple[score: int, url: string, hit: WebSearchHit]] = @[]
      for item in fx.root["searchResults"]:
        if item.kind != JObject:
          continue
        let title = if item.hasKey("title") and item["title"].kind == JString: item["title"].getStr() else: ""
        let url = if item.hasKey("url") and item["url"].kind == JString: item["url"].getStr() else: ""
        let snippet = if item.hasKey("snippet") and item["snippet"].kind == JString: item["snippet"].getStr() else: ""
        var score = 0
        if qLow in title.toLowerAscii():
          score = score + 10
        if qLow in snippet.toLowerAscii():
          score = score + 3
        if item.hasKey("keywords") and item["keywords"].kind == JArray:
          for kw in item["keywords"]:
            if kw.kind == JString:
              let kwLow = kw.getStr().toLowerAscii()
              if kwLow == qLow:
                score = score + 8
              elif qLow in kwLow:
                score = score + 5
        if score > 0:
          scored.add((score, url, WebSearchHit(title: title, url: url, snippet: snippet)))

      sort(scored, proc(a, b: tuple[score: int, url: string, hit: WebSearchHit]): int =
        let c = cmp(b.score, a.score)
        if c != 0:
          result = c
        else:
          result = cmp(a.url, b.url)
      )
      var hits: seq[WebSearchHit] = @[]
      let cap = min(limit, scored.len)
      for idx in 0 ..< cap:
        hits.add(scored[idx].hit)
      result = (true, hits, "")
  )

proc defaultHttpFetcher*(fixturePath: string = ""): HttpFetcher =
  ## Construit le récupérateur HTTP hors-ligne lisant les pages du cache fixture JSON v1.0.
  let explicitPath = fixturePath
  result = HttpFetcher(
    fetch: proc(url: string, maxBytes: int, timeoutMs: int): HttpFetchResponse {.gcsafe.} =
      discard timeoutMs
      let fxPath = resolveFixturePath(explicitPath)
      let fx = loadWebFixtures(fxPath)
      if not fx.ok:
        result = HttpFetchResponse(ok: false, status: 0, url: url, error: "Offline network disabled: " & fx.error)
        return
      if not fx.root.hasKey("pages") or fx.root["pages"].kind != JObject or not fx.root["pages"].hasKey(url):
        result = HttpFetchResponse(ok: false, status: 404, url: url, error: "URL not found in offline fixture cache: " & url)
        return
      let page = fx.root["pages"][url]
      if page.kind != JObject:
        result = HttpFetchResponse(ok: false, status: 500, url: url, error: "Invalid fixture page entry for " & url)
        return
      let status = if page.hasKey("status") and page["status"].kind == JInt: page["status"].getInt() else: 200
      let ct = if page.hasKey("contentType") and page["contentType"].kind == JString: page["contentType"].getStr() else: "text/html"
      let body = if page.hasKey("body") and page["body"].kind == JString: page["body"].getStr() else: ""
      if body.len > maxBytes:
        result = HttpFetchResponse(ok: false, status: status, url: url, contentType: ct,
          error: "Response body exceeds maxBytes limit (" & $maxBytes & ")")
        return
      if status >= 400:
        result = HttpFetchResponse(ok: false, status: status, url: url, contentType: ct, body: body,
          error: "HTTP error status " & $status & " for " & url)
        return
      result = HttpFetchResponse(ok: true, status: status, url: url, contentType: ct, body: body, error: "")
  )

proc effectivePortForUri*(u: Uri): int =
  ## Retourne le port effectif d'une URI (explicite ou défaut http/https).
  if u.port.len > 0:
    try:
      result = parseInt(u.port)
      return
    except ValueError:
      result = 80
      return
  if u.scheme.toLowerAscii() == "https":
    result = 443
  else:
    result = 80

proc fetchWithRedirectGuard*(
  initialUrl: string,
  maxBytes: int,
  timeoutMs: int,
  maxRedirects: int,
  dnsResolver: DnsResolver,
  rawGet: proc(targetUrl: string, tMs: int): HttpFetchResponse {.gcsafe.}
): HttpFetchResponse =
  ## Exécute une requête HTTP avec validation SSRF (statique + DNS) sur l'URL et chaque redirection manuelle.
  if rawGet.isNil:
    result = HttpFetchResponse(ok: false, url: initialUrl, error: "HTTP transport callback is nil")
    return
  var curUrl = initialUrl
  var hops = 0
  while true:
    let ssrfErr = checkUrlSsrfStatic(curUrl)
    if ssrfErr.isSome:
      result = HttpFetchResponse(ok: false, url: curUrl, error: ssrfErr.get())
      return

    let parsed = parseUri(curUrl)
    let normHost = normalizeHostForCheck(parsed.hostname)
    if not isLiteralIpHost(normHost):
      let dnsErr = checkResolvedDns(normHost, effectivePortForUri(parsed), dnsResolver)
      if dnsErr.isSome:
        result = HttpFetchResponse(ok: false, url: curUrl, error: dnsErr.get())
        return

    let resp = rawGet(curUrl, timeoutMs)
    if resp.status in [301, 302, 303, 307, 308]:
      let loc = resp.location.strip()
      if loc.len == 0:
        result = HttpFetchResponse(ok: false, status: resp.status, url: curUrl,
          error: "HTTP redirect (" & $resp.status & ") missing Location header")
        return
      hops = hops + 1
      if hops > maxRedirects:
        result = HttpFetchResponse(ok: false, status: resp.status, url: curUrl,
          error: "Too many HTTP redirects (>" & $maxRedirects & ")")
        return
      try:
        curUrl = $combine(parsed, parseUri(loc))
      except CatchableError as e:
        result = HttpFetchResponse(ok: false, status: resp.status, url: curUrl,
          error: "Invalid redirect URL: " & e.msg)
        return
      continue

    if not resp.ok:
      var failed = resp
      if failed.url.len == 0:
        failed.url = curUrl
      result = failed
      return

    if resp.body.len > maxBytes:
      result = HttpFetchResponse(ok: false, status: resp.status, url: curUrl, contentType: resp.contentType,
        error: "Response body exceeds maxBytes limit (" & $maxBytes & ")")
      return

    if resp.status >= 400:
      result = HttpFetchResponse(ok: false, status: resp.status, url: curUrl, contentType: resp.contentType,
        body: resp.body, error: "HTTP error status " & $resp.status & " for " & curUrl)
      return

    var okResp = resp
    if okResp.url.len == 0:
      okResp.url = curUrl
    result = okResp
    return

proc readStreamBounded*(s: Stream, maxBytes: int): tuple[ok: bool, body: string] =
  ## Lit un flux jusqu'à maxBytes + 1 octets pour rejeter tôt les réponses surdimensionnées.
  if maxBytes <= 0:
    result = (false, "")
    return
  if s.isNil:
    result = (true, "")
    return
  var bodyStr = ""
  var buf = newString(8192)
  while true:
    let want = min(buf.len, (maxBytes + 1) - bodyStr.len)
    if want <= 0:
      break
    let n = s.readData(addr buf[0], want)
    if n <= 0:
      break
    let oldLen = bodyStr.len
    bodyStr.setLen(oldLen + n)
    copyMem(addr bodyStr[oldLen], addr buf[0], n)
    if bodyStr.len > maxBytes:
      result = (false, "")
      return
  result = (true, bodyStr)

proc newLiveHttpFetcher*(maxRedirects: int = 5, dnsResolver: DnsResolver = defaultDnsResolver()): HttpFetcher =
  ## Construit un récupérateur HTTP live protégé par garde SSRF statique, DNS et redirections manuelles.
  let maxRedir = max(0, maxRedirects)
  let resolver = dnsResolver
  result = HttpFetcher(
    fetch: proc(url: string, maxBytes: int, timeoutMs: int): HttpFetchResponse {.gcsafe.} =
      let rawGet = proc(targetUrl: string, tMs: int): HttpFetchResponse {.gcsafe.} =
        var client = newHttpClient(maxRedirects = 0, timeout = tMs)
        try:
          let resp = client.request(targetUrl, httpMethod = HttpGet)
          let codeInt = int(resp.code)
          let ct = if resp.headers != nil and resp.headers.hasKey("content-type"): $resp.headers["content-type"] else: ""
          let loc = if resp.headers != nil and resp.headers.hasKey("location"): $resp.headers["location"] else: ""
          if codeInt in [301, 302, 303, 307, 308]:
            result = HttpFetchResponse(
              ok: true,
              status: codeInt,
              url: targetUrl,
              contentType: ct,
              body: "",
              error: "",
              location: loc
            )
            return
          if resp.headers != nil and resp.headers.hasKey("content-length"):
            let clRaw = ($resp.headers["content-length"]).strip()
            var clVal: BiggestInt = 0
            if clRaw.len > 0 and parseBiggestInt(clRaw, clVal) == clRaw.len and clVal > BiggestInt(maxBytes):
              result = HttpFetchResponse(
                ok: false,
                status: codeInt,
                url: targetUrl,
                contentType: ct,
                error: "Response body exceeds maxBytes limit (" & $maxBytes & ")"
              )
              return
          let readRes = readStreamBounded(resp.bodyStream, maxBytes)
          if not readRes.ok:
            result = HttpFetchResponse(
              ok: false,
              status: codeInt,
              url: targetUrl,
              contentType: ct,
              error: "Response body exceeds maxBytes limit (" & $maxBytes & ")"
            )
            return
          result = HttpFetchResponse(
            ok: codeInt < 400,
            status: codeInt,
            url: targetUrl,
            contentType: ct,
            body: readRes.body,
            error: "",
            location: loc
          )
        except CatchableError as e:
          result = HttpFetchResponse(ok: false, status: 0, url: targetUrl, error: "HTTP request failed: " & e.msg)
        finally:
          client.close()
      result = fetchWithRedirectGuard(url, maxBytes, timeoutMs, maxRedir, resolver, rawGet)
  )

proc newLiveWebSearchBackend*(fetcher: HttpFetcher = newLiveHttpFetcher()): WebSearchBackend =
  ## Construit un backend de recherche live DuckDuckGo Instant Answer passant par un HttpFetcher gardé SSRF.
  let f = fetcher
  result = WebSearchBackend(
    search: proc(query: string, limit: int): tuple[ok: bool, hits: seq[WebSearchHit], error: string] {.gcsafe.} =
      if f.fetch.isNil:
        result = (false, @[], "Live search HttpFetcher is nil")
        return
      let endpoint = "https://api.duckduckgo.com/?q=" & encodeUrl(query) & "&format=json&no_html=1&skip_disambig=1"
      let resp = f.fetch(endpoint, DefaultMaxFetchBytes, DefaultFetchTimeoutMs)
      if not resp.ok:
        result = (false, @[], resp.error)
        return
      try:
        let doc = parseJson(resp.body)
        if doc.kind != JObject:
          result = (false, @[], "Unexpected DuckDuckGo JSON payload")
          return
        var hits: seq[WebSearchHit] = @[]
        let absText = if doc.hasKey("AbstractText") and doc["AbstractText"].kind == JString: doc["AbstractText"].getStr() else: ""
        let absUrl = if doc.hasKey("AbstractURL") and doc["AbstractURL"].kind == JString: doc["AbstractURL"].getStr() else: ""
        let heading = if doc.hasKey("Heading") and doc["Heading"].kind == JString: doc["Heading"].getStr() else: ""
        if absUrl.len > 0 and (absText.len > 0 or heading.len > 0):
          hits.add(WebSearchHit(title: (if heading.len > 0: heading else: absUrl), url: absUrl, snippet: absText))

        proc collectTopics(arr: JsonNode, outHits: var seq[WebSearchHit], cap: int) =
          if arr.kind != JArray:
            return
          for item in arr:
            if outHits.len >= cap:
              break
            if item.kind != JObject:
              continue
            if item.hasKey("Topics") and item["Topics"].kind == JArray:
              collectTopics(item["Topics"], outHits, cap)
            else:
              let u = if item.hasKey("FirstURL") and item["FirstURL"].kind == JString: item["FirstURL"].getStr() else: ""
              let txt = if item.hasKey("Text") and item["Text"].kind == JString: item["Text"].getStr() else: ""
              if u.len > 0 and txt.len > 0:
                outHits.add(WebSearchHit(title: txt, url: u, snippet: txt))

        if doc.hasKey("RelatedTopics") and hits.len < limit:
          collectTopics(doc["RelatedTopics"], hits, limit)
        if hits.len > limit:
          hits.setLen(limit)
        result = (true, hits, "")
      except CatchableError as e:
        result = (false, @[], "Failed to parse search response: " & e.msg)
  )
