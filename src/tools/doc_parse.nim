## Parsing Markdown/Nim et collecte de fichiers pour les outils documentaires (SPEC 8.3, R12, C11.3, SI-21).
import std/[algorithm, os, sets, strutils]
import ./types

proc isClausePrefixChar*(c: char): bool =
  ## Indique si c est un préfixe de lettre de clause (D/I/R/T/V/P/Q/M).
  result = c in {'D', 'I', 'R', 'T', 'V', 'P', 'Q', 'M'}

proc isWordBoundaryChar*(c: char): bool =
  ## Indique si c est une frontière de mot pour l'extraction de clauses.
  result = not (c in {'A'..'Z', 'a'..'z', '0'..'9', '_'})

proc parseDigitsPrefix*(s: string, idx: int): tuple[ok: bool, num: int, nextIdx: int] =
  ## Parse un préfixe décimal à partir de idx ; retourne (ok, valeur, indice suivant).
  var j = idx
  while j < s.len and s[j] in {'0'..'9'}:
    j = j + 1
  if j == idx:
    return (false, 0, idx)
  try:
    result = (true, parseInt(s[idx ..< j]), j)
  except ValueError:
    result = (false, 0, idx)

proc extractClausesFromLine*(line: string): seq[string] =
  ## Extrait les identifiants de clauses (SPEC, SI-n, D/I/R/…) présents sur une ligne.
  var seen = initHashSet[string]()
  var res: seq[string] = @[]

  proc addClause(c: string) =
    if c notin seen:
      seen.incl(c)
      res.add(c)

  var i = 0
  while i < line.len:
    let prevOk = (i == 0) or isWordBoundaryChar(line[i - 1])
    if prevOk:
      # Motif "SPEC x.y"
      if i + 5 < line.len and line[i ..< i + 5] == "SPEC ":
        var j = i + 5
        while j < line.len and line[j] in {'0'..'9', '.'}:
          j = j + 1
        if j > i + 5 and line[j - 1] in {'0'..'9'}:
          if j == line.len or isWordBoundaryChar(line[j]):
            addClause(line[i ..< j])
            i = j
            continue

      # Motif "SI-<n>"
      if i + 3 < line.len and line[i ..< i + 3] == "SI-":
        let numRes = parseDigitsPrefix(line, i + 3)
        if numRes.ok and (numRes.nextIdx == line.len or isWordBoundaryChar(line[numRes.nextIdx])):
          addClause("SI-" & $numRes.num)
          i = numRes.nextIdx
          continue

      # Motif "<Lettre><N>" et plages "<Lettre><N1>–<Lettre><N2>" ou "<Lettre><N1>-<Lettre><N2>"
      if isClausePrefixChar(line[i]):
        let prefix = line[i]
        let n1 = parseDigitsPrefix(line, i + 1)
        if n1.ok:
          let end1 = n1.nextIdx
          let boundary1 = (end1 == line.len) or isWordBoundaryChar(line[end1])
          if boundary1:
            # Vérifie s'il s'agit d'une plage (tiret ASCII '-' ou demi-cadratin UTF-8 '–')
            var dashLen = 0
            if end1 < line.len and line[end1] == '-':
              dashLen = 1
            elif end1 + 2 < line.len and line[end1] == '\xE2' and line[end1 + 1] == '\x80' and line[end1 + 2] == '\x93':
              dashLen = 3
            if dashLen > 0:
              let afterDash = end1 + dashLen
              if afterDash < line.len and line[afterDash] == prefix:
                let n2 = parseDigitsPrefix(line, afterDash + 1)
                if n2.ok and n2.num >= n1.num and (n2.num - n1.num) <= 40 and
                   (n2.nextIdx == line.len or isWordBoundaryChar(line[n2.nextIdx])):
                  for k in n1.num .. n2.num:
                    addClause($prefix & $k)
                  i = n2.nextIdx
                  continue
            addClause($prefix & $n1.num)
            i = end1
            continue
    i = i + 1

  sort(res)
  result = res

proc fenceCheck*(line: string, inFence: var bool, fenceChar: var char, fenceLen: var int): bool =
  ## Met à jour l'état de bloc de code clôturé; retourne true si la ligne est une frontière de clôture.
  let trimmed = line.strip(leading = true, trailing = false)
  if trimmed.len < 3:
    return false
  let ch = trimmed[0]
  if ch notin {'`', '~'}:
    return false
  var count = 0
  while count < trimmed.len and trimmed[count] == ch:
    count = count + 1
  if count < 3:
    return false
  if not inFence:
    inFence = true
    fenceChar = ch
    fenceLen = count
    return true
  if ch == fenceChar and count >= fenceLen:
    let rest = trimmed[count .. ^1].strip()
    if rest.len == 0:
      inFence = false
      fenceChar = '\0'
      fenceLen = 0
      return true
  result = false

