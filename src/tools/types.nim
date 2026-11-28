## Contrats partagés des outils et confinement strict au workspace (D7, I1, R2, R21).
import std/[json, os, strutils]

const MaxSymlinkHops* = 16

type
  ToolSpec* = object
    name*: string
    description*: string
    category*: string
    inputSchema*: JsonNode
    readOnly*: bool

  ToolResult* = object
    ok*: bool
    output*: JsonNode
    error*: string
    meta*: JsonNode

  ToolFn* = proc(args: JsonNode): ToolResult {.gcsafe.}

  ToolProvider* = object
    listTools*: proc(): seq[ToolSpec] {.gcsafe.}
    hasTool*: proc(name: string): bool {.gcsafe.}
    run*: proc(name: string, args: JsonNode): ToolResult {.gcsafe.}
    registerTool*: proc(spec: ToolSpec, fn: ToolFn) {.gcsafe.}

  WebSearchHit* = object
    title*: string
    url*: string
    snippet*: string

  WebSearchBackend* = object
    search*: proc(query: string, limit: int): tuple[ok: bool, hits: seq[WebSearchHit], error: string] {.gcsafe.}

  HttpFetchResponse* = object
    ok*: bool
    status*: int
    url*: string
    contentType*: string
    body*: string
    error*: string
    location*: string

  HttpFetcher* = object
    fetch*: proc(url: string, maxBytes: int, timeoutMs: int): HttpFetchResponse {.gcsafe.}

  DnsResolver* = object
    resolve*: proc(host: string, port: int): tuple[ok: bool, ips: seq[string], error: string] {.gcsafe.}

proc toolOk*(output: JsonNode = nil, meta: JsonNode = nil): ToolResult =
  ## Construit un ToolResult réussi avec charges JSON non nulles.
  let outNode = if output.isNil: newJObject() else: output
  let metaNode = if meta.isNil: newJObject() else: meta
  result = ToolResult(ok: true, output: outNode, error: "", meta: metaNode)

proc toolErr*(error: string, output: JsonNode = nil, meta: JsonNode = nil): ToolResult =
  ## Construit un ToolResult d'échec fermé sans lever d'exception (R21).
  let outNode = if output.isNil: newJObject() else: output
  let metaNode = if meta.isNil: newJObject() else: meta
  result = ToolResult(ok: false, output: outNode, error: error, meta: metaNode)

proc toolResultToJson*(res: ToolResult): JsonNode =
  ## Convertit un ToolResult au format JSON canonique attendu par les slots E2E.
  let dataNode = if res.output.isNil: newJObject() else: res.output
  let metaNode = if res.meta.isNil: newJObject() else: res.meta
  result = %*{
    "ok": res.ok,
    "data": dataNode,
    "error": res.error,
    "meta": metaNode
  }

proc cloneToolSpec*(s: ToolSpec): ToolSpec =
  ## Copie un ToolSpec avec clonage isolé de inputSchema.
  let clonedSchema = if s.inputSchema.isNil: newJObject() else: copy(s.inputSchema)
  result = ToolSpec(
    name: s.name,
    description: s.description,
    category: s.category,
    inputSchema: clonedSchema,
    readOnly: s.readOnly
  )

proc makeHttpFetcher*(fn: proc(url: string): HttpFetchResponse {.gcsafe.}): HttpFetcher =
  ## Adapte un callback HTTP simple (url) vers l'interface HttpFetcher complète.
  if fn.isNil:
    result = HttpFetcher()
  else:
    result = HttpFetcher(
      fetch: proc(url: string, maxBytes: int, timeoutMs: int): HttpFetchResponse {.gcsafe.} =
        discard maxBytes
        discard timeoutMs
        result = fn(url)
    )

proc stripTrailingSep(p: string): string =
  if p.len > 1 and p.endsWith($DirSep):
    result = p[0 .. ^2]
  else:
    result = p

proc isWithinRoot*(pathStr, rootStr: string): bool =
  ## Vérifie sans ambiguïté de préfixe que pathStr réside sous rootStr.
  let p = stripTrailingSep(normalizedPath(pathStr))
  let r = stripTrailingSep(normalizedPath(rootStr))
  if p == r:
    result = true
  elif r == $DirSep:
    result = p.startsWith($DirSep)
  else:
    result = p.startsWith(r & $DirSep)

proc computeRelPath(finalPath, canonRoot: string): string =
  if finalPath == canonRoot:
    result = "."
  elif canonRoot == $DirSep:
    result = finalPath[1 .. ^1].replace('\\', '/')
  else:
    result = finalPath[canonRoot.len + 1 .. ^1].replace('\\', '/')

