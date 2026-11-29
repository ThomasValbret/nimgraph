# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Outils d'indexation, recherche, extraction et vérification documentaire (SPEC 8.3, R12, R21).
import std/[algorithm, json, os, sets, strutils]
import ./types

proc isClausePrefixChar(c: char): bool =
  result = c in {'D', 'I', 'R', 'T', 'V', 'P', 'Q', 'M'}

proc isWordBoundaryChar(c: char): bool =
  result = not (c in {'A'..'Z', 'a'..'z', '0'..'9', '_'})

proc parseDigitsPrefix(s: string, idx: int): tuple[ok: bool, num: int, nextIdx: int] =
  var j = idx
  while j < s.len and s[j] in {'0'..'9'}:
    j = j + 1
  if j == idx:
    return (false, 0, idx)
  try:
    result = (true, parseInt(s[idx ..< j]), j)
  except ValueError:
    result = (false, 0, idx)

proc extractClausesFromLine(line: string): seq[string] =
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

proc fenceCheck(line: string, inFence: var bool, fenceChar: var char, fenceLen: var int): bool =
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

proc parseMarkdownHeading(line: string): tuple[ok: bool, level: int, raw: string, title: string] =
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

proc slugifyHeading(title: string): string =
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

proc collectDocFiles(workspaceRoot, relPath: string): tuple[ok: bool, canonRoot: string, files: seq[tuple[rel: string, abs: string]], error: string] =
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
  NimProcDecl = object
    name: string
    kind: string
    startLine: int
    endLine: int
    doc: string
    hasDoc: bool

proc consumeNimCharLiteral(ln: string, cIdx: int): int =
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

proc advanceNimLexerLine(ln: string, startCol: int, blockCommentDepth: var int, inTripleStr: var bool) =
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

proc scanNimExportedProcs(lines: seq[string]): seq[NimProcDecl] =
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

proc indexMarkdownFile(content: string): tuple[headings: seq[string], clauses: seq[string], slugs: HashSet[string]] =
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

proc indexDocs*(workspaceRoot, relPath: string): ToolResult =
  ## Indexe les fichiers Markdown (titres, clauses) et Nim (symboles exportés) du périmètre workspace.
  let col = collectDocFiles(workspaceRoot, relPath)
  if not col.ok:
    return toolErr(col.error)

  var entries = newJArray()
  for item in col.files:
    try:
      let content = readFile(item.abs)
      if item.rel.endsWith(".md"):
        let mdInfo = indexMarkdownFile(content)
        var hArr = newJArray()
        for h in mdInfo.headings:
          hArr.add(newJString(h))
        var cArr = newJArray()
        for c in mdInfo.clauses:
          cArr.add(newJString(c))
        entries.add(%*{
          "file": item.rel,
          "kind": "markdown",
          "headings": hArr,
          "clauses": cArr
        })
      elif item.rel.endsWith(".nim"):
        let lines = splitLines(content)
        let decls = scanNimExportedProcs(lines)
        var sArr = newJArray()
        for d in decls:
          sArr.add(%*{
            "name": d.name,
            "kind": d.kind,
            "line": d.startLine,
            "doc": d.doc
          })
        entries.add(%*{
          "file": item.rel,
          "kind": "nim",
          "symbols": sArr
        })
    except OSError:
      continue
    except IOError:
      continue

  result = toolOk(%*{"entries": entries})

