# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Catalogue d'outils d'équipe de développement confinés au workspace (SPEC 8.3, R21, R29).
import std/[algorithm, json, monotimes, os, osproc, posix, sets, streams, strtabs, strutils, times]
import ./types

const
  DefaultReadMaxBytes = 1_048_576
  MaxReadMaxBytes = 10_485_760
  DefaultSearchMaxResults = 500
  MaxSearchFileBytes = 4_194_304
  DefaultGitTimeoutMs = 10_000
  DefaultShellTimeoutMs = 10_000
  MaxShellTimeoutMs = 60_000
  MinShellTimeoutMs = 50
  MaxProcessCaptureBytes = 1_048_576

proc getStringArg(args: JsonNode, key: string, defaultVal = ""): tuple[ok: bool, present: bool, val: string, error: string] =
  if args.isNil or args.kind != JObject or not args.hasKey(key) or args[key].kind == JNull:
    return (true, false, defaultVal, "")
  if args[key].kind != JString:
    return (false, true, "", "Argument '" & key & "' must be a string")
  result = (true, true, args[key].getStr(), "")

proc getIntArg(args: JsonNode, key: string, defaultVal: int): tuple[ok: bool, present: bool, val: int, error: string] =
  if args.isNil or args.kind != JObject or not args.hasKey(key) or args[key].kind == JNull:
    return (true, false, defaultVal, "")
  if args[key].kind != JInt:
    return (false, true, 0, "Argument '" & key & "' must be an integer")
  result = (true, true, args[key].getInt(), "")

proc getBoolArg(args: JsonNode, key: string, defaultVal: bool): tuple[ok: bool, present: bool, val: bool, error: string] =
  if args.isNil or args.kind != JObject or not args.hasKey(key) or args[key].kind == JNull:
    return (true, false, defaultVal, "")
  if args[key].kind != JBool:
    return (false, true, false, "Argument '" & key & "' must be a boolean")
  result = (true, true, args[key].getBool(), "")

proc collectWorkspaceFiles(workspaceRoot, startRel: string, canonRoot: string): seq[string] =
  var res: seq[string] = @[]
  let resolved = resolveWorkspacePath(workspaceRoot, startRel)
  if not resolved.ok:
    return res
  let startAbs = resolved.path
  if not dirExists(startAbs):
    return res

  var visitedDirs = initHashSet[string]()
  visitedDirs.incl(startAbs)
  var stack: seq[string] = @[startAbs]
  while stack.len > 0:
    let curDir = stack.pop()
    var entries: seq[tuple[kind: PathComponent, path: string]] = @[]
    try:
      for kind, entryPath in walkDir(curDir):
        entries.add((kind, entryPath))
    except OSError:
      continue
    for entry in entries:
      let name = extractFilename(entry.path)
      if name == ".git":
        continue
      let chk = resolveWorkspacePath(workspaceRoot, entry.path)
      if not chk.ok:
        continue
      if entry.kind in {pcDir, pcLinkToDir}:
        if chk.path notin visitedDirs:
          visitedDirs.incl(chk.path)
          stack.add(chk.path)
      elif entry.kind in {pcFile, pcLinkToFile}:
        if fileExists(chk.path) and not dirExists(chk.path) and isWithinRoot(chk.path, canonRoot):
          res.add(chk.relPath)
  sort(res)
  # Déduplication au cas où des liens symboliques internes pointent vers le même fichier
  var deduped: seq[string] = @[]
  for item in res:
    if deduped.len == 0 or deduped[^1] != item:
      deduped.add(item)
  result = deduped

proc setNonBlocking(fd: cint) =
  let curFlags = fcntl(fd, F_GETFL, 0)
  if curFlags >= 0:
    discard fcntl(fd, F_SETFL, curFlags or O_NONBLOCK)

proc drainFd(fd: cint, bufStr: var string, maxBytes: int): bool =
  ## Lit jusqu'à EAGAIN ou EOF; retourne true si EOF atteint ou erreur fatale.
  var chunk: array[4096, char]
  while true:
    let n = posix.read(fd, addr chunk[0], chunk.len)
    if n > 0:
      if bufStr.len < maxBytes:
        let take = min(int(n), maxBytes - bufStr.len)
        if take > 0:
          let oldLen = bufStr.len
          bufStr.setLen(oldLen + take)
          copyMem(addr bufStr[oldLen], addr chunk[0], take)
    elif n == 0:
      return true
    else:
      let err = errno
      if err == EINTR:
        continue
      if err == EAGAIN or err == EWOULDBLOCK:
        return false
      return true

