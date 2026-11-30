## Garde SSRF (IP, hôte, URL, DNS) pour les outils web (SPEC 8.3, R21, R29, C11.3, SI-21).
import std/[nativesockets, net, options, parseutils, strutils, uri]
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

proc normalizeHostForCheck*(rawHost: string): string =
  ## Normalise un hôte (casse, crochets IPv6, point final) avant les contrôles SSRF.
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

proc isLiteralIpHost*(host: string): bool =
  ## Indique si l'hôte est une adresse IP littérale (IPv4 inet_aton ou parseIpAddress).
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
