## Outils web hors-ligne par défaut avec garde SSRF multicouche en mode live (SPEC 8.3, R21, R29).
import std/[algorithm, httpclient, json, nativesockets, net, options, os, parseutils, streams, strutils, unicode, uri]
import ./types

const
  DefaultMaxFetchBytes* = 524_288
  MaxFetchBytesCap* = 2_097_152
  DefaultFetchTimeoutMs* = 10_000
  DefaultHtmlMaxChars* = 32_768

proc isOctalDigit(c: char): bool =
  result = c in {'0'..'7'}

proc isHexDigit(c: char): bool =
  result = c in {'0'..'9', 'a'..'f', 'A'..'F'}

proc isDecDigit(c: char): bool =
  result = c in {'0'..'9'}

proc parseInetAtonPart(part: string): tuple[ok: bool, val: uint64] =
  if part.len == 0:
    return (false, 0'u64)
  if part.len >= 2 and part[0] == '0' and part[1] in {'x', 'X'}:
    if part.len == 2:
      return (false, 0'u64)
    var v = 0'u64
    for i in 2 ..< part.len:
      let ch = part[i]
      if not isHexDigit(ch):
        return (false, 0'u64)
      let digit =
        if ch in {'0'..'9'}: uint64(ord(ch) - ord('0'))
        elif ch in {'a'..'f'}: uint64(ord(ch) - ord('a') + 10)
        else: uint64(ord(ch) - ord('A') + 10)
      if v > (0xFFFFFFFF'u64 - digit) div 16'u64:
        return (false, 0'u64)
      v = v * 16'u64 + digit
    return (true, v)
  if part.len > 1 and part[0] == '0':
    var v = 0'u64
    for i in 1 ..< part.len:
      let ch = part[i]
      if not isOctalDigit(ch):
        return (false, 0'u64)
      let digit = uint64(ord(ch) - ord('0'))
      if v > (0xFFFFFFFF'u64 - digit) div 8'u64:
        return (false, 0'u64)
      v = v * 8'u64 + digit
    return (true, v)
  for c in part:
    if not isDecDigit(c):
      return (false, 0'u64)
  var v: uint64 = 0
  try:
    if parseBiggestUInt(part, v) != part.len:
      return (false, 0'u64)
  except ValueError:
    return (false, 0'u64)
  if v > 0xFFFFFFFF'u64:
    return (false, 0'u64)
  result = (true, v)

proc tryParseInetAtonIpv4*(host: string): Option[uint32] =
  ## Décode les formes IPv4 décimales, hexadécimales, octales et abrégées (1 à 4 segments).
  if host.len == 0 or host[0] == '.' or host[^1] == '.':
    return none(uint32)
  let parts = host.split('.')
  if parts.len < 1 or parts.len > 4:
    return none(uint32)
  var nums: seq[uint64] = @[]
  for p in parts:
    let parsed = parseInetAtonPart(p)
    if not parsed.ok:
      return none(uint32)
    nums.add(parsed.val)

  case parts.len
  of 1:
    if nums[0] > 0xFFFFFFFF'u64:
      return none(uint32)
    result = some(uint32(nums[0]))
  of 2:
    if nums[0] > 0xFF'u64 or nums[1] > 0xFFFFFF'u64:
      return none(uint32)
    result = some(uint32((nums[0] shl 24) or nums[1]))
  of 3:
    if nums[0] > 0xFF'u64 or nums[1] > 0xFF'u64 or nums[2] > 0xFFFF'u64:
      return none(uint32)
    result = some(uint32((nums[0] shl 24) or (nums[1] shl 16) or nums[2]))
  of 4:
    for n in nums:
      if n > 0xFF'u64:
        return none(uint32)
    result = some(uint32((nums[0] shl 24) or (nums[1] shl 16) or (nums[2] shl 8) or nums[3]))
  else:
    result = none(uint32)

proc ipv4BytesToU32(b0, b1, b2, b3: uint8): uint32 =
  result = (uint32(b0) shl 24) or (uint32(b1) shl 16) or (uint32(b2) shl 8) or uint32(b3)

proc isBlockedIpv4*(ip: uint32): bool =
  ## Indique si une adresse IPv4 appartient aux plages privées, loopback, link-local, CGNAT ou réservées.
  let firstOctet = ip shr 24
  if firstOctet == 0'u32:
    return true # 0.0.0.0/8
  if firstOctet == 10'u32:
    return true # 10.0.0.0/8
  if (ip and 0xFFC00000'u32) == 0x64400000'u32:
    return true # 100.64.0.0/10 (CGNAT)
  if firstOctet == 127'u32:
    return true # 127.0.0.0/8
  if (ip shr 16) == 0xA9FE'u32:
    return true # 169.254.0.0/16 (link-local / metadata)
  if (ip and 0xFFF00000'u32) == 0xAC100000'u32:
    return true # 172.16.0.0/12
  if (ip shr 8) == 0xC00000'u32:
    return true # 192.0.0.0/24
  if (ip shr 16) == 0xC0A8'u32:
    return true # 192.168.0.0/16
  if (ip and 0xFFFE0000'u32) == 0xC6120000'u32:
    return true # 198.18.0.0/15
  if firstOctet >= 224'u32:
    return true # 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
  result = false

proc isBlockedIpv6*(ip: IpAddress): bool =
  ## Indique si une adresse IPv6 (ou encapsulant IPv4) est non publique ou réservée.
  if ip.family != IpAddressFamily.IPv6:
    return true
  let b = ip.address_v6
  var allZero = true
  for i in 0 .. 15:
    if b[i] != 0'u8:
      allZero = false
      break
  if allZero:
    return true # ::/128

  var isLoopback = true
  for i in 0 .. 14:
    if b[i] != 0'u8:
      isLoopback = false
      break
  if isLoopback and b[15] == 1'u8:
    return true # ::1/128

  if (b[0] and 0xFE'u8) == 0xFC'u8:
    return true # fc00::/7 (ULA)
  if b[0] == 0xFE'u8 and (b[1] and 0xC0'u8) == 0x80'u8:
    return true # fe80::/10 (link-local)
  if b[0] == 0xFE'u8 and (b[1] and 0xC0'u8) == 0xC0'u8:
    return true # fec0::/10 (RFC 3879 site-local)
  if b[0] == 0xFF'u8:
    return true # ff00::/8 (multicast)

  # ::ffff:0:0/96 (IPv4-mapped IPv6)
  var mappedPrefix = true
  for i in 0 .. 9:
    if b[i] != 0'u8:
      mappedPrefix = false
      break
  if mappedPrefix and b[10] == 0xFF'u8 and b[11] == 0xFF'u8:
    return isBlockedIpv4(ipv4BytesToU32(b[12], b[13], b[14], b[15]))

  # ::ffff:0:0/96 (RFC 2765 IPv4-translated IPv6)
  var translatedPrefix = true
  for i in 0 .. 7:
    if b[i] != 0'u8:
      translatedPrefix = false
      break
  if translatedPrefix and b[8] == 0xFF'u8 and b[9] == 0xFF'u8 and b[10] == 0'u8 and b[11] == 0'u8:
    return true

  # ::/96 (IPv4-compatible IPv6)
  var compatPrefix = true
  for i in 0 .. 11:
    if b[i] != 0'u8:
      compatPrefix = false
      break
  if compatPrefix:
    return isBlockedIpv4(ipv4BytesToU32(b[12], b[13], b[14], b[15]))

  # 64:ff9b::/96 (NAT64) et 64:ff9b:1::/48
  if b[0] == 0x00'u8 and b[1] == 0x64'u8 and b[2] == 0xFF'u8 and b[3] == 0x9B'u8:
    var nat64Zero = true
    for i in 4 .. 11:
      if b[i] != 0'u8:
        nat64Zero = false
        break
    if nat64Zero:
      return isBlockedIpv4(ipv4BytesToU32(b[12], b[13], b[14], b[15]))
    if b[4] == 0x00'u8 and b[5] == 0x01'u8:
      return true

  # 2002::/16 (6to4)
  if b[0] == 0x20'u8 and b[1] == 0x02'u8:
    return isBlockedIpv4(ipv4BytesToU32(b[2], b[3], b[4], b[5]))

  # 2001::/32 (Teredo)
  if b[0] == 0x20'u8 and b[1] == 0x01'u8 and b[2] == 0x00'u8 and b[3] == 0x00'u8:
    return true

  # 100::/64 (Discard-Only)
  if b[0] == 0x01'u8 and b[1] == 0x00'u8:
    var discZero = true
    for i in 2 .. 7:
      if b[i] != 0'u8:
        discZero = false
        break
    if discZero:
      return true

  result = false

proc normalizeHostForCheck(rawHost: string): string =
  var h = rawHost.strip().toLowerAscii()
  if h.len >= 2 and h[0] == '[' and h[^1] == ']':
    h = h[1 .. ^2]
  while h.len > 0 and h[^1] == '.':
    h = h[0 .. ^2]
  result = h

proc isBlockedIp*(ipStr: string): bool =
  ## Vérifie si une chaîne IP (IPv4 standard/obfusquée ou IPv6) cible un réseau non public.
  let raw = ipStr.strip()
  if raw.len == 0 or '%' in raw:
    return true
  let h = normalizeHostForCheck(raw)
  if h.len == 0:
    return true
  let atonOpt = tryParseInetAtonIpv4(h)
  if atonOpt.isSome:
    return isBlockedIpv4(atonOpt.get())
  try:
    let parsed = parseIpAddress(h)
    if parsed.family == IpAddressFamily.IPv4:
      let b = parsed.address_v4
      return isBlockedIpv4(ipv4BytesToU32(b[0], b[1], b[2], b[3]))
    else:
      return isBlockedIpv6(parsed)
  except ValueError:
    result = true

proc isBlockedHostname(host: string): bool =
  const BlockedExact = [
    "localhost", "localhost.localdomain", "ip6-localhost", "ip6-loopback",
    "broadcasthost", "metadata", "metadata.google.internal"
  ]
  const BlockedSuffixes = [
    ".localhost", ".local", ".internal", ".localhost.localdomain"
  ]
  if host in BlockedExact:
    return true
  for sfx in BlockedSuffixes:
    if host.endsWith(sfx):
      return true
  result = false

proc isLiteralIpHost(host: string): bool =
  let h = normalizeHostForCheck(host)
  if h.len == 0:
    return false
  if tryParseInetAtonIpv4(h).isSome:
    return true
  result = isIpAddress(h)

proc checkUrlSsrfStatic*(url: string): Option[string] =
  ## Applique la validation statique SSRF sur le schéma, l'autorité, le port, l'hôte et les plages IP.
  let trimmed = url.strip()
  if trimmed.len == 0:
    return some("Empty URL is forbidden")
  for ch in url:
    if ord(ch) < 0x20 or ord(ch) == 0x7F:
      return some("SSRF blocked URL containing control characters")
    if ch == '\\':
      return some("SSRF blocked URL containing backslash")

  var parsed: Uri
  try:
    parsed = parseUri(trimmed)
  except CatchableError as e:
    return some("Invalid URL: " & e.msg)

  let schemeLow = parsed.scheme.toLowerAscii()
  if schemeLow notin ["http", "https"]:
    return some("Disallowed URL scheme '" & parsed.scheme & "': only http/https allowed")

  if parsed.username.len > 0 or parsed.password.len > 0:
    return some("SSRF blocked URL containing userinfo credentials")
  let afterSchemeIdx = trimmed.find("://")
  if afterSchemeIdx >= 0:
    let rest = trimmed[afterSchemeIdx + 3 .. ^1]
    let authEnd = rest.find({'/', '?', '#'})
    let authority = if authEnd >= 0: rest[0 ..< authEnd] else: rest
    if '@' in authority:
      return some("SSRF blocked URL containing '@' in authority")

  if parsed.port.len > 0:
    try:
      let pNum = parseInt(parsed.port)
      if pNum < 1 or pNum > 65535:
        return some("Invalid URL port: " & parsed.port)
    except ValueError:
      return some("Invalid URL port: " & parsed.port)

  if '%' in parsed.hostname:
    return some("SSRF blocked IPv6 zone ID in host")

  let normHost = normalizeHostForCheck(parsed.hostname)
  if normHost.len == 0:
    return some("Missing hostname in URL")

  if isBlockedHostname(normHost):
    return some("SSRF blocked loopback/internal hostname: " & normHost)

  let atonOpt = tryParseInetAtonIpv4(normHost)
  if atonOpt.isSome:
    if isBlockedIpv4(atonOpt.get()):
      return some("SSRF blocked private/loopback IPv4 address: " & normHost)
    return none(string)

  try:
    let ipAddr = parseIpAddress(normHost)
    if ipAddr.family == IpAddressFamily.IPv4:
      let b = ipAddr.address_v4
      if isBlockedIpv4(ipv4BytesToU32(b[0], b[1], b[2], b[3])):
        return some("SSRF blocked private/loopback IPv4 address: " & normHost)
    else:
      if isBlockedIpv6(ipAddr):
        return some("SSRF blocked private/loopback IPv6 address: " & normHost)
  except ValueError:
    discard

  result = none(string)

proc defaultDnsResolver*(): DnsResolver =
  ## Construit le résolveur DNS système via getAddrInfo (AF_UNSPEC).
  result = DnsResolver(
    resolve: proc(host: string, port: int): tuple[ok: bool, ips: seq[string], error: string] {.gcsafe.} =
      var ips: seq[string] = @[]
      var head: ptr AddrInfo = nil
      try:
        head = getAddrInfo(host, Port(port), Domain.AF_UNSPEC)
        var cur = head
        while cur != nil:
          if cur.ai_addr != nil and cur.ai_family in [cint(AF_INET), cint(AF_INET6)]:
            var ipAddr: IpAddress
            var outPort: Port
            fromSockAddr(cur.ai_addr[], cur.ai_addrlen, ipAddr, outPort)
            discard outPort
            let s = $ipAddr
            if s.len > 0 and s notin ips:
              ips.add(s)
          cur = cur.ai_next
        if ips.len == 0:
          return (false, @[], "DNS resolution returned no addresses for " & host)
        result = (true, ips, "")
      except CatchableError as e:
        result = (false, @[], "DNS resolution failed for " & host & ": " & e.msg)
      finally:
        if head != nil:
          freeAddrInfo(head)
  )

proc checkResolvedDns*(host: string, port: int, resolver: DnsResolver): Option[string] =
  ## Vérifie en mode live que toutes les IP résolues par DNS sont publiques (protection DNS rebinding).
  if resolver.resolve.isNil:
    return some("DNS resolver is not configured")
  let dnsRes = resolver.resolve(host, port)
  if not dnsRes.ok:
    return some("SSRF DNS resolution failed: " & dnsRes.error)
  if dnsRes.ips.len == 0:
    return some("SSRF DNS resolution returned empty address list for " & host)
  for ip in dnsRes.ips:
    if isBlockedIp(ip):
      return some("SSRF blocked private/loopback DNS IP (" & ip & ") for host " & host)
  result = none(string)

proc startsWithIgnoreCaseAt(s: string, idx: int, pat: string): bool =
  if idx + pat.len > s.len:
    return false
  for i in 0 ..< pat.len:
    if toLowerAscii(s[idx + i]) != toLowerAscii(pat[i]):
      return false
  result = true

proc matchClosingTagAt(s: string, idx: int, tagName: string): int =
  ## Retourne l'indice après '>' si </tagName ...> correspond à idx, sinon -1.
  let prefix = "</" & tagName
  if not startsWithIgnoreCaseAt(s, idx, prefix):
    return -1
  var j = idx + prefix.len
  if j >= s.len or s[j] notin {' ', '\t', '\r', '\n', '>'}:
    return -1
  while j < s.len and s[j] != '>':
    j = j + 1
  if j < s.len and s[j] == '>':
    return j + 1
  result = s.len

proc matchOpeningIgnoredTag(s: string, idx: int): string =
  for t in ["script", "style", "noscript"]:
    let prefix = "<" & t
    if startsWithIgnoreCaseAt(s, idx, prefix):
      let after = idx + prefix.len
      if after < s.len and s[after] in {' ', '\t', '\r', '\n', '>', '/'}:
        return t
  result = ""

proc decodeHtmlEntity(s: string, ampIdx: int): tuple[ok: bool, text: string, nextIdx: int] =
  let maxScan = min(s.len, ampIdx + 16)
  var semi = -1
  for j in ampIdx + 1 ..< maxScan:
    if s[j] == ';':
      semi = j
      break
    if s[j] in {' ', '\t', '\n', '\r', '<', '&'}:
      break
  if semi < 0:
    return (false, "", ampIdx)

  let ent = s[ampIdx + 1 ..< semi]
  if ent.len == 0:
    return (false, "", ampIdx)
  let low = ent.toLowerAscii()
  case low
  of "amp": return (true, "&", semi + 1)
  of "lt": return (true, "<", semi + 1)
  of "gt": return (true, ">", semi + 1)
  of "quot": return (true, "\"", semi + 1)
  of "apos": return (true, "'", semi + 1)
  of "nbsp": return (true, " ", semi + 1)
  else:
    if ent[0] == '#':
      var cp = 0
      if ent.len >= 3 and ent[1] in {'x', 'X'}:
        let hexPart = ent[2 .. ^1]
        var okHex = true
        for ch in hexPart:
          if not isHexDigit(ch):
            okHex = false
            break
        if not okHex or parseHex(hexPart, cp) != hexPart.len:
          return (false, "", ampIdx)
      elif ent.len >= 2:
        let decPart = ent[1 .. ^1]
        for ch in decPart:
          if not isDecDigit(ch):
            return (false, "", ampIdx)
        try:
          cp = parseInt(decPart)
        except ValueError:
          return (false, "", ampIdx)
      else:
        return (false, "", ampIdx)
      if cp <= 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF):
        return (true, " ", semi + 1)
      return (true, toUTF8(Rune(cp)), semi + 1)
  result = (false, "", ampIdx)

proc truncateUtf8Chars*(text: string, maxChars: int): string =
  ## Tronque proprement une chaîne UTF-8 à au plus maxChars runes.
  if maxChars <= 0:
    return text
  var count = 0
  var i = 0
  while i < text.len and count < maxChars:
    let rl = runeLenAt(text, i)
    let step = if rl > 0: rl else: 1
    if i + step > text.len:
      break
    i = i + step
    count = count + 1
  result = text[0 ..< i]

proc htmlToText*(rawHtml: string, maxChars: int = DefaultHtmlMaxChars): string =
  ## Convertit du HTML brut en texte propre sans std/re (supprime commentaires, script/style/noscript et balises).
  var buf = newStringOfCap(rawHtml.len)
  var i = 0
  var lastWasSpace = true

  template pushSpace() =
    if not lastWasSpace:
      buf.add(' ')
      lastWasSpace = true

  template pushText(txt: string) =
    for c in txt:
      if c in {' ', '\t', '\n', '\r', '\f', '\v'}:
        pushSpace()
      else:
        buf.add(c)
        lastWasSpace = false

  while i < rawHtml.len:
    let ch = rawHtml[i]
    if ch == '<':
      if startsWithIgnoreCaseAt(rawHtml, i, "<!--"):
        let closeIdx = rawHtml.find("-->", i + 4)
        if closeIdx < 0:
          i = rawHtml.len
        else:
          i = closeIdx + 3
        pushSpace()
        continue
      let ignoredTag = matchOpeningIgnoredTag(rawHtml, i)
      if ignoredTag.len > 0:
        let tagGt = rawHtml.find('>', i + 1)
        if tagGt < 0:
          i = rawHtml.len
          break
        var k = tagGt + 1
        var closedAt = -1
        while k < rawHtml.len:
          if rawHtml[k] == '<':
            let m = matchClosingTagAt(rawHtml, k, ignoredTag)
            if m >= 0:
              closedAt = m
              break
          k = k + 1
        i = if closedAt >= 0: closedAt else: rawHtml.len
        pushSpace()
        continue
      let closeTag = rawHtml.find('>', i + 1)
      if closeTag < 0:
        i = rawHtml.len
      else:
        i = closeTag + 1
      pushSpace()
      continue
    if ch == '&':
      let ent = decodeHtmlEntity(rawHtml, i)
      if ent.ok:
        pushText(ent.text)
        i = ent.nextIdx
        continue
    if ch in {' ', '\t', '\n', '\r', '\f', '\v'}:
      pushSpace()
      i = i + 1
    else:
      buf.add(ch)
      lastWasSpace = false
      i = i + 1

  let cleaned = buf.strip()
  if maxChars > 0:
    result = truncateUtf8Chars(cleaned, maxChars)
  else:
    result = cleaned

proc resolveFixturePath(fixturePath: string): string =
  if fixturePath.strip().len > 0:
    result = fixturePath.strip()
  else:
    result = getEnv("NIMGRAPH_WEB_FIXTURES", "").strip()

proc loadWebFixtures(path: string): tuple[ok: bool, root: JsonNode, error: string] =
  if path.len == 0 or not fileExists(path):
    return (false, nil, "Offline web fixtures not configured")
  try:
    let parsed = parseJson(readFile(path))
    if parsed.kind != JObject:
      return (false, nil, "Invalid web fixtures JSON: expected object")
    if not parsed.hasKey("schemaVersion") or parsed["schemaVersion"].kind != JString or
       parsed["schemaVersion"].getStr() != "1.0":
      return (false, nil, "Invalid web fixtures schemaVersion (expected \"1.0\")")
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
        return (false, @[], fx.error)
      if not fx.root.hasKey("searchResults") or fx.root["searchResults"].kind != JArray:
        return (true, @[], "")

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
        return HttpFetchResponse(ok: false, status: 0, url: url, error: "Offline network disabled: " & fx.error)
      if not fx.root.hasKey("pages") or fx.root["pages"].kind != JObject or not fx.root["pages"].hasKey(url):
        return HttpFetchResponse(ok: false, status: 404, url: url, error: "URL not found in offline fixture cache: " & url)
      let page = fx.root["pages"][url]
      if page.kind != JObject:
        return HttpFetchResponse(ok: false, status: 500, url: url, error: "Invalid fixture page entry for " & url)
      let status = if page.hasKey("status") and page["status"].kind == JInt: page["status"].getInt() else: 200
      let ct = if page.hasKey("contentType") and page["contentType"].kind == JString: page["contentType"].getStr() else: "text/html"
      let body = if page.hasKey("body") and page["body"].kind == JString: page["body"].getStr() else: ""
      if body.len > maxBytes:
        return HttpFetchResponse(ok: false, status: status, url: url, contentType: ct,
          error: "Response body exceeds maxBytes limit (" & $maxBytes & ")")
      if status >= 400:
        return HttpFetchResponse(ok: false, status: status, url: url, contentType: ct, body: body,
          error: "HTTP error status " & $status & " for " & url)
      result = HttpFetchResponse(ok: true, status: status, url: url, contentType: ct, body: body, error: "")
  )

proc effectivePortForUri(u: Uri): int =
  if u.port.len > 0:
    try:
      return parseInt(u.port)
    except ValueError:
      return 80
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
    return HttpFetchResponse(ok: false, url: initialUrl, error: "HTTP transport callback is nil")
  var curUrl = initialUrl
  var hops = 0
  while true:
    let ssrfErr = checkUrlSsrfStatic(curUrl)
    if ssrfErr.isSome:
      return HttpFetchResponse(ok: false, url: curUrl, error: ssrfErr.get())

    let parsed = parseUri(curUrl)
    let normHost = normalizeHostForCheck(parsed.hostname)
    if not isLiteralIpHost(normHost):
      let dnsErr = checkResolvedDns(normHost, effectivePortForUri(parsed), dnsResolver)
      if dnsErr.isSome:
        return HttpFetchResponse(ok: false, url: curUrl, error: dnsErr.get())

    let resp = rawGet(curUrl, timeoutMs)
    if resp.status in [301, 302, 303, 307, 308]:
      let loc = resp.location.strip()
      if loc.len == 0:
        return HttpFetchResponse(ok: false, status: resp.status, url: curUrl,
          error: "HTTP redirect (" & $resp.status & ") missing Location header")
      hops = hops + 1
      if hops > maxRedirects:
        return HttpFetchResponse(ok: false, status: resp.status, url: curUrl,
          error: "Too many HTTP redirects (>" & $maxRedirects & ")")
      try:
        curUrl = $combine(parsed, parseUri(loc))
      except CatchableError as e:
        return HttpFetchResponse(ok: false, status: resp.status, url: curUrl,
          error: "Invalid redirect URL: " & e.msg)
      continue

    if not resp.ok:
      var failed = resp
      if failed.url.len == 0:
        failed.url = curUrl
      return failed

    if resp.body.len > maxBytes:
      return HttpFetchResponse(ok: false, status: resp.status, url: curUrl, contentType: resp.contentType,
        error: "Response body exceeds maxBytes limit (" & $maxBytes & ")")

    if resp.status >= 400:
      return HttpFetchResponse(ok: false, status: resp.status, url: curUrl, contentType: resp.contentType,
        body: resp.body, error: "HTTP error status " & $resp.status & " for " & curUrl)

    var okResp = resp
    if okResp.url.len == 0:
      okResp.url = curUrl
    return okResp

proc readStreamBounded*(s: Stream, maxBytes: int): tuple[ok: bool, body: string] =
  ## Lit un flux jusqu'à maxBytes + 1 octets pour rejeter tôt les réponses surdimensionnées.
  if maxBytes <= 0:
    return (false, "")
  if s.isNil:
    return (true, "")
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
      return (false, "")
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
            return HttpFetchResponse(
              ok: true,
              status: codeInt,
              url: targetUrl,
              contentType: ct,
              body: "",
              error: "",
              location: loc
            )
          if resp.headers != nil and resp.headers.hasKey("content-length"):
            let clRaw = ($resp.headers["content-length"]).strip()
            var clVal: BiggestInt = 0
            if clRaw.len > 0 and parseBiggestInt(clRaw, clVal) == clRaw.len and clVal > BiggestInt(maxBytes):
              return HttpFetchResponse(
                ok: false,
                status: codeInt,
                url: targetUrl,
                contentType: ct,
                error: "Response body exceeds maxBytes limit (" & $maxBytes & ")"
              )
          let readRes = readStreamBounded(resp.bodyStream, maxBytes)
          if not readRes.ok:
            return HttpFetchResponse(
              ok: false,
              status: codeInt,
              url: targetUrl,
              contentType: ct,
              error: "Response body exceeds maxBytes limit (" & $maxBytes & ")"
            )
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
        return (false, @[], "Live search HttpFetcher is nil")
      let endpoint = "https://api.duckduckgo.com/?q=" & encodeUrl(query) & "&format=json&no_html=1&skip_disambig=1"
      let resp = f.fetch(endpoint, DefaultMaxFetchBytes, DefaultFetchTimeoutMs)
      if not resp.ok:
        return (false, @[], resp.error)
      try:
        let doc = parseJson(resp.body)
        if doc.kind != JObject:
          return (false, @[], "Unexpected DuckDuckGo JSON payload")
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
        return toolErr("Missing or invalid string argument 'query'")
      let query = args["query"].getStr().strip()
      if query.len == 0:
        return toolErr("Empty web_search query")

      var limit = 5
      if args.hasKey("limit") and args["limit"].kind != JNull:
        if args["limit"].kind != JInt:
          return toolErr("Argument 'limit' must be an integer")
        limit = args["limit"].getInt()
        if limit <= 0:
          return toolErr("web_search limit must be > 0")
      limit = min(limit, 50)

      if sb.search.isNil:
        return toolErr("Web search backend is not configured")
      try:
        let sRes = sb.search(query, limit)
        if not sRes.ok:
          return toolErr(if sRes.error.len > 0: sRes.error else: "web_search backend failed")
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
        return toolErr("Missing or invalid string argument 'url'")
      let url = args["url"].getStr().strip()
      let ssrfErr = checkUrlSsrfStatic(url)
      if ssrfErr.isSome:
        return toolErr(ssrfErr.get())

      var maxBytes = DefaultMaxFetchBytes
      if args.hasKey("maxBytes") and args["maxBytes"].kind != JNull:
        if args["maxBytes"].kind != JInt:
          return toolErr("Argument 'maxBytes' must be an integer")
        maxBytes = args["maxBytes"].getInt()
        if maxBytes <= 0:
          return toolErr("Argument 'maxBytes' must be > 0")
        maxBytes = min(maxBytes, MaxFetchBytesCap)

      var maxChars = DefaultHtmlMaxChars
      if args.hasKey("maxChars") and args["maxChars"].kind != JNull:
        if args["maxChars"].kind != JInt:
          return toolErr("Argument 'maxChars' must be an integer")
        maxChars = args["maxChars"].getInt()
        if maxChars <= 0:
          return toolErr("Argument 'maxChars' must be > 0")

      var timeoutMs = DefaultFetchTimeoutMs
      if args.hasKey("timeoutMs") and args["timeoutMs"].kind != JNull:
        if args["timeoutMs"].kind != JInt:
          return toolErr("Argument 'timeoutMs' must be an integer")
        timeoutMs = args["timeoutMs"].getInt()
        if timeoutMs <= 0:
          return toolErr("Argument 'timeoutMs' must be > 0")
        timeoutMs = clamp(timeoutMs, 100, 60_000)

      if hf.fetch.isNil:
        return toolErr("HTTP fetcher is not configured")
      try:
        let resp = hf.fetch(url, maxBytes, timeoutMs)
        if not resp.ok:
          return toolErr(if resp.error.len > 0: resp.error else: "web_fetch failed for " & url)
        if resp.body.len > maxBytes:
          return toolErr("Response body exceeds maxBytes limit (" & $maxBytes & ")")
        if resp.status >= 400:
          return toolErr("HTTP error status " & $resp.status & " for " & url)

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