proc searchDocs*(workspaceRoot, relPath, query: string, limit: int = 50): ToolResult =
  ## Recherche littérale insensible à la casse (sans regex) dans la documentation et les sources Nim.
  if query.len == 0:
    return toolErr("Empty doc_search query")
  if limit <= 0:
    return toolErr("doc_search limit must be > 0")

  let col = collectDocFiles(workspaceRoot, relPath)
  if not col.ok:
    return toolErr(col.error)

  let qLow = query.toLowerAscii()
  var scored: seq[tuple[score: int, file: string, line: int, excerpt: string]] = @[]

  for item in col.files:
    try:
      let content = readFile(item.abs)
      let lines = splitLines(content)
      var inFence = false
      var fenceChar = '\0'
      var fenceLen = 0
      for idx, rawLine in lines:
        if item.rel.endsWith(".md"):
          discard fenceCheck(rawLine, inFence, fenceChar, fenceLen)
        if qLow in rawLine.toLowerAscii():
          var score = 10
          if item.rel.endsWith(".md") and not inFence:
            let h = parseMarkdownHeading(rawLine)
            if h.ok:
              score = 50
            else:
              for cl in extractClausesFromLine(rawLine):
                if cl.toLowerAscii() == qLow.strip():
                  score = 100
                  break
          elif item.rel.endsWith(".nim"):
            let tr = rawLine.strip()
            if tr.startsWith("proc ") or tr.startsWith("func ") or tr.startsWith("##"):
              score = 50
          scored.add((score, item.rel, idx + 1, rawLine.strip()))
    except OSError:
      continue
    except IOError:
      continue

  sort(scored, proc(a, b: tuple[score: int, file: string, line: int, excerpt: string]): int =
    let cScore = cmp(b.score, a.score)
    if cScore != 0:
      return cScore
    let cFile = cmp(a.file, b.file)
    if cFile != 0:
      return cFile
    result = cmp(a.line, b.line)
  )

  var hits = newJArray()
  let take = min(limit, scored.len)
  for i in 0 ..< take:
    hits.add(%*{
      "file": scored[i].file,
      "line": scored[i].line,
      "excerpt": scored[i].excerpt,
      "score": scored[i].score
    })
  result = toolOk(%*{"hits": hits})

proc normalizeHeadingTitle(s: string): string =
  result = s.replace("`", "").strip().toLowerAscii()

proc isClauseTarget(target: string): bool =
  let t = target.strip()
  if t.startsWith("SPEC "):
    return true
  if t.startsWith("SI-") and t.len > 3:
    return parseDigitsPrefix(t, 3).ok
  if t.len >= 2 and isClausePrefixChar(t[0]):
    let d = parseDigitsPrefix(t, 1)
    return d.ok and d.nextIdx == t.len
  result = false

proc leadingIndent(s: string): int =
  var i = 0
  while i < s.len and s[i] in {' ', '\t'}:
    i = i + 1
  result = i

proc extractSectionFromLines(lines: seq[string], matchLineIdx, targetLevel: int): string =
  var buf: seq[string] = @[lines[matchLineIdx]]
  var inFence = false
  var fenceChar = '\0'
  var fenceLen = 0
  for i in (matchLineIdx + 1) ..< lines.len:
    let ln = lines[i]
    if fenceCheck(ln, inFence, fenceChar, fenceLen):
      buf.add(ln)
      continue
    if not inFence:
      let h = parseMarkdownHeading(ln)
      if h.ok and h.level <= targetLevel:
        break
    buf.add(ln)
  result = buf.join("\n").strip()

