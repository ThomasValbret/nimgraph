## Moteur de rendu CLI ANSI coloré multi-interlocuteurs juxtaposé et flux (P6, R3, R38).
import std/[json, strutils, tables, unicode]
import ../core/[ids, types]

const
  AnsiReset* = "\e[0m"
  AnsiPalettePrimary* = [
    "\e[36m", # cyan
    "\e[32m", # green
    "\e[33m", # yellow
    "\e[35m", # magenta
    "\e[34m", # blue
    "\e[31m"  # red
  ]
  AnsiPaletteExtended* = [
    "\e[36m", # cyan
    "\e[32m", # green
    "\e[33m", # yellow
    "\e[35m", # magenta
    "\e[34m", # blue
    "\e[31m", # red
    "\e[96m", # bright cyan
    "\e[92m", # bright green
    "\e[93m", # bright yellow
    "\e[95m", # bright magenta
    "\e[94m", # bright blue
    "\e[91m"  # bright red
  ]

proc namedColorToAnsi*(colorName: string): string =
  ## Convertit un nom de couleur RoleSpec en séquence SGR ANSI ou vide si inconnu.
  case colorName.strip().toLowerAscii()
  of "cyan": result = "\e[36m"
  of "green": result = "\e[32m"
  of "yellow": result = "\e[33m"
  of "magenta": result = "\e[35m"
  of "blue": result = "\e[34m"
  of "red": result = "\e[31m"
  of "bright_cyan": result = "\e[96m"
  of "bright_green": result = "\e[92m"
  of "bright_yellow": result = "\e[93m"
  of "bright_magenta": result = "\e[95m"
  of "bright_blue": result = "\e[94m"
  of "bright_red": result = "\e[91m"
  else: result = ""

proc isColorEnabled*(noColorFlag: bool, noColorEnv: string = ""): bool =
  ## Détermine si les séquences ANSI sont actives (actives par défaut sauf --no-color ou NO_COLOR).
  result = (not noColorFlag) and (noColorEnv.len == 0)

proc isZeroWidthCode(cp: int): bool =
  if cp < 0x20 or (cp >= 0x7F and cp <= 0x9F):
    result = true
    return
  if cp == 0x00AD or cp == 0x061C or cp == 0x0670 or cp == 0x070F or cp == 0x0711 or cp == 0xFEFF:
    result = true
    return
  if (cp >= 0x0300 and cp <= 0x036F) or
     (cp >= 0x0483 and cp <= 0x0489) or
     (cp >= 0x0591 and cp <= 0x05BD) or
     (cp >= 0x0600 and cp <= 0x0605) or
     (cp >= 0x0610 and cp <= 0x061A) or
     (cp >= 0x064B and cp <= 0x065F) or
     (cp >= 0x06D6 and cp <= 0x06ED) or
     (cp >= 0x0730 and cp <= 0x074A) or
     (cp >= 0x1AB0 and cp <= 0x1AFF) or
     (cp >= 0x1DC0 and cp <= 0x1DFF) or
     (cp >= 0x200B and cp <= 0x200F) or
     (cp >= 0x202A and cp <= 0x202E) or
     (cp >= 0x2060 and cp <= 0x206F) or
     (cp >= 0x20D0 and cp <= 0x20FF) or
     (cp >= 0xFE00 and cp <= 0xFE0F) or
     (cp >= 0xFE20 and cp <= 0xFE2F) or
     (cp >= 0xE0100 and cp <= 0xE01EF):
    result = true
    return
  result = false