proc runProcessWithTimeout(
  exe: string,
  workingDir: string,
  cmdArgs: seq[string],
  timeoutMs: int,
  options: set[ProcessOption] = {poUsePath},
  env: StringTableRef = nil
): tuple[ok: bool, exitCode: int, stdoutStr: string, stderrStr: string, timedOut: bool, error: string] =
  var procObj: Process = nil
  try:
    procObj = startProcess(exe, workingDir = workingDir, args = cmdArgs, env = env, options = options)
  except OSError as e:
    return (false, -1, "", "", false, "Failed to start process '" & exe & "': " & e.msg)
  except CatchableError as e:
    return (false, -1, "", "", false, "Failed to start process '" & exe & "': " & e.msg)

  try:
    try:
      close(procObj.inputStream)
    except CatchableError:
      discard

    let outFd = cint(outputHandle(procObj))
    let errFd = cint(errorHandle(procObj))
    setNonBlocking(outFd)
    setNonBlocking(errFd)

    var outOpen = true
    var errOpen = true
    var outBuf = ""
    var errBuf = ""
    var timedOut = false
    let startTime = getMonoTime()

    while outOpen or errOpen:
      let elapsedMs = int(inMilliseconds(getMonoTime() - startTime))
      let remMs = timeoutMs - elapsedMs
      if remMs <= 0:
        timedOut = true
        break

      var fds: array[2, TPollfd]
      var nfds = 0
      var outIdx = -1
      var errIdx = -1
      if outOpen:
        fds[nfds] = TPollfd(fd: outFd, events: POLLIN)
        outIdx = nfds
        nfds = nfds + 1
      if errOpen:
        fds[nfds] = TPollfd(fd: errFd, events: POLLIN)
        errIdx = nfds
        nfds = nfds + 1

      let waitSlice = min(remMs, 50)
      let pr = posix.poll(addr fds[0], Tnfds(nfds), cint(waitSlice))
      if pr < 0:
        let e = errno
        if e == EINTR:
          continue
        break

      if outIdx >= 0:
        let ev = fds[outIdx].revents
        if (ev and (POLLIN or POLLHUP or POLLERR or POLLNVAL)) != 0:
          if drainFd(outFd, outBuf, MaxProcessCaptureBytes):
            outOpen = false
          elif (ev and (POLLHUP or POLLERR or POLLNVAL)) != 0:
            outOpen = false

      if errIdx >= 0:
        let ev = fds[errIdx].revents
        if (ev and (POLLIN or POLLHUP or POLLERR or POLLNVAL)) != 0:
          if drainFd(errFd, errBuf, MaxProcessCaptureBytes):
            errOpen = false
          elif (ev and (POLLHUP or POLLERR or POLLNVAL)) != 0:
            errOpen = false

      if pr == 0 and not running(procObj):
        if outOpen and drainFd(outFd, outBuf, MaxProcessCaptureBytes):
          outOpen = false
        if errOpen and drainFd(errFd, errBuf, MaxProcessCaptureBytes):
          errOpen = false
        if not outOpen and not errOpen:
          break
        # Laisser un court drainage si le processus vient de terminer
        if outOpen:
          outOpen = false
        if errOpen:
          errOpen = false

    if timedOut:
      try:
        terminate(procObj)
        var spins = 0
        while running(procObj) and spins < 10:
          sleep(10)
          spins = spins + 1
        if running(procObj):
          kill(procObj)
      except CatchableError:
        discard
      discard drainFd(outFd, outBuf, MaxProcessCaptureBytes)
      discard drainFd(errFd, errBuf, MaxProcessCaptureBytes)
      try:
        discard waitForExit(procObj)
      except CatchableError:
        discard
      return (true, 124, outBuf, errBuf, true, "")

    let exitCode = waitForExit(procObj)
    result = (true, exitCode, outBuf, errBuf, false, "")
  except CatchableError as e:
    result = (false, -1, "", "", false, "Process execution failed: " & e.msg)
  finally:
    if not procObj.isNil:
      try:
        close(procObj)
      except CatchableError:
        discard