proc extractDoc*(workspaceRoot, relPath, target: string): ToolResult =
  ## Extrait une section Markdown (par titre # ou clause) depuis un fichier ou répertoire du workspace.
  let t = target.strip()
  if t.len == 0:
    return toolErr("Empty doc_extract target")

  let col = collectDocFiles(workspaceRoot, relPath)
  if not col.ok:
    return toolErr(col.error)

  var mdFiles: seq[tuple[rel: string, abs: string]] = @[]
  for item in col.files:
    if item.rel.endsWith(".md"):
      mdFiles.add(item)
  if mdFiles.len == 0:
    return toolErr("No markdown files found at " & relPath)

  let targetH = parseMarkdownHeading(t)
  if targetH.ok:
    # Mode 1 : titre avec préfixe '#'
    for item in mdFiles:
      try:
        let lines = splitLines(readFile(item.abs))
        var inFence = false
        var fenceChar = '\0'
        var fenceLen = 0
        # Passe 1 : correspondance exacte sur la ligne de titre
        for idx, ln in lines:
          if fenceCheck(ln, inFence, fenceChar, fenceLen):
            continue
          if not inFence and ln.strip() == t:
            let content = extractSectionFromLines(lines, idx, targetH.level)
            return toolOk(%*{"target": t, "file": item.rel, "content": content})
        # Passe 2 : correspondance normalisée (sans backticks / insensible à la casse / préfixe avant parenthèse)
        inFence = false
        fenceChar = '\0'
        fenceLen = 0
        let normTarget = normalizeHeadingTitle(targetH.title)
        for idx, ln in lines:
          if fenceCheck(ln, inFence, fenceChar, fenceLen):
            continue
          if not inFence:
            let h = parseMarkdownHeading(ln)
            if h.ok and h.level == targetH.level:
              let normH = normalizeHeadingTitle(h.title)
              if normH == normTarget or normH.startsWith(normTarget & " ("):
                let content = extractSectionFromLines(lines, idx, h.level)
                return toolOk(%*{"target": t, "file": item.rel, "content": content})
      except OSError:
        continue
      except IOError:
        continue
    return toolErr("Section or clause not found: " & t)

  if isClauseTarget(t):
    # Mode 2 : identifiant de clause (ex. R9, D2, SPEC 5.6)
    for item in mdFiles:
      try:
        let lines = splitLines(readFile(item.abs))
        var inFence = false
        var fenceChar = '\0'
        var fenceLen = 0
        for idx, ln in lines:
          if fenceCheck(ln, inFence, fenceChar, fenceLen):
            continue
          if inFence:
            continue
          let clauses = extractClausesFromLine(ln)
          if t in clauses:
            let h = parseMarkdownHeading(ln)
            if h.ok:
              let content = extractSectionFromLines(lines, idx, h.level)
              return toolOk(%*{"target": t, "file": item.rel, "content": content})
            let trimmed = ln.strip()
            let baseIndent = leadingIndent(ln)
            var buf: seq[string] = @[ln]
            var j = idx + 1
            while j < lines.len:
              let nxt = lines[j]
              let nxtTrim = nxt.strip()
              if nxtTrim.len == 0:
                break
              if nxtTrim.startsWith("#") or nxtTrim.startsWith("- **"):
                break
              if trimmed.startsWith("-") and nxtTrim.startsWith("-") and leadingIndent(nxt) <= baseIndent:
                break
              buf.add(nxt)
              j = j + 1
            return toolOk(%*{"target": t, "file": item.rel, "content": buf.join("\n").strip()})
      except OSError:
        continue
      except IOError:
        continue
    return toolErr("Section or clause not found: " & t)

  # Mode 3 : titre sans '#' ou correspondance littérale de ligne
  let normTarget = normalizeHeadingTitle(t)
  for item in mdFiles:
    try:
      let lines = splitLines(readFile(item.abs))
      var inFence = false
      var fenceChar = '\0'
      var fenceLen = 0
      for idx, ln in lines:
        if fenceCheck(ln, inFence, fenceChar, fenceLen):
          continue
        if inFence:
          continue
        let h = parseMarkdownHeading(ln)
        if h.ok and normalizeHeadingTitle(h.title) == normTarget:
          let content = extractSectionFromLines(lines, idx, h.level)
          return toolOk(%*{"target": t, "file": item.rel, "content": content})
      var matchedLines: seq[string] = @[]
      inFence = false
      fenceChar = '\0'
      fenceLen = 0
      for ln in lines:
        if fenceCheck(ln, inFence, fenceChar, fenceLen):
          continue
        if not inFence and t in ln:
          matchedLines.add(ln)
      if matchedLines.len > 0:
        return toolOk(%*{"target": t, "file": item.rel, "content": matchedLines.join("\n")})
    except OSError:
      continue
    except IOError:
      continue

  result = toolErr("Section or clause not found: " & t)

proc findClosingBackticks(line: string, startAfterOpen: int, tickLen: int): int =
  var j = startAfterOpen
  while j < line.len:
    if line[j] == '`':
      var run = 0
      while j + run < line.len and line[j + run] == '`':
        run = run + 1
      if run == tickLen:
        return j + run
      j = j + run
    else:
      j = j + 1
  result = -1

proc extractMarkdownLinksFromLine(line: string): seq[string] =
  ## Extrait les cibles de liens [texte](cible) hors code inline `...` et ``...``.
  var links: seq[string] = @[]
  var i = 0
  while i < line.len:
    if line[i] == '`':
      var tickLen = 0
      while i + tickLen < line.len and line[i + tickLen] == '`':
        tickLen = tickLen + 1
      let closeEnd = findClosingBackticks(line, i + tickLen, tickLen)
      if closeEnd >= 0:
        i = closeEnd
      else:
        i = i + tickLen
      continue
    if line[i] == '[':
      let closeBr = line.find(']', i + 1)
      if closeBr > i and closeBr + 1 < line.len and line[closeBr + 1] == '(':
        let closePar = line.find(')', closeBr + 2)
        if closePar > closeBr + 1:
          let rawTarget = line[closeBr + 2 ..< closePar].strip()
          if rawTarget.len > 0:
            links.add(rawTarget)
          i = closePar + 1
          continue
    i = i + 1
  result = links