proc isWideCode(cp: int): bool =
  if (cp >= 0x1100 and cp <= 0x115F) or
     (cp >= 0x231A and cp <= 0x231B) or
     (cp >= 0x2329 and cp <= 0x232A) or
     (cp >= 0x23E9 and cp <= 0x23F3) or
     (cp >= 0x25FD and cp <= 0x25FE) or
     (cp >= 0x2614 and cp <= 0x2615) or
     (cp >= 0x2630 and cp <= 0x2637) or
     (cp >= 0x2648 and cp <= 0x2653) or
     cp == 0x267F or
     (cp >= 0x268A and cp <= 0x268F) or
     cp == 0x2693 or cp == 0x26A1 or
     (cp >= 0x26AA and cp <= 0x26AB) or
     (cp >= 0x26BD and cp <= 0x26BE) or
     (cp >= 0x26C4 and cp <= 0x26C5) or
     cp == 0x26CE or cp == 0x26D4 or cp == 0x26EA or
     (cp >= 0x26F2 and cp <= 0x26F5) or
     cp == 0x26FA or cp == 0x26FD or
     cp == 0x2705 or (cp >= 0x270A and cp <= 0x270B) or
     cp == 0x2728 or cp == 0x274C or cp == 0x274E or
     (cp >= 0x2753 and cp <= 0x2755) or
     cp == 0x2757 or (cp >= 0x2795 and cp <= 0x2797) or
     cp == 0x27B0 or cp == 0x27BF or
     (cp >= 0x2B1B and cp <= 0x2B1C) or
     cp == 0x2B50 or cp == 0x2B55 or
     (cp >= 0x2E80 and cp <= 0x303E) or
     (cp >= 0x3041 and cp <= 0x3247) or
     (cp >= 0x3250 and cp <= 0xA4C6) or
     (cp >= 0xA960 and cp <= 0xA97C) or
     (cp >= 0xAC00 and cp <= 0xD7A3) or
     (cp >= 0xF900 and cp <= 0xFAFF) or
     (cp >= 0xFE10 and cp <= 0xFE19) or
     (cp >= 0xFE30 and cp <= 0xFE6B) or
     (cp >= 0xFF01 and cp <= 0xFF60) or
     (cp >= 0xFFE0 and cp <= 0xFFE6) or
     (cp >= 0x16FE0 and cp <= 0x18D08) or
     (cp >= 0x1AFF0 and cp <= 0x1B2FB) or
     (cp >= 0x1D300 and cp <= 0x1D376) or
     cp == 0x1F004 or cp == 0x1F0CF or cp == 0x1F18E or
     (cp >= 0x1F191 and cp <= 0x1F19A) or
     (cp >= 0x1F200 and cp <= 0x1F265) or
     (cp >= 0x1F300 and cp <= 0x1F6FF) or
     (cp >= 0x1F7E0 and cp <= 0x1F7F0) or
     (cp >= 0x1F90C and cp <= 0x1FAFF) or
     (cp >= 0x20000 and cp <= 0x3FFFF):
    result = true
    return
  result = false

proc runeDisplayWidth*(r: Rune): int =
  ## Calcule la largeur d'affichage en colonnes d'un Rune UTF-8 (0 combinant, 2 CJK/emoji, 1 standard).
  let cp = int(r)
  if isZeroWidthCode(cp):
    result = 0
  elif isWideCode(cp):
    result = 2
  else:
    result = 1

proc ansiSeqLenAt(s: string, idx: int): int =
  if idx + 1 >= s.len or s[idx] != '\e':
    result = 0
    return
  if s[idx + 1] == '[':
    var j = idx + 2
    while j < s.len:
      let ch = s[j]
      if ch >= '@' and ch <= '~':
        result = (j - idx) + 1
        return
      j = j + 1
    result = s.len - idx
    return
  elif s[idx + 1] == ']':
    var j = idx + 2
    while j < s.len:
      if s[j] == '\a':
        result = (j - idx) + 1
        return
      if s[j] == '\e' and j + 1 < s.len and s[j + 1] == '\\':
        result = (j - idx) + 2
        return
      j = j + 1
    result = s.len - idx
    return
  result = 2

proc stripAnsi*(s: string): string =
  ## Supprime toutes les séquences d'échappement ANSI d'une chaîne.
  var outStr = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '\e':
      let seqLen = ansiSeqLenAt(s, i)
      i = i + max(1, seqLen)
    else:
      outStr.add(s[i])
      i = i + 1
  result = outStr

proc visibleWidth*(s: string): int =
  ## Calcule la largeur d'affichage visible en ignorant les séquences ANSI.
  let plain = stripAnsi(s)
  var total = 0
  for r in runes(plain):
    total = total + runeDisplayWidth(r)
  result = total

proc sanitizeDisplayText(s: string): string =
  var cleaned = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    var r: Rune
    let prevI = i
    fastRuneAt(s, i, r, doInc = true)
    let cp = int(r)
    if cp == ord('\t'):
      cleaned.add(' ')
    elif cp == ord('\n'):
      cleaned.add('\n')
    elif cp < 0x20 or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F):
      continue
    else:
      cleaned.add(s[prevI ..< i])
  result = cleaned

