## Suite de tests hors-ligne des outils web et garde SSRF (T10, I2, R2, R12, R21).
import std/[unittest, json, options, os, streams, strutils]
import tools/[types, provider, web_tools]

when compileOption("threads"):
  type
    WebWorkerArg = object
      prov: ToolProvider
      ok: bool

  proc webFetchWorker(arg: ptr WebWorkerArg) {.thread.} =
    let res = arg[].prov.run("web_fetch", %*{"url": "https://example.test/doc"})
    arg[].ok = res.ok and ("Delta commits" in res.output["text"].getStr())

proc makeTempRoot(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_web_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

suite "Tools Web & SSRF Guard (T10, I2, R2, R12, R21)":
  test "T1/D7: static audit of zero forbidden imports and zero inheritance in web_tools":
    const webFiles = [
      staticRead("../src/tools/web_tools.nim"),
      staticRead("../src/tools/web_ssrf.nim"),
      staticRead("../src/tools/web_html.nim"),
      staticRead("../src/tools/web_transport.nim")
    ]
    for webSrc in webFiles:
      for pat in ["of RootObj", "of CatchableError", "of Exception"]:
        check(not webSrc.contains(pat))
      for line in webSrc.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in ["core", "channels", "roles", "motifs", "llm", "store", "cli", "re", "db_sqlite"]:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))

  test "Offline fixture web_search and web_fetch + schemaVersion validation":
    let tmp = makeTempRoot("fx")
    try:
      let fxPath = currentSourcePath().parentDir() / "e2e" / "fixtures" / "web" / "mock_web_fixtures.json"
      let prov = defaultToolProvider(tmp, webFixturesPath = fxPath)

      let s1 = prov.run("web_search", %*{"query": "nim", "limit": 2})
      check(s1.ok)
      check(s1.output["results"].len == 2)
      check(s1.output["results"][0].hasKey("title"))
      check(s1.output["results"][0].hasKey("url"))
      check(s1.output["results"][0].hasKey("snippet"))

      check(not prov.run("web_search", %*{"query": ""}).ok)
      check(not prov.run("web_search", %*{"query": "nim", "limit": 0}).ok)

      let f1 = prov.run("web_fetch", %*{"url": "https://example.test/doc"})
      check(f1.ok)
      check(f1.output["status"].getInt() == 200)
      let txt = f1.output["text"].getStr()
      check("Hello from offline fixture doc" in txt)
      check("Delta commits" in txt)
      check("<script>" notin txt and "alert('xss')" notin txt and "<style>" notin txt)

      let f404 = prov.run("web_fetch", %*{"url": "https://docs.example.test/notfound"})
      check(not f404.ok)
      check("404" in f404.error)

      # Invalid or missing schemaVersion fails closed (I2)
      let badFx = tmp / "bad_fx.json"
      writeFile(badFx, $ %*{"schemaVersion": "9.9", "searchResults": [], "pages": {}})
      let badProv = defaultToolProvider(tmp, webFixturesPath = badFx)
      check(not badProv.run("web_search", %*{"query": "nim"}).ok)
      check(not badProv.run("web_fetch", %*{"url": "https://example.test/doc"}).ok)
    finally:
      removeDir(tmp)

  test "Static SSRF guard blocks schemes, localhost, RFC1918, metadata, CGNAT, IPv6, obfuscated IPv4, userinfo":
    let blockedUrls = @[
      "",
      "   ",
      "file:///etc/passwd",
      "ftp://example.com/a",
      "gopher://example.com/1",
      "javascript:alert(1)",
      "http://localhost/",
      "http://localhost:8080/api",
      "http://sub.localhost./x",
      "http://metadata.google.internal/computeMetadata/v1/",
      "http://127.0.0.1/",
      "http://127.0.0.1:8080/",
      "http://0.0.0.0/",
      "http://10.0.0.1/",
      "http://172.16.0.1/",
      "http://172.31.255.254/",
      "http://192.168.1.1/",
      "http://169.254.169.254/latest/meta-data/",
      "http://100.64.0.1/",
      "http://[::1]/",
      "http://[::]/",
      "http://[fc00::1]/",
      "http://[fd12::1]/",
      "http://[fe80::1]/",
      "http://[fe80::1%eth0]/",
      "http://[::ffff:127.0.0.1]/",
      "http://[::ffff:7f00:1]/",
      "http://[::ffff:169.254.169.254]/",
      "http://[::ffff:0:127.0.0.1]/",
      "http://[::ffff:0:169.254.169.254]/",
      "http://2130706433/",
      "http://0x7f000001/",
      "http://0177.0.0.1/",
      "http://127.1/",
      "http://example.com@127.0.0.1/",
      "https://user:pass@93.184.216.34/",
      "http://93.184.216.34/a\nb"
    ]
    for u in blockedUrls:
      check(checkUrlSsrfStatic(u).isSome)

    # Public IPs and hostnames pass static check
    check(checkUrlSsrfStatic("https://93.184.216.34/doc").isNone)
    check(checkUrlSsrfStatic("https://172.15.0.1/doc").isNone)
    check(checkUrlSsrfStatic("https://example.test/doc").isNone)

    # Blocked via ToolProvider even in fixture mode
    let tmp = makeTempRoot("ssrf")
    try:
      let prov = defaultToolProvider(tmp)
      for u in ["http://127.0.0.1/", "http://169.254.169.254/latest/meta-data/", "http://0x7f000001/", "file:///etc/passwd"]:
        let r = prov.run("web_fetch", %*{"url": u})
        check(not r.ok)
    finally:
      removeDir(tmp)

  test "DNS rebinding, manual redirect SSRF guard, and maxBytes enforcement":
    # 1. Domain resolving to private IP or mixed [public, private] is blocked
    let badDns = DnsResolver(
      resolve: proc(host: string, port: int): tuple[ok: bool, ips: seq[string], error: string] {.gcsafe.} =
        discard host
        discard port
        result = (true, @["93.184.216.34", "10.0.0.1"], "")
    )
    let rMixed = fetchWithRedirectGuard(
      "https://rebind.example.com/",
      1024,
      1000,
      3,
      badDns,
      proc(u: string, tMs: int): HttpFetchResponse {.gcsafe.} =
        discard u
        discard tMs
        result = HttpFetchResponse(ok: true, status: 200, body: "should_not_fetch")
    )
    check(not rMixed.ok)
    check("ssrf" in rMixed.error.toLowerAscii())

    # 2. Redirect 302 -> http://127.0.0.1/ is blocked on hop validation
    let goodDns = DnsResolver(
      resolve: proc(host: string, port: int): tuple[ok: bool, ips: seq[string], error: string] {.gcsafe.} =
        discard host
        discard port
        result = (true, @["93.184.216.34"], "")
    )
    let rRedir = fetchWithRedirectGuard(
      "https://public.example.com/start",
      4096,
      1000,
      3,
      goodDns,
      proc(u: string, tMs: int): HttpFetchResponse {.gcsafe.} =
        discard tMs
        result = HttpFetchResponse(ok: true, status: 302, url: u, location: "http://127.0.0.1/admin")
    )
    check(not rRedir.ok)
    check("ssrf" in rRedir.error.toLowerAscii())

    # 3. Oversized body > maxBytes rejected
    let rBig = fetchWithRedirectGuard(
      "https://public.example.com/big",
      10,
      1000,
      3,
      goodDns,
      proc(u: string, tMs: int): HttpFetchResponse {.gcsafe.} =
        discard tMs
        result = HttpFetchResponse(ok: true, status: 200, url: u, contentType: "text/plain", body: "0123456789ABCDEF")
    )
    check(not rBig.ok)
    check("maxBytes" in rBig.error)

    # 4. Bounded stream reader rejects oversized streams early without reading everything
    let sOk = newStringStream("hello")
    let rStreamOk = readStreamBounded(sOk, 5)
    check(rStreamOk.ok and rStreamOk.body == "hello")
    let sTooBig = newStringStream("0123456789ABCDEF")
    let rStreamBig = readStreamBounded(sTooBig, 10)
    check(not rStreamBig.ok)
    check(isBlockedIp("::ffff:0:10.0.0.1"))

  test "htmlToText state machine and R21 exception-containment on raising callbacks":
    let html = "<!-- hidden --><SCRIPT type='text/javascript'>var x = 1;</script>" &
      "<Style>p{color:red}</STYLE><h1>Title</h1><p>A &amp; B &#39;ok&#x27; &nbsp; end</p>"
    let txt = htmlToText(html)
    check("hidden" notin txt)
    check("var x" notin txt)
    check("color:red" notin txt)
    check(txt == "Title A & B 'ok' end")

    # Unclosed script tag at EOF must not leak script contents or loop infinitely
    check(htmlToText("<p>Safe</p><script>evil_unclosed") == "Safe")

    let tmp = makeTempRoot("exc")
    try:
      let raisingFetcher = makeHttpFetcher(proc(url: string): HttpFetchResponse {.gcsafe.} =
        discard url
        raise newException(IOError, "fetcher boom")
      )
      let raisingSearch = WebSearchBackend(
        search: proc(query: string, limit: int): tuple[ok: bool, hits: seq[WebSearchHit], error: string] {.gcsafe.} =
          discard query
          discard limit
          raise newException(ValueError, "search boom")
      )
      let prov = defaultToolProvider(tmp, webFetcher = raisingFetcher, webSearchBackend = raisingSearch)
      let r1 = prov.run("web_fetch", %*{"url": "https://example.test/doc"})
      check(not r1.ok and "fetcher boom" in r1.error)
      let r2 = prov.run("web_search", %*{"query": "nim"})
      check(not r2.ok and "search boom" in r2.error)
    finally:
      removeDir(tmp)

  test "Concurrent web_fetch execution under std/typedthreads":
    when compileOption("threads"):
      let tmp = makeTempRoot("threads")
      try:
        let fxPath = currentSourcePath().parentDir() / "e2e" / "fixtures" / "web" / "mock_web_fixtures.json"
        let prov = defaultToolProvider(tmp, webFixturesPath = fxPath)
        var args: array[4, WebWorkerArg]
        var threads: array[4, Thread[ptr WebWorkerArg]]
        for i in 0 ..< 4:
          args[i] = WebWorkerArg(prov: prov, ok: false)
          createThread(threads[i], webFetchWorker, addr args[i])
        joinThreads(threads)
        for i in 0 ..< 4:
          check(args[i].ok)
      finally:
        removeDir(tmp)