proc isExternalLink(link: string): bool =
  let low = link.toLowerAscii()
  result = low.startsWith("http://") or low.startsWith("https://") or
    low.startsWith("mailto:") or low.startsWith("ftp://") or
    low.startsWith("tel:") or low.startsWith("javascript:")

proc checkDocs*(workspaceRoot, relPath: string, specPath: string = ""): ToolResult =
  ## Vérifie les liens relatifs, ancres Markdown, doc-comments Nim exportés et clauses SPEC optionnelles.
  let col = collectDocFiles(workspaceRoot, relPath)
  if not col.ok:
    return toolErr(col.error)

  var specClauses = initHashSet[string]()
  var checkSpecClauses = false
  if specPath.strip().len > 0:
    let specRes = resolveWorkspacePath(workspaceRoot, specPath.strip())
    if not specRes.ok:
      return toolErr(specRes.error)
    if not fileExists(specRes.path):
      return toolErr("Spec file not found: " & specPath)
    try:
      let specMd = indexMarkdownFile(readFile(specRes.path))
      for cl in specMd.clauses:
        specClauses.incl(cl)
      checkSpecClauses = true
    except OSError as e:
      return toolErr("Failed to read specPath: " & e.msg)
    except IOError as e:
      return toolErr("Failed to read specPath: " & e.msg)

  var issues = newJArray()
  for item in col.files:
    try:
      let content = readFile(item.abs)
      let lines = splitLines(content)
      if item.rel.endsWith(".md"):
        let selfInfo = indexMarkdownFile(content)
        var inFence = false
        var fenceChar = '\0'
        var fenceLen = 0
        for lineIdx, line in lines:
          if fenceCheck(line, inFence, fenceChar, fenceLen):
            continue
          if inFence:
            continue
          for rawLink in extractMarkdownLinksFromLine(line):
            var link = rawLink
            if link.len >= 2 and link[0] == '<' and link[^1] == '>':
              link = link[1 .. ^2].strip()
            if isExternalLink(link):
              continue
            let hashIdx = link.find('#')
            var pathPart = if hashIdx >= 0: link[0 ..< hashIdx] else: link
            let anchorPart = if hashIdx >= 0: link[hashIdx + 1 .. ^1] else: ""
            let qIdx = pathPart.find('?')
            if qIdx >= 0:
              pathPart = pathPart[0 ..< qIdx]

            if pathPart.len > 0:
              let mdDirRel = parentDir(item.rel)
              let candidateRel = if mdDirRel.len == 0 or mdDirRel == ".": pathPart else: mdDirRel / pathPart
              let targetRes = resolveWorkspacePath(workspaceRoot, candidateRel)
              if not targetRes.ok or (not fileExists(targetRes.path) and not dirExists(targetRes.path)):
                issues.add(%*{
                  "file": item.rel,
                  "line": lineIdx + 1,
                  "issue": "broken_link: " & rawLink
                })
              elif anchorPart.len > 0 and fileExists(targetRes.path) and targetRes.path.endsWith(".md"):
                try:
                  let targetInfo = indexMarkdownFile(readFile(targetRes.path))
                  if anchorPart.toLowerAscii() notin targetInfo.slugs:
                    issues.add(%*{
                      "file": item.rel,
                      "line": lineIdx + 1,
                      "issue": "broken_anchor: " & rawLink
                    })
                except CatchableError:
                  discard
            elif anchorPart.len > 0:
              if anchorPart.toLowerAscii() notin selfInfo.slugs:
                issues.add(%*{
                  "file": item.rel,
                  "line": lineIdx + 1,
                  "issue": "broken_anchor: " & rawLink
                })

          if checkSpecClauses:
            for cl in extractClausesFromLine(line):
              if cl notin specClauses:
                issues.add(%*{
                  "file": item.rel,
                  "line": lineIdx + 1,
                  "issue": "unknown_spec_clause: " & cl
                })

      elif item.rel.endsWith(".nim"):
        let decls = scanNimExportedProcs(lines)
        for d in decls:
          if not d.hasDoc:
            issues.add(%*{
              "file": item.rel,
              "line": d.startLine,
              "issue": "missing_doc_comment on line " & $d.startLine & " (" & d.name & ")"
            })
    except OSError:
      continue
    except IOError:
      continue

  result = toolOk(%*{
    "passed": issues.len == 0,
    "issues": issues
  })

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