proc isSensitiveEnvName(name: string): bool =
  let u = name.toUpperAscii()
  if u in [
    "GEMINI_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY",
    "NIMGRAPH_API_KEY", "GOOGLE_API_KEY", "API_KEY", "NIMGRAPH_KEYS",
    "GITHUB_TOKEN", "GH_TOKEN", "GITHUB_KEY",
    "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"
  ]:
    return true
  for sfx in ["_API_KEY", "_SECRET", "_TOKEN", "_KEY", "_KEYS", "_PASSWORD", "_PASSWD"]:
    if u.endsWith(sfx):
      return true
  result = false

proc scrubbedShellEnv(): StringTableRef =
  var tbl = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if not isSensitiveEnvName(k):
      tbl[k] = v
  result = tbl

proc parseAllowlistShellCommand(command: string): tuple[ok: bool, tokens: seq[string]] =
  let trimmed = command.strip()
  if trimmed.len == 0:
    return (false, @[])
  # En mode liste blanche stricte, interdire NUL, backslash, chaînage, substitution et expansion
  for ch in ['\0', '\\', ';', '&', '|', '`', '$', '\n', '\r', '>', '<']:
    if ch in trimmed:
      return (false, @[])

  var tokens: seq[string] = @[]
  var cur = ""
  var inToken = false
  var inSingle = false
  var inDouble = false

  for ch in trimmed:
    if inSingle:
      if ch == '\'':
        inSingle = false
      else:
        cur.add(ch)
    elif inDouble:
      if ch == '"':
        inDouble = false
      else:
        cur.add(ch)
    else:
      if ch in {' ', '\t', '\v', '\f'}:
        if inToken:
          tokens.add(cur)
          cur = ""
          inToken = false
      elif ch == '\'':
        inSingle = true
        inToken = true
      elif ch == '"':
        inDouble = true
        inToken = true
      else:
        cur.add(ch)
        inToken = true

  if inSingle or inDouble:
    return (false, @[])
  if inToken:
    tokens.add(cur)
  if tokens.len == 0:
    return (false, @[])
  result = (true, tokens)

proc validateAllowlistShellCommand(command: string, allowlist: seq[string]): tuple[ok: bool, tokens: seq[string]] =
  if allowlist.len == 0:
    return (true, @[])
  let parsed = parseAllowlistShellCommand(command)
  if not parsed.ok or parsed.tokens.len == 0:
    return (false, @[])

  let tokens = parsed.tokens
  let cmdName = extractFilename(tokens[0]).toLowerAscii()
  for tok in tokens:
    let cleanTok = tok.toLowerAscii()
    if cleanTok in ["-exec", "-execdir", "-ok", "-okdir", "--exec", "--execdir", "--ok", "--okdir"] or
       cleanTok.startsWith("-exec=") or cleanTok.startsWith("-execdir=") or
       cleanTok.startsWith("-ok=") or cleanTok.startsWith("-okdir=") or
       cleanTok.startsWith("--exec=") or cleanTok.startsWith("--execdir=") or
       cleanTok.startsWith("--ok=") or cleanTok.startsWith("--okdir=") or
       cleanTok == "--checkpoint-action" or cleanTok.startsWith("--checkpoint-action=") or
       cleanTok == "--to-command" or cleanTok.startsWith("--to-command=") or
       cleanTok == "--use-compress-program" or cleanTok.startsWith("--use-compress-program="):
      return (false, @[])
    if cmdName == "find" and cleanTok in ["-delete", "-fls", "-fprint", "-fprint0", "-fprintf"]:
      return (false, @[])

  let rawParts = command.strip().splitWhitespace()
  for allowed in allowlist:
    let a = allowed.strip()
    if a.len == 0:
      continue
    let aParsed = parseAllowlistShellCommand(a)
    if not aParsed.ok or aParsed.tokens.len == 0:
      continue
    let aToks = aParsed.tokens
    if tokens.len >= aToks.len and rawParts.len >= aToks.len:
      var matched = true
      for i in 0 ..< aToks.len:
        if tokens[i] != aToks[i] or rawParts[i] != aToks[i]:
          matched = false
          break
      if matched:
        return (true, tokens)
  result = (false, @[])

