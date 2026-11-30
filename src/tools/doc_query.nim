## Indexation, recherche et extraction documentaire (SPEC 8.3, R12, R21, C11.3, SI-21).
import std/[algorithm, json, strutils]
import ./[types, doc_parse]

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

