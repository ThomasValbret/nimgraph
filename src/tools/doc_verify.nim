## Vérification des liens Markdown, ancres et doc-comments Nim exportés (SPEC 8.3, R12, R21, C11.3, SI-21).
import std/[json, os, sets, strutils]
import ./[types, doc_parse]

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