proc runGitSubcommand(workspaceRoot: string, gitArgs: seq[string]): ToolResult =
  let rootRes = resolveWorkspacePath(workspaceRoot, ".")
  if not rootRes.ok:
    return toolErr(rootRes.error)
  let canonRoot = rootRes.path
  if not dirExists(canonRoot / ".git") and not fileExists(canonRoot / ".git"):
    return toolErr("Not a git repository: " & canonRoot)

  let runRes = runProcessWithTimeout("git", canonRoot, gitArgs, DefaultGitTimeoutMs, {poUsePath})
  if not runRes.ok:
    return toolErr(runRes.error)
  if runRes.timedOut:
    return toolErr("git command timed out")
  if runRes.exitCode != 0:
    let errText = runRes.stderrStr.strip()
    let msg = if errText.len > 0: errText else: "git failed with exit code " & $runRes.exitCode
    return toolErr(msg)
  result = toolOk(%*{"output": runRes.stdoutStr.strip()})

proc registerDevTools*(
  provider: var ToolProvider,
  workspaceRoot: string,
  allowWrite: bool = false,
  allowShell: bool = false,
  shellAllowlist: seq[string] = @[]
) =
  ## Enregistre les 8 outils d'équipe de développement confinés au workspace (SPEC 8.3).
  let wsRoot = workspaceRoot
  let canWrite = allowWrite
  let canShell = allowShell
  let allowListCopy = shellAllowlist

  provider.registerTool(
    ToolSpec(
      name: "dev_file_read",
      description: "Read a UTF-8 text file inside the workspace jail.",
      category: "dev",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "required": ["path"],
        "properties": {
          "path": {"type": "string"},
          "maxBytes": {"type": "integer", "minimum": 1}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      let pArg = getStringArg(args, "path")
      if not pArg.ok:
        return toolErr(pArg.error)
      if not pArg.present or pArg.val.strip().len == 0:
        return toolErr("Missing required argument 'path'")
      let maxBArg = getIntArg(args, "maxBytes", DefaultReadMaxBytes)
      if not maxBArg.ok:
        return toolErr(maxBArg.error)
      if maxBArg.val <= 0:
        return toolErr("Argument 'maxBytes' must be > 0")
      let maxBytes = min(maxBArg.val, MaxReadMaxBytes)

      let resolved = resolveWorkspacePath(wsRoot, pArg.val)
      if not resolved.ok:
        return toolErr(resolved.error)
      if dirExists(resolved.path):
        return toolErr("Path is a directory: " & resolved.relPath)
      if not fileExists(resolved.path):
        return toolErr("File not found: " & resolved.relPath)
      try:
        let fSize = getFileSize(resolved.path)
        if fSize > int64(maxBytes):
          return toolErr("File exceeds maxBytes limit (" & $maxBytes & "): " & resolved.relPath)
        let content = readFile(resolved.path)
        result = toolOk(%*{"path": resolved.relPath, "content": content})
      except OSError as e:
        result = toolErr("Failed to read file: " & e.msg)
      except IOError as e:
        result = toolErr("Failed to read file: " & e.msg)
  )

  provider.registerTool(
    ToolSpec(
      name: "dev_file_write",
      description: "Write a text file inside the workspace jail when write policy is enabled.",
      category: "dev",
      readOnly: false,
      inputSchema: %*{
        "type": "object",
        "required": ["path", "content"],
        "properties": {
          "path": {"type": "string"},
          "content": {"type": "string"}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      if not canWrite:
        return toolErr("Write access forbidden by policy (allowWrite = false)")
      let pArg = getStringArg(args, "path")
      if not pArg.ok:
        return toolErr(pArg.error)
      if not pArg.present or pArg.val.strip().len == 0:
        return toolErr("Missing required argument 'path'")
      let cArg = getStringArg(args, "content")
      if not cArg.ok:
        return toolErr(cArg.error)
      if not cArg.present:
        return toolErr("Missing required argument 'content'")

      let resolved = resolveWorkspacePathEx(wsRoot, pArg.val)
      if not resolved.ok:
        return toolErr(resolved.error)
      if dirExists(resolved.path):
        return toolErr("Target path is a directory: " & resolved.relPath)
      if resolved.targetIsSymlink or symlinkExists(resolved.path):
        return toolErr("Refusing to overwrite symlink target: " & pArg.val)
      try:
        let pDir = parentDir(resolved.path)
        if pDir.len > 0 and not dirExists(pDir):
          createDir(pDir)
        writeFile(resolved.path, cArg.val)
        result = toolOk(%*{"path": resolved.relPath, "bytes": cArg.val.len})
      except OSError as e:
        result = toolErr("Failed to write file: " & e.msg)
      except IOError as e:
        result = toolErr("Failed to write file: " & e.msg)
  )

  provider.registerTool(
    ToolSpec(
      name: "dev_file_list",
      description: "List regular files recursively inside a workspace directory in sorted order.",
      category: "dev",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "properties": {
          "path": {"type": "string"}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      let pArg = getStringArg(args, "path", ".")
      if not pArg.ok:
        return toolErr(pArg.error)
      let relTarget = if pArg.present: pArg.val else: "."
      let rootRes = resolveWorkspacePath(wsRoot, ".")
      if not rootRes.ok:
        return toolErr(rootRes.error)
      let resolved = resolveWorkspacePath(wsRoot, relTarget)
      if not resolved.ok:
        return toolErr(resolved.error)
      if not dirExists(resolved.path):
        return toolErr("Not a directory: " & resolved.relPath)
      let files = collectWorkspaceFiles(wsRoot, resolved.relPath, rootRes.path)
      var arr = newJArray()
      for f in files:
        arr.add(newJString(f))
      result = toolOk(%*{"files": arr})
  )

  provider.registerTool(
    ToolSpec(
      name: "dev_text_search",
      description: "Search for literal text matches across workspace files in sorted order.",
      category: "dev",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "required": ["query"],
        "properties": {
          "query": {"type": "string"},
          "path": {"type": "string"},
          "maxResults": {"type": "integer", "minimum": 1}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      let qArg = getStringArg(args, "query")
      if not qArg.ok:
        return toolErr(qArg.error)
      if not qArg.present or qArg.val.len == 0:
        return toolErr("Empty search query")
      let pArg = getStringArg(args, "path", ".")
      if not pArg.ok:
        return toolErr(pArg.error)
      let maxRArg = getIntArg(args, "maxResults", DefaultSearchMaxResults)
      if not maxRArg.ok:
        return toolErr(maxRArg.error)
      if maxRArg.val <= 0:
        return toolErr("Argument 'maxResults' must be > 0")

      let rootRes = resolveWorkspacePath(wsRoot, ".")
      if not rootRes.ok:
        return toolErr(rootRes.error)
      let relTarget = if pArg.present: pArg.val else: "."
      let resolved = resolveWorkspacePath(wsRoot, relTarget)
      if not resolved.ok:
        return toolErr(resolved.error)

      var targetFiles: seq[string] = @[]
      if fileExists(resolved.path) and not dirExists(resolved.path):
        targetFiles = @[resolved.relPath]
      elif dirExists(resolved.path):
        targetFiles = collectWorkspaceFiles(wsRoot, resolved.relPath, rootRes.path)
      else:
        return toolErr("Path not found: " & resolved.relPath)

      var matches = newJArray()
      for relFile in targetFiles:
        if matches.len >= maxRArg.val:
          break
        let fRes = resolveWorkspacePath(wsRoot, relFile)
        if not fRes.ok:
          continue
        try:
          if getFileSize(fRes.path) > MaxSearchFileBytes:
            continue
          let content = readFile(fRes.path)
          if '\0' in content:
            continue
          var lineNo = 0
          for line in splitLines(content):
            lineNo = lineNo + 1
            if qArg.val in line:
              matches.add(%*{
                "file": relFile,
                "line": lineNo,
                "text": line
              })
              if matches.len >= maxRArg.val:
                break
        except OSError:
          continue
        except IOError:
          continue
      result = toolOk(%*{"matches": matches})
  )

  provider.registerTool(
    ToolSpec(
      name: "dev_git_status",
      description: "Show short git working tree status for the workspace repository.",
      category: "dev",
      readOnly: true,
      inputSchema: %*{"type": "object", "properties": {}}
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      discard args
      result = runGitSubcommand(wsRoot, @["status", "--short", "-b"])
  )

  provider.registerTool(
    ToolSpec(
      name: "dev_git_diff",
      description: "Show git diff (working tree or staged) for the workspace repository.",
      category: "dev",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "properties": {
          "staged": {"type": "boolean"}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      let stArg = getBoolArg(args, "staged", false)
      if not stArg.ok:
        return toolErr(stArg.error)
      let gitArgs = if stArg.val: @["diff", "--cached"] else: @["diff"]
      result = runGitSubcommand(wsRoot, gitArgs)
  )

  provider.registerTool(
    ToolSpec(
      name: "dev_git_log",
      description: "Show recent oneline git commit history for the workspace repository.",
      category: "dev",
      readOnly: true,
      inputSchema: %*{
        "type": "object",
        "properties": {
          "limit": {"type": "integer", "minimum": 1, "maximum": 100}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      let limArg = getIntArg(args, "limit", 5)
      if not limArg.ok:
        return toolErr(limArg.error)
      if limArg.val <= 0:
        return toolErr("Argument 'limit' must be > 0")
      let limit = min(limArg.val, 100)
      result = runGitSubcommand(wsRoot, @["log", "-n", $limit, "--oneline"])
  )

  provider.registerTool(
    ToolSpec(
      name: "dev_shell",
      description: "Execute a bounded shell command inside the workspace when allowShell is enabled.",
      category: "dev",
      readOnly: false,
      inputSchema: %*{
        "type": "object",
        "required": ["command"],
        "properties": {
          "command": {"type": "string"},
          "timeoutMs": {"type": "integer", "minimum": 50, "maximum": 60000}
        }
      }
    ),
    proc(args: JsonNode): ToolResult {.gcsafe.} =
      if not canShell:
        return toolErr("Shell execution forbidden by policy (allowShell = false)")
      let cmdArg = getStringArg(args, "command")
      if not cmdArg.ok:
        return toolErr(cmdArg.error)
      let cmdStr = cmdArg.val.strip()
      if not cmdArg.present or cmdStr.len == 0:
        return toolErr("Empty shell command")
      if '\0' in cmdStr:
        return toolErr("NUL byte forbidden in shell command")
      let allowCheck = validateAllowlistShellCommand(cmdStr, allowListCopy)
      if not allowCheck.ok:
        return toolErr("Shell command blocked by shellAllowlist policy")

      let tArg = getIntArg(args, "timeoutMs", DefaultShellTimeoutMs)
      if not tArg.ok:
        return toolErr(tArg.error)
      if tArg.val <= 0:
        return toolErr("Argument 'timeoutMs' must be > 0")
      let timeoutMs = clamp(tArg.val, MinShellTimeoutMs, MaxShellTimeoutMs)

      let rootRes = resolveWorkspacePath(wsRoot, ".")
      if not rootRes.ok:
        return toolErr(rootRes.error)

      # En mode liste blanche, exécuter directement sans sh -c pour éviter tout différentiel de parseur shell
      let runRes =
        if allowListCopy.len > 0:
          let exeName = allowCheck.tokens[0]
          let exeArgs = if allowCheck.tokens.len > 1: allowCheck.tokens[1 .. ^1] else: @[]
          runProcessWithTimeout(exeName, rootRes.path, exeArgs, timeoutMs, {poUsePath}, env = scrubbedShellEnv())
        else:
          runProcessWithTimeout("sh", rootRes.path, @["-c", cmdStr], timeoutMs, {poUsePath}, env = scrubbedShellEnv())
      if not runRes.ok:
        return toolErr(runRes.error)

      let outTrim = runRes.stdoutStr.strip()
      let errTrim = runRes.stderrStr.strip()
      let payload = %*{
        "exitCode": runRes.exitCode,
        "stdout": outTrim,
        "stderr": errTrim,
        "timedOut": runRes.timedOut
      }
      if runRes.timedOut:
        return toolErr("Shell command timed out after " & $timeoutMs & " ms", payload)
      if runRes.exitCode != 0:
        let errDetail = if errTrim.len > 0: ": " & errTrim else: ""
        return toolErr("Command exited " & $runRes.exitCode & errDetail, payload)
      result = toolOk(payload)
  )