proc parseMarkdownHeading*(line: string): tuple[ok: bool, level: int, raw: string, title: string] =
  ## Parse une ligne de titre Markdown ATGFM (# … ######).
  let trimmed = line.strip()
  if trimmed.len == 0 or trimmed[0] != '#':
    return (false, 0, "", "")
  var lvl = 0
  while lvl < trimmed.len and trimmed[lvl] == '#':
    lvl = lvl + 1
  if lvl == 0 or lvl > 6:
    return (false, 0, "", "")
  if lvl < trimmed.len and trimmed[lvl] notin {' ', '\t'}:
    return (false, 0, "", "")
  let title = trimmed[lvl .. ^1].strip()
  result = (true, lvl, trimmed, title)

proc slugifyHeading*(title: string): string =
  ## Produit le slug d'ancre Markdown d'un titre (minuscules, tirets).
  var s = newStringOfCap(title.len)
  var prevDash = false
  for ch in title:
    if ch in {'A'..'Z'}:
      s.add(toLowerAscii(ch))
      prevDash = false
    elif ch in {'a'..'z', '0'..'9', '_'}:
      s.add(ch)
      prevDash = false
    elif ch in {' ', '-', '\t'}:
      if not prevDash and s.len > 0:
        s.add('-')
        prevDash = true
    elif ord(ch) >= 0x80:
      s.add(ch)
      prevDash = false
  while s.len > 0 and s[^1] == '-':
    s.setLen(s.len - 1)
  result = s

proc collectDocFiles*(workspaceRoot, relPath: string): tuple[ok: bool, canonRoot: string, files: seq[tuple[rel: string, abs: string]], error: string] =
  ## Collecte récursive les fichiers .md/.nim du périmètre workspace (chemins relatifs triés).
  let rootRes = resolveWorkspacePath(workspaceRoot, ".")
  if not rootRes.ok:
    return (false, "", @[], rootRes.error)
  let resolved = resolveWorkspacePath(workspaceRoot, relPath)
  if not resolved.ok:
    return (false, "", @[], resolved.error)

  var items: seq[tuple[rel: string, abs: string]] = @[]
  if fileExists(resolved.path) and not dirExists(resolved.path):
    if resolved.path.endsWith(".md") or resolved.path.endsWith(".nim"):
      items.add((resolved.relPath, resolved.path))
    return (true, rootRes.path, items, "")

  if not dirExists(resolved.path):
    return (false, "", @[], "Path not found: " & relPath)

  var visitedDirs = initHashSet[string]()
  visitedDirs.incl(resolved.path)
  var stack: seq[string] = @[resolved.path]
  while stack.len > 0:
    let curDir = stack.pop()
    try:
      for kind, entryPath in walkDir(curDir):
        let name = extractFilename(entryPath)
        if name == ".git":
          continue
        let chk = resolveWorkspacePath(workspaceRoot, entryPath)
        if not chk.ok:
          continue
        if kind in {pcDir, pcLinkToDir}:
          if chk.path notin visitedDirs:
            visitedDirs.incl(chk.path)
            stack.add(chk.path)
        elif kind in {pcFile, pcLinkToFile}:
          if (chk.path.endsWith(".md") or chk.path.endsWith(".nim")) and
             fileExists(chk.path) and not dirExists(chk.path) and isWithinRoot(chk.path, rootRes.path):
            items.add((chk.relPath, chk.path))
    except OSError:
      continue

  sort(items, proc(a, b: tuple[rel: string, abs: string]): int =
    result = cmp(a.rel, b.rel)
  )
  var deduped: seq[tuple[rel: string, abs: string]] = @[]
  for it in items:
    if deduped.len == 0 or deduped[^1].rel != it.rel:
      deduped.add(it)
  result = (true, rootRes.path, deduped, "")

type
  NimProcDecl* = object
    name*: string
    kind*: string
    startLine*: int
    endLine*: int
    doc*: string
    hasDoc*: bool

proc consumeNimCharLiteral*(ln: string, cIdx: int): int =
  ## Retourne l'indice après un littéral caractère Nim ('x' ou '\'') ou -1 sinon (ex. suffixe 0'u64).
  if cIdx >= ln.len or ln[cIdx] != '\'':
    return -1
  if cIdx > 0 and ln[cIdx - 1] in {'0'..'9', 'a'..'z', 'A'..'Z', '_'}:
    return -1
  if cIdx + 1 >= ln.len:
    return -1
  if ln[cIdx + 1] == '\\':
    var j = cIdx + 2
    if j < ln.len:
      j = j + 1
    while j < ln.len and j <= cIdx + 12 and ln[j] != '\'':
      if ln[j] in {' ', '\t'}:
        return -1
      j = j + 1
    if j < ln.len and ln[j] == '\'':
      return j + 1
    return -1
  if ln[cIdx + 1] == '\'':
    return -1
  if cIdx + 2 < ln.len and ln[cIdx + 2] == '\'':
    return cIdx + 3
  if ord(ln[cIdx + 1]) >= 0x80:
    var j = cIdx + 2
    while j < ln.len and j <= cIdx + 5:
      if ln[j] == '\'':
        return j + 1
      j = j + 1
  result = -1