proc wrapVisibleLines*(text: string, width: int): seq[string] =
  ## Découpe un texte multi-lignes en respectant les runes UTF-8, séquences ANSI et largeur max.
  let maxW = if width >= 1: width else: 1
  var linesOut: seq[string] = @[]
  for rawPara in text.split('\n'):
    var cur = ""
    var curW = 0
    var i = 0
    while i < rawPara.len:
      if rawPara[i] == '\e':
        let sl = ansiSeqLenAt(rawPara, i)
        if sl > 0:
          cur.add(rawPara[i ..< i + sl])
          i = i + sl
          continue
      var r: Rune
      let prevI = i
      fastRuneAt(rawPara, i, r, doInc = true)
      let cp = int(r)
      var runeBytes = ""
      var rw = 0
      if cp == ord('\t'):
        runeBytes = " "
        rw = 1
      elif cp < 0x20 or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F):
        continue
      else:
        runeBytes = rawPara[prevI ..< i]
        rw = runeDisplayWidth(r)
      if curW > 0 and curW + rw > maxW:
        linesOut.add(cur)
        cur = runeBytes
        curW = rw
      else:
        cur.add(runeBytes)
        curW = curW + rw
    linesOut.add(cur)
  if linesOut.len == 0:
    linesOut.add("")
  result = linesOut

proc truncateAndPad*(text: string, width: int): string =
  ## Tronque sans couper de rune UTF-8 ni séquence ANSI puis complète d'espaces à largeur exacte.
  let targetW = if width >= 1: width else: 1
  let plain = sanitizeDisplayText(stripAnsi(text))
  var outStr = newStringOfCap(plain.len + targetW)
  var curW = 0
  for r in runes(plain):
    let rw = runeDisplayWidth(r)
    if curW + rw > targetW:
      break
    outStr.add($r)
    curW = curW + rw
  if curW < targetW:
    outStr.add(repeat(' ', targetW - curW))
  result = outStr

proc resolveEventInterlocutor*(ev: InfoEvent): string =
  ## Résout l'identifiant d'interlocuteur d'un InfoEvent pour le regroupement en colonnes.
  let iid = ($ev.interlocutorId).strip()
  if iid.len > 0:
    result = iid
  elif not ev.nodeId.isEmpty():
    result = $ev.nodeId
  else:
    result = "system"

proc assignInterlocutorColors*(events: seq[InfoEvent],
                               roles: seq[RoleSpec] = @[]): OrderedTable[string, string] =
  ## Assigne une couleur ANSI unique par interlocuteur selon RoleSpec.color puis la palette ordonnée.
  var roleColorMap = initOrderedTable[string, string]()
  for r in roles:
    let iid = if not r.interlocutorId.isEmpty(): $r.interlocutorId else: r.id
    if iid.len > 0 and r.color.len > 0:
      let ansi = namedColorToAnsi(r.color)
      if ansi.len > 0:
        roleColorMap[iid] = ansi
    if r.id.len > 0 and r.color.len > 0 and not roleColorMap.hasKey(r.id):
      let ansi = namedColorToAnsi(r.color)
      if ansi.len > 0:
        roleColorMap[r.id] = ansi

  var interlocutors: seq[string] = @[]
  var metaColorMap = initOrderedTable[string, string]()
  for ev in events:
    let iid = resolveEventInterlocutor(ev)
    if not (iid in interlocutors):
      interlocutors.add(iid)
    if not metaColorMap.hasKey(iid) and not ev.meta.isNil and ev.meta.kind == JObject:
      if ev.meta.hasKey("color") and ev.meta["color"].kind == JString:
        let ansi = namedColorToAnsi(ev.meta["color"].getStr())
        if ansi.len > 0:
          metaColorMap[iid] = ansi

  var usedColors: seq[string] = @[]
  var assigned = initOrderedTable[string, string]()
  for idx, iid in interlocutors:
    var chosen = ""
    if roleColorMap.hasKey(iid):
      let cand = roleColorMap[iid]
      if not (cand in usedColors):
        chosen = cand
    if chosen.len == 0 and metaColorMap.hasKey(iid):
      let cand = metaColorMap[iid]
      if not (cand in usedColors):
        chosen = cand
    if chosen.len == 0:
      for pal in AnsiPaletteExtended:
        if not (pal in usedColors):
          chosen = pal
          break
    if chosen.len == 0:
      chosen = AnsiPaletteExtended[idx mod AnsiPaletteExtended.len]
    usedColors.add(chosen)
    assigned[iid] = chosen

  result = assigned

proc formatEventBody(ev: InfoEvent): string =
  let cleanText = sanitizeDisplayText(stripAnsi(ev.text))
  case ev.kind
  of "tool":
    if cleanText.startsWith("[TOOL]"):
      result = cleanText
    else:
      result = "[TOOL] " & cleanText
  of "error":
    if cleanText.startsWith("[ERROR]"):
      result = cleanText
    else:
      result = "[ERROR] " & cleanText
  else:
    result = cleanText