proc resolveWorkspacePathEx*(workspaceRoot, rawPath: string): tuple[ok: bool, path: string, relPath: string, targetIsSymlink: bool, error: string] =
  ## Résout un chemin dans la prison du workspace en indiquant aussi si le composant terminal est un lien symbolique.
  if '\0' in workspaceRoot or '\0' in rawPath:
    return (false, "", "", false, "Workspace jail violation: NUL byte in path")
  if workspaceRoot.strip().len == 0:
    return (false, "", "", false, "Workspace root is empty")
  if rawPath.strip().len == 0:
    return (false, "", "", false, "Workspace jail violation: empty path is not allowed")

  var canonRoot = ""
  try:
    if not dirExists(workspaceRoot):
      return (false, "", "", false, "Workspace root does not exist: " & workspaceRoot)
    canonRoot = stripTrailingSep(normalizedPath(expandFilename(workspaceRoot)))
  except OSError as e:
    return (false, "", "", false, "Workspace root resolution failed: " & e.msg)

  var absCand = ""
  try:
    if isAbsolute(rawPath):
      absCand = stripTrailingSep(normalizedPath(rawPath))
    else:
      absCand = stripTrailingSep(normalizedPath(canonRoot / rawPath))
  except OSError as e:
    return (false, "", "", false, "Path normalization failed: " & e.msg)

  if not isWithinRoot(absCand, canonRoot):
    return (false, "", "", false, "Workspace jail violation: path escapes root (" & rawPath & ")")

  # Résolution composant par composant avec suivi borné des liens symboliques (max 16 sauts)
  let initRel = if absCand == canonRoot: "" else: computeRelPath(absCand, canonRoot)
  var queue: seq[string] = if initRel.len == 0: @[] else: initRel.split('/')
  var idx = 0
  var cur = canonRoot
  var hops = 0
  var leafSymlink = false

  while idx < queue.len:
    let seg = queue[idx]
    idx = idx + 1
    if seg.len == 0 or seg == ".":
      continue
    if seg == "..":
      if cur == canonRoot:
        return (false, "", "", false, "Workspace jail violation: path traversal escapes root (" & rawPath & ")")
      cur = stripTrailingSep(parentDir(cur))
      if not isWithinRoot(cur, canonRoot):
        return (false, "", "", false, "Workspace jail violation: path traversal escapes root (" & rawPath & ")")
      continue

    let nextPath = stripTrailingSep(cur / seg)
    if symlinkExists(nextPath):
      if idx == queue.len:
        leafSymlink = true
      # Rejet immédiat des liens symboliques cassés (dangling)
      if not fileExists(nextPath) and not dirExists(nextPath):
        var danglingTarget = ""
        try:
          danglingTarget = expandSymlink(nextPath)
        except OSError:
          danglingTarget = ""
        if danglingTarget.len > 0:
          let resolvedTarget =
            if isAbsolute(danglingTarget): stripTrailingSep(normalizedPath(danglingTarget))
            else: stripTrailingSep(normalizedPath(cur / danglingTarget))
          if not isWithinRoot(resolvedTarget, canonRoot):
            return (false, "", "", leafSymlink, "Workspace jail violation: dangling symlink escapes root (" & rawPath & ")")
        return (false, "", "", leafSymlink, "Workspace jail violation: dangling symlink forbidden (" & rawPath & ")")

      hops = hops + 1
      if hops > MaxSymlinkHops:
        return (false, "", "", leafSymlink, "Workspace jail violation: symlink hop limit exceeded (" & rawPath & ")")

      var target = ""
      try:
        target = expandSymlink(nextPath)
      except OSError as e:
        return (false, "", "", leafSymlink, "Workspace jail violation: unreadable symlink (" & e.msg & ")")

      let targetAbs =
        if isAbsolute(target): stripTrailingSep(normalizedPath(target))
        else: stripTrailingSep(normalizedPath(cur / target))
      if not isWithinRoot(targetAbs, canonRoot):
        return (false, "", "", leafSymlink, "Workspace jail violation: symlink escapes root (" & rawPath & ")")

      let targetRel = if targetAbs == canonRoot: "" else: computeRelPath(targetAbs, canonRoot)
      var newQueue: seq[string] = if targetRel.len == 0: @[] else: targetRel.split('/')
      for remIdx in idx ..< queue.len:
        newQueue.add(queue[remIdx])
      queue = newQueue
      idx = 0
      cur = canonRoot
      continue

    cur = nextPath
    if not isWithinRoot(cur, canonRoot):
      return (false, "", "", leafSymlink, "Workspace jail violation: path escapes root (" & rawPath & ")")

  if dirExists(cur) or fileExists(cur):
    try:
      let realCur = stripTrailingSep(normalizedPath(expandFilename(cur)))
      if not isWithinRoot(realCur, canonRoot):
        return (false, "", "", leafSymlink, "Workspace jail violation: resolved target escapes root (" & rawPath & ")")
      cur = realCur
    except OSError as e:
      return (false, "", "", leafSymlink, "Workspace jail violation: cannot resolve target (" & e.msg & ")")

  result = (true, cur, computeRelPath(cur, canonRoot), leafSymlink, "")

proc resolveWorkspacePath*(workspaceRoot, rawPath: string): tuple[ok: bool, path: string, relPath: string, error: string] =
  ## Résout un chemin dans la prison du workspace en bloquant traversées, préfixes et liens symboliques dangereux.
  let ex = resolveWorkspacePathEx(workspaceRoot, rawPath)
  result = (ex.ok, ex.path, ex.relPath, ex.error)