proc advanceNimLexerLine*(ln: string, startCol: int, blockCommentDepth: var int, inTripleStr: var bool) =
  ## Avance le lexeur Nim d'une ligne (commentaires/chaînes) pour le scan d'exports.
  var k = startCol
  var inStr = false
  while k < ln.len:
    if blockCommentDepth > 0:
      if k + 1 < ln.len and ln[k] == '#' and ln[k + 1] == '[':
        blockCommentDepth = blockCommentDepth + 1
        k = k + 2
      elif k + 1 < ln.len and ln[k] == ']' and ln[k + 1] == '#':
        blockCommentDepth = max(0, blockCommentDepth - 1)
        k = k + 2
      else:
        k = k + 1
    elif inTripleStr:
      if k + 2 < ln.len and ln[k] == '"' and ln[k + 1] == '"' and ln[k + 2] == '"':
        while k + 3 < ln.len and ln[k + 3] == '"':
          k = k + 1
        inTripleStr = false
        k = k + 3
      else:
        k = k + 1
    elif inStr:
      if ln[k] == '\\' and k + 1 < ln.len:
        k = k + 2
      elif ln[k] == '"':
        inStr = false
        k = k + 1
      else:
        k = k + 1
    else:
      if ln[k] == '#':
        if k + 1 < ln.len and ln[k + 1] == '[':
          blockCommentDepth = blockCommentDepth + 1
          k = k + 2
        else:
          break
      elif k + 2 < ln.len and ln[k] == '"' and ln[k + 1] == '"' and ln[k + 2] == '"':
        inTripleStr = true
        k = k + 3
      elif ln[k] == '"':
        inStr = true
        k = k + 1
      elif ln[k] == '\'':
        let nxt = consumeNimCharLiteral(ln, k)
        k = if nxt > k: nxt else: k + 1
      else:
        k = k + 1

