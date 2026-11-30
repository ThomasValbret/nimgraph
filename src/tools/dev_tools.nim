## Façade de réexportation des outils de développement et enregistrement dev_* (SPEC 8.3, R21, R29, C11.3, SI-21).
import std/[json, os, osproc, strutils]
import ./[types, dev_support]

export dev_support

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
