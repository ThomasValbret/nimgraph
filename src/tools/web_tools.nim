# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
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
    result = (false, 0'u64)
    return
  if part.len >= 2 and part[0] == '0' and part[1] in {'x', 'X'}:
    if part.len == 2:
      result = (false, 0'u64)
      return
    var v = 0'u64
    for i in 2 ..< part.len:
      let ch = part[i]
      if not isHexDigit(ch):
        result = (false, 0'u64)
        return
      let digit =
        if ch in {'0'..'9'}: uint64(ord(ch) - ord('0'))
        elif ch in {'a'..'f'}: uint64(ord(ch) - ord('a') + 10)
        else: uint64(ord(ch) - ord('A') + 10)
      if v > (0xFFFFFFFF'u64 - digit) div 16'u64:
        result = (false, 0'u64)
        return
      v = v * 16'u64 + digit
    result = (true, v)
    return
  if part.len > 1 and part[0] == '0':
    var v = 0'u64
    for i in 1 ..< part.len:
      let ch = part[i]
      if not isOctalDigit(ch):
        result = (false, 0'u64)
        return
      let digit = uint64(ord(ch) - ord('0'))
      if v > (0xFFFFFFFF'u64 - digit) div 8'u64:
        result = (false, 0'u64)
        return
      v = v * 8'u64 + digit
    result = (true, v)
    return
  for c in part:
    if not isDecDigit(c):
      result = (false, 0'u64)
      return
  var v: uint64 = 0
  try:
    if parseBiggestUInt(part, v) != part.len:
      result = (false, 0'u64)
      return
  except ValueError:
    result = (false, 0'u64)
    return
  if v > 0xFFFFFFFF'u64:
    result = (false, 0'u64)
    return
  result = (true, v)

proc tryParseInetAtonIpv4*(host: string): Option[uint32] =
  ## Décode les formes IPv4 décimales, hexadécimales, octales et abrégées (1 à 4 segments).
  if host.len == 0 or host[0] == '.' or host[^1] == '.':
    result = none(uint32)
    return
  let parts = host.split('.')
  if parts.len < 1 or parts.len > 4:
    result = none(uint32)
    return
  var nums: seq[uint64] = @[]
  for p in parts:
    let parsed = parseInetAtonPart(p)
    if not parsed.ok:
      result = none(uint32)
      return
    nums.add(parsed.val)

  case parts.len
  of 1:
    if nums[0] > 0xFFFFFFFF'u64:
      result = none(uint32)
      return
    result = some(uint32(nums[0]))
  of 2:
    if nums[0] > 0xFF'u64 or nums[1] > 0xFFFFFF'u64:
      result = none(uint32)
      return
    result = some(uint32((nums[0] shl 24) or nums[1]))
  of 3:
    if nums[0] > 0xFF'u64 or nums[1] > 0xFF'u64 or nums[2] > 0xFFFF'u64:
      result = none(uint32)
      return
    result = some(uint32((nums[0] shl 24) or (nums[1] shl 16) or nums[2]))
  of 4:
    for n in nums:
      if n > 0xFF'u64:
        result = none(uint32)
        return
    result = some(uint32((nums[0] shl 24) or (nums[1] shl 16) or (nums[2] shl 8) or nums[3]))
  else:
    result = none(uint32)

proc ipv4BytesToU32(b0, b1, b2, b3: uint8): uint32 =
  result = (uint32(b0) shl 24) or (uint32(b1) shl 16) or (uint32(b2) shl 8) or uint32(b3)

proc isBlockedIpv4*(ip: uint32): bool =
  ## Indique si une adresse IPv4 appartient aux plages privées, loopback, link-local, CGNAT ou réservées.
  let firstOctet = ip shr 24
  if firstOctet == 0'u32:
    result = true # 0.0.0.0/8
    return
  if firstOctet == 10'u32:
    result = true # 10.0.0.0/8
    return
  if (ip and 0xFFC00000'u32) == 0x64400000'u32:
    result = true # 100.64.0.0/10 (CGNAT)
    return
  if firstOctet == 127'u32:
    result = true # 127.0.0.0/8
    return
  if (ip shr 16) == 0xA9FE'u32:
    result = true # 169.254.0.0/16 (link-local / metadata)
    return
  if (ip and 0xFFF00000'u32) == 0xAC100000'u32:
    result = true # 172.16.0.0/12
    return
  if (ip shr 8) == 0xC00000'u32:
    result = true # 192.0.0.0/24
    return
  if (ip shr 16) == 0xC0A8'u32:
    result = true # 192.168.0.0/16
    return
  if (ip and 0xFFFE0000'u32) == 0xC6120000'u32:
    result = true # 198.18.0.0/15
    return
  if firstOctet >= 224'u32:
    result = true # 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
    return
  result = false

proc isBlockedIpv6*(ip: IpAddress): bool =
  ## Indique si une adresse IPv6 (ou encapsulant IPv4) est non publique ou réservée.
  if ip.family != IpAddressFamily.IPv6:
    result = true
    return
  let b = ip.address_v6
  var allZero = true
  for i in 0 .. 15:
    if b[i] != 0'u8:
      allZero = false
      break
  if allZero:
    result = true # ::/128
    return

  var isLoopback = true
  for i in 0 .. 14:
    if b[i] != 0'u8:
      isLoopback = false
      break
  if isLoopback and b[15] == 1'u8:
    result = true # ::1/128
    return

  if (b[0] and 0xFE'u8) == 0xFC'u8:
    result = true # fc00::/7 (ULA)
    return
  if b[0] == 0xFE'u8 and (b[1] and 0xC0'u8) == 0x80'u8:
    result = true # fe80::/10 (link-local)
    return
  if b[0] == 0xFE'u8 and (b[1] and 0xC0'u8) == 0xC0'u8:
    result = true # fec0::/10 (RFC 3879 site-local)
    return
  if b[0] == 0xFF'u8:
    result = true # ff00::/8 (multicast)
    return

  # ::ffff:0:0/96 (IPv4-mapped IPv6)
  var mappedPrefix = true
  for i in 0 .. 9:
    if b[i] != 0'u8:
      mappedPrefix = false
      break
  if mappedPrefix and b[10] == 0xFF'u8 and b[11] == 0xFF'u8:
    result = isBlockedIpv4(ipv4BytesToU32(b[12], b[13], b[14], b[15]))
    return

  # ::ffff:0:0/96 (RFC 2765 IPv4-translated IPv6)
  var translatedPrefix = true
  for i in 0 .. 7:
    if b[i] != 0'u8:
      translatedPrefix = false
      break
  if translatedPrefix and b[8] == 0xFF'u8 and b[9] == 0xFF'u8 and b[10] == 0'u8 and b[11] == 0'u8:
    result = true
    return

  # ::/96 (IPv4-compatible IPv6)
  var compatPrefix = true
  for i in 0 .. 11:
    if b[i] != 0'u8:
      compatPrefix = false
      break
  if compatPrefix:
    result = isBlockedIpv4(ipv4BytesToU32(b[12], b[13], b[14], b[15]))
    return

  # 64:ff9b::/96 (NAT64) et 64:ff9b:1::/48
  if b[0] == 0x00'u8 and b[1] == 0x64'u8 and b[2] == 0xFF'u8 and b[3] == 0x9B'u8:
    var nat64Zero = true
    for i in 4 .. 11:
      if b[i] != 0'u8:
        nat64Zero = false
        break
    if nat64Zero:
      result = isBlockedIpv4(ipv4BytesToU32(b[12], b[13], b[14], b[15]))
      return
    if b[4] == 0x00'u8 and b[5] == 0x01'u8:
      result = true
      return

  # 2002::/16 (6to4)
  if b[0] == 0x20'u8 and b[1] == 0x02'u8:
    result = isBlockedIpv4(ipv4BytesToU32(b[2], b[3], b[4], b[5]))
    return

  # 2001::/32 (Teredo)
  if b[0] == 0x20'u8 and b[1] == 0x01'u8 and b[2] == 0x00'u8 and b[3] == 0x00'u8:
    result = true
    return

  # 100::/64 (Discard-Only)
  if b[0] == 0x01'u8 and b[1] == 0x00'u8:
    var discZero = true
    for i in 2 .. 7:
      if b[i] != 0'u8:
        discZero = false
        break
    if discZero:
      result = true
      return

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
    result = true
    return
  let h = normalizeHostForCheck(raw)
  if h.len == 0:
    result = true
    return
  let atonOpt = tryParseInetAtonIpv4(h)
  if atonOpt.isSome:
    result = isBlockedIpv4(atonOpt.get())
    return
  try:
    let parsed = parseIpAddress(h)
    if parsed.family == IpAddressFamily.IPv4:
      let b = parsed.address_v4
      result = isBlockedIpv4(ipv4BytesToU32(b[0], b[1], b[2], b[3]))
      return
    else:
      result = isBlockedIpv6(parsed)
      return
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
    result = true
    return
  for sfx in BlockedSuffixes:
    if host.endsWith(sfx):
      result = true
      return
  result = false

proc isLiteralIpHost(host: string): bool =
  let h = normalizeHostForCheck(host)
  if h.len == 0:
    result = false
    return
  if tryParseInetAtonIpv4(h).isSome:
    result = true
    return
  result = isIpAddress(h)

proc checkUrlSsrfStatic*(url: string): Option[string] =
  ## Applique la validation statique SSRF sur le schéma, l'autorité, le port, l'hôte et les plages IP.
  let trimmed = url.strip()
  if trimmed.len == 0:
    result = some("Empty URL is forbidden")
    return
  for ch in url:
    if ord(ch) < 0x20 or ord(ch) == 0x7F:
      result = some("SSRF blocked URL containing control characters")
      return
    if ch == '\\':
      result = some("SSRF blocked URL containing backslash")
      return

  var parsed: Uri
  try:
    parsed = parseUri(trimmed)
  except CatchableError as e:
    result = some("Invalid URL: " & e.msg)
    return

  let schemeLow = parsed.scheme.toLowerAscii()
  if schemeLow notin ["http", "https"]:
    result = some("Disallowed URL scheme '" & parsed.scheme & "': only http/https allowed")
    return

  if parsed.username.len > 0 or parsed.password.len > 0:
    result = some("SSRF blocked URL containing userinfo credentials")
    return
  let afterSchemeIdx = trimmed.find("://")
  if afterSchemeIdx >= 0:
    let rest = trimmed[afterSchemeIdx + 3 .. ^1]
    let authEnd = rest.find({'/', '?', '#'})
    let authority = if authEnd >= 0: rest[0 ..< authEnd] else: rest
    if '@' in authority:
      result = some("SSRF blocked URL containing '@' in authority")
      return

  if parsed.port.len > 0:
    try:
      let pNum = parseInt(parsed.port)
      if pNum < 1 or pNum > 65535:
        result = some("Invalid URL port: " & parsed.port)
        return
    except ValueError:
      result = some("Invalid URL port: " & parsed.port)
      return

  if '%' in parsed.hostname:
    result = some("SSRF blocked IPv6 zone ID in host")
    return

  let normHost = normalizeHostForCheck(parsed.hostname)
  if normHost.len == 0:
    result = some("Missing hostname in URL")
    return

  if isBlockedHostname(normHost):
    result = some("SSRF blocked loopback/internal hostname: " & normHost)
    return

  let atonOpt = tryParseInetAtonIpv4(normHost)
  if atonOpt.isSome:
    if isBlockedIpv4(atonOpt.get()):
      result = some("SSRF blocked private/loopback IPv4 address: " & normHost)
      return
    result = none(string)
    return

  try:
    let ipAddr = parseIpAddress(normHost)
    if ipAddr.family == IpAddressFamily.IPv4:
      let b = ipAddr.address_v4
      if isBlockedIpv4(ipv4BytesToU32(b[0], b[1], b[2], b[3])):
        result = some("SSRF blocked private/loopback IPv4 address: " & normHost)
        return
    else:
      if isBlockedIpv6(ipAddr):
        result = some("SSRF blocked private/loopback IPv6 address: " & normHost)
        return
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
          result = (false, @[], "DNS resolution returned no addresses for " & host)
          return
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
    result = some("DNS resolver is not configured")
    return
  let dnsRes = resolver.resolve(host, port)
  if not dnsRes.ok:
    result = some("SSRF DNS resolution failed: " & dnsRes.error)
    return
  if dnsRes.ips.len == 0:
    result = some("SSRF DNS resolution returned empty address list for " & host)
    return
  for ip in dnsRes.ips:
    if isBlockedIp(ip):
      result = some("SSRF blocked private/loopback DNS IP (" & ip & ") for host " & host)
      return
  result = none(string)

proc startsWithIgnoreCaseAt(s: string, idx: int, pat: string): bool =
  if idx + pat.len > s.len:
    result = false
    return
  for i in 0 ..< pat.len:
    if toLowerAscii(s[idx + i]) != toLowerAscii(pat[i]):
      result = false
      return
  result = true

proc matchClosingTagAt(s: string, idx: int, tagName: string): int =
  ## Retourne l'indice après '>' si </tagName ...> correspond à idx, sinon -1.
  let prefix = "</" & tagName
  if not startsWithIgnoreCaseAt(s, idx, prefix):
    result = -1
    return
  var j = idx + prefix.len
  if j >= s.len or s[j] notin {' ', '\t', '\r', '\n', '>'}:
    result = -1
    return
  while j < s.len and s[j] != '>':
    j = j + 1
  if j < s.len and s[j] == '>':
    result = j + 1
    return
  result = s.len

proc matchOpeningIgnoredTag(s: string, idx: int): string =
  for t in ["script", "style", "noscript"]:
    let prefix = "<" & t
    if startsWithIgnoreCaseAt(s, idx, prefix):
      let after = idx + prefix.len
      if after < s.len and s[after] in {' ', '\t', '\r', '\n', '>', '/'}:
        result = t
        return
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
    result = (false, "", ampIdx)
    return

  let ent = s[ampIdx + 1 ..< semi]
  if ent.len == 0:
    result = (false, "", ampIdx)
    return
  let low = ent.toLowerAscii()
  case low
  of "amp":
    result = (true, "&", semi + 1)
    return
  of "lt":
    result = (true, "<", semi + 1)
    return
  of "gt":
    result = (true, ">", semi + 1)
    return
  of "quot":
    result = (true, "\"", semi + 1)
    return
  of "apos":
    result = (true, "'", semi + 1)
    return
  of "nbsp":
    result = (true, " ", semi + 1)
    return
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
          result = (false, "", ampIdx)
          return
      elif ent.len >= 2:
        let decPart = ent[1 .. ^1]
        for ch in decPart:
          if not isDecDigit(ch):
            result = (false, "", ampIdx)
            return
        try:
          cp = parseInt(decPart)
        except ValueError:
          result = (false, "", ampIdx)
          return
      else:
        result = (false, "", ampIdx)
        return
      if cp <= 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF):
        result = (true, " ", semi + 1)
        return
      result = (true, toUTF8(Rune(cp)), semi + 1)
      return
  result = (false, "", ampIdx)

proc truncateUtf8Chars*(text: string, maxChars: int): string =
  ## Tronque proprement une chaîne UTF-8 à au plus maxChars runes.
  if maxChars <= 0:
    result = text
    return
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

proc effectivePortForUri(u: Uri): int =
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