proc scanNimExportedProcs*(lines: seq[string]): seq[NimProcDecl] =
  ## Analyse les déclarations proc*/func* exportées en comptant la profondeur d'accolades/parenthèses.
  var res: seq[NimProcDecl] = @[]
  var blockCommentDepth = 0
  var inTripleStr = false
  var idx = 0

  while idx < lines.len:
    let rawLine = lines[idx]
    if blockCommentDepth > 0 or inTripleStr:
      advanceNimLexerLine(rawLine, 0, blockCommentDepth, inTripleStr)
      idx = idx + 1
      continue

    let trimmed = rawLine.strip()
    var kindFound = ""
    var afterKwIdx = -1
    if trimmed.startsWith("proc ") or trimmed.startsWith("proc`"):
      kindFound = "proc"
      afterKwIdx = 4
    elif trimmed.startsWith("func ") or trimmed.startsWith("func`"):
      kindFound = "func"
      afterKwIdx = 4

    if kindFound.len > 0:
      var pos = afterKwIdx
      while pos < trimmed.len and trimmed[pos] in {' ', '\t'}:
        pos = pos + 1
      var symName = ""
      var exported = false
      if pos < trimmed.len and trimmed[pos] == '`':
        let endTick = trimmed.find('`', pos + 1)
        if endTick > pos:
          symName = trimmed[pos .. endTick]
          if endTick + 1 < trimmed.len and trimmed[endTick + 1] == '*':
            exported = true
      else:
        let nameStart = pos
        while pos < trimmed.len and trimmed[pos] in {'A'..'Z', 'a'..'z', '0'..'9', '_'}:
          pos = pos + 1
        if pos > nameStart:
          symName = trimmed[nameStart ..< pos]
          if pos < trimmed.len and trimmed[pos] == '*':
            exported = true

      if exported and symName.len > 0:
        # Balayage de la signature complète jusqu'à '=' à profondeur 0 ou pragma {.borrow.}/{.importc.}
        var depth = 0
        var inStr = false
        var scanIdx = idx
        var foundEnd = false
        var sawBorrowOrImportc = false
        var endLine = idx
        var endCol = 0

        while scanIdx < lines.len and not foundEnd:
          let ln = lines[scanIdx]
          var cIdx = 0
          inStr = false
          while cIdx < ln.len:
            let ch = ln[cIdx]
            if blockCommentDepth > 0:
              if cIdx + 1 < ln.len and ln[cIdx] == '#' and ln[cIdx + 1] == '[':
                blockCommentDepth = blockCommentDepth + 1
                cIdx = cIdx + 2
                continue
              if cIdx + 1 < ln.len and ln[cIdx] == ']' and ln[cIdx + 1] == '#':
                blockCommentDepth = max(0, blockCommentDepth - 1)
                cIdx = cIdx + 2
                continue
              cIdx = cIdx + 1
              continue
            if inTripleStr:
              if cIdx + 2 < ln.len and ln[cIdx] == '"' and ln[cIdx + 1] == '"' and ln[cIdx + 2] == '"':
                while cIdx + 3 < ln.len and ln[cIdx + 3] == '"':
                  cIdx = cIdx + 1
                inTripleStr = false
                cIdx = cIdx + 3
                continue
              cIdx = cIdx + 1
              continue
            if inStr:
              if ch == '\\' and cIdx + 1 < ln.len:
                cIdx = cIdx + 2
                continue
              if ch == '"':
                inStr = false
              cIdx = cIdx + 1
              continue
            if ch == '#':
              if cIdx + 1 < ln.len and ln[cIdx + 1] == '[':
                blockCommentDepth = blockCommentDepth + 1
                cIdx = cIdx + 2
                continue
              break
            if cIdx + 2 < ln.len and ln[cIdx] == '"' and ln[cIdx + 1] == '"' and ln[cIdx + 2] == '"':
              inTripleStr = true
              cIdx = cIdx + 3
              continue
            if ch == '"':
              inStr = true
              cIdx = cIdx + 1
              continue
            if ch == '\'':
              let nextCharIdx = consumeNimCharLiteral(ln, cIdx)
              if nextCharIdx > cIdx:
                cIdx = nextCharIdx
                continue
            if ch in {'(', '[', '{'}:
              depth = depth + 1
              if ch == '{' and cIdx + 1 < ln.len and ln[cIdx + 1] == '.':
                let pragmaRest = ln[cIdx .. ^1].toLowerAscii()
                if "borrow" in pragmaRest or "importc" in pragmaRest:
                  sawBorrowOrImportc = true
            elif ch in {')', ']', '}'}:
              depth = max(0, depth - 1)
            elif ch == '=' and depth == 0:
              foundEnd = true
              endLine = scanIdx
              endCol = cIdx + 1
              break
            cIdx = cIdx + 1

          if foundEnd:
            break
          if depth == 0 and sawBorrowOrImportc:
            foundEnd = true
            endLine = scanIdx
            endCol = ln.len
            break
          scanIdx = scanIdx + 1

        if not foundEnd:
          endLine = min(lines.len - 1, idx)
          endCol = lines[endLine].len
        elif endCol < lines[endLine].len:
          advanceNimLexerLine(lines[endLine], endCol, blockCommentDepth, inTripleStr)

        var docText = ""
        var hasDoc = false
        if not inTripleStr and blockCommentDepth == 0 and endLine + 1 < lines.len:
          let nxt = lines[endLine + 1].strip()
          if nxt.startsWith("##"):
            hasDoc = true
            docText = nxt[2 .. ^1].strip()

        res.add(NimProcDecl(
          name: symName & "*",
          kind: kindFound,
          startLine: idx + 1,
          endLine: endLine + 1,
          doc: docText,
          hasDoc: hasDoc
        ))
        idx = endLine + 1
        continue

    advanceNimLexerLine(rawLine, 0, blockCommentDepth, inTripleStr)
    idx = idx + 1
  result = res

proc indexMarkdownFile*(content: string): tuple[headings: seq[string], clauses: seq[string], slugs: HashSet[string]] =
  ## Indexe titres, clauses et slugs d'un contenu Markdown (hors fences).
  var headings: seq[string] = @[]
  var clauseSet = initHashSet[string]()
  var slugs = initHashSet[string]()
  var inFence = false
  var fenceChar = '\0'
  var fenceLen = 0

  for line in splitLines(content):
    if fenceCheck(line, inFence, fenceChar, fenceLen):
      continue
    if inFence:
      continue
    let h = parseMarkdownHeading(line)
    if h.ok:
      headings.add(h.raw)
      let sl = slugifyHeading(h.title)
      if sl.len > 0:
        slugs.incl(sl)
    for cl in extractClausesFromLine(line):
      clauseSet.incl(cl)

  var clauses: seq[string] = @[]
  for c in clauseSet:
    clauses.add(c)
  sort(clauses)
  result = (headings, clauses, slugs)

