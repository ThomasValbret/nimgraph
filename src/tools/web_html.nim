## Conversion HTML vers texte et troncature UTF-8 pour web_fetch (SPEC 8.3, C11.3, SI-21).
import std/[parseutils, strutils, unicode]
import ./web_ssrf

proc isHexDigit(c: char): bool =
  result = c in {'0'..'9', 'a'..'f', 'A'..'F'}

proc isDecDigit(c: char): bool =
  result = c in {'0'..'9'}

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