proc colorizeText(colorCode, text: string, colored: bool): string =
  if not colored or colorCode.len == 0:
    result = text
  else:
    result = colorCode & text & AnsiReset

proc renderEvents*(events: seq[InfoEvent], layout: string = "juxtaposed",
                   width: int = 100, noColor: bool = false,
                   roles: seq[RoleSpec] = @[], noColorEnv: string = ""): string =
  ## Rend les InfoEvent en colonnes juxtaposées colorées ou en flux chronologique (P6, R3, R38).
  var displayEvents: seq[InfoEvent] = @[]
  for ev in events:
    if ev.kind in ["utterance", "tool", "error"]:
      displayEvents.add(ev)
  if displayEvents.len == 0:
    result = ""
    return

  var interlocutors: seq[string] = @[]
  for ev in displayEvents:
    let iid = resolveEventInterlocutor(ev)
    if not (iid in interlocutors):
      interlocutors.add(iid)

  let colorMap = assignInterlocutorColors(displayEvents, roles)
  let colored = isColorEnabled(noColor, noColorEnv)
  let effWidth = if width >= 1: width else: 1
  let n = interlocutors.len
  # Exiger >= 2 colonnes d'affichage par colonne (avail >= 2*n => effWidth >= n*5 - 3)
  let useJuxtaposed = (layout == "juxtaposed") and (n >= 2) and (effWidth >= 40) and
                      (effWidth >= n * 5 - 3)

  var linesOut: seq[string] = @[]
  if useJuxtaposed:
    let sep = " | "
    let avail = effWidth - (n - 1) * sep.len
    let baseW = avail div n
    let rem = avail mod n
    var colWidths = newSeq[int](n)
    for i in 0 ..< n:
      colWidths[i] = baseW + (if i < rem: 1 else: 0)

    var headerCells: seq[string] = @[]
    var divCells: seq[string] = @[]
    for i, iid in interlocutors:
      let cleanIid = sanitizeDisplayText(stripAnsi(iid)).replace("\n", " ")
      headerCells.add(colorizeText(colorMap[iid], truncateAndPad(cleanIid, colWidths[i]), colored))
      divCells.add(repeat('-', colWidths[i]))
    linesOut.add(headerCells.join(sep))
    linesOut.add(divCells.join("-+-"))

    var colQueues = initOrderedTable[string, seq[string]]()
    for iid in interlocutors:
      colQueues[iid] = @[]
    for ev in displayEvents:
      let iid = resolveEventInterlocutor(ev)
      colQueues[iid].add(formatEventBody(ev))

    var maxTurns = 0
    for iid in interlocutors:
      if colQueues[iid].len > maxTurns:
        maxTurns = colQueues[iid].len

    for turnIdx in 0 ..< maxTurns:
      var wrappedCols = newSeq[seq[string]](n)
      var rowHeight = 1
      for i, iid in interlocutors:
        let txt = if turnIdx < colQueues[iid].len: colQueues[iid][turnIdx] else: ""
        let wrapped = wrapVisibleLines(txt, colWidths[i])
        wrappedCols[i] = wrapped
        if wrapped.len > rowHeight:
          rowHeight = wrapped.len
      for r in 0 ..< rowHeight:
        var cells: seq[string] = @[]
        for i, iid in interlocutors:
          let rawCell = if r < wrappedCols[i].len: wrappedCols[i][r] else: ""
          cells.add(colorizeText(colorMap[iid], truncateAndPad(rawCell, colWidths[i]), colored))
        linesOut.add(cells.join(sep))
  else:
    for ev in displayEvents:
      let iid = resolveEventInterlocutor(ev)
      let cleanIid = sanitizeDisplayText(stripAnsi(iid)).replace("\n", " ")
      let colorCode = colorMap[iid]
      let rawPrefix = "[" & cleanIid & "]"
      let lineText = rawPrefix & " " & formatEventBody(ev)
      let wrapped = wrapVisibleLines(lineText, effWidth)
      for idx, wline in wrapped:
        if idx == 0:
          if wline.startsWith(rawPrefix):
            linesOut.add(colorizeText(colorCode, rawPrefix, colored) & wline[rawPrefix.len .. ^1])
          else:
            linesOut.add(colorizeText(colorCode, wline, colored))
        else:
          linesOut.add(wline)

  result = linesOut.join("\n")
