## Suite de tests hors-ligne des outils dev et du ToolProvider (T10, R2, R12, R21, R29).
import std/[unittest, json, os, osproc, strutils]
import tools/[types, provider]

when compileOption("threads"):
  type
    DevWorkerArg = object
      prov: ToolProvider
      idx: int
      ok: bool
      content: string

  proc devReadWorker(arg: ptr DevWorkerArg) {.thread.} =
    let res = arg[].prov.run("dev_file_read", %*{"path": "shared.txt"})
    arg[].ok = res.ok and res.output["content"].getStr() == "concurrent_ok"
    if res.ok:
      arg[].content = res.output["content"].getStr()

proc makeTempRoot(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_dev_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

suite "Tools Dev & Provider (T10, R2, R12, R21, R29)":
  test "T1/D7: static audit of zero forbidden imports and zero inheritance in src/tools":
    const toolFiles = [
      staticRead("../src/tools/types.nim"),
      staticRead("../src/tools/provider.nim"),
      staticRead("../src/tools/dev_tools.nim"),
      staticRead("../src/tools/dev_support.nim"),
      staticRead("../src/tools/web_tools.nim"),
      staticRead("../src/tools/web_ssrf.nim"),
      staticRead("../src/tools/web_html.nim"),
      staticRead("../src/tools/web_transport.nim"),
      staticRead("../src/tools/doc_tools.nim"),
      staticRead("../src/tools/doc_parse.nim"),
      staticRead("../src/tools/doc_query.nim"),
      staticRead("../src/tools/doc_verify.nim"),
      staticRead("../src/tools/sql_tools.nim"),
      staticRead("../src/tools/sql_sqlite.nim")
    ]
    const forbiddenTokens = ["of RootObj", "of CatchableError", "of Exception"]
    const forbiddenImports = ["core", "channels", "roles", "motifs", "llm", "store", "cli", "re", "db_sqlite"]
    for src in toolFiles:
      for pat in forbiddenTokens:
        check(not src.contains(pat))
      for line in src.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in forbiddenImports:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))
            check(not trimmed.contains("," & modName))

  test "ToolProvider registry: 17 canonical tools sorted, fail-closed registration, exception-safe run (R21)":
    let tmp = makeTempRoot("prov")
    try:
      let prov = defaultToolProvider(tmp)
      let specs = prov.listTools()
      check(specs.len == 17)
      for i in 1 ..< specs.len:
        check(specs[i - 1].name < specs[i].name)
      for expected in [
        "dev_file_read", "dev_file_write", "dev_file_list", "dev_text_search",
        "dev_git_status", "dev_git_diff", "dev_git_log", "dev_shell",
        "web_search", "web_fetch",
        "doc_index", "doc_search", "doc_extract", "doc_check",
        "sql_query", "sql_schema", "sql_check"
      ]:
        check(prov.hasTool(expected))
      check(not prov.hasTool("unknown_tool"))

      let unknownRes = prov.run("unknown_tool", newJObject())
      check(not unknownRes.ok)
      check("Unknown tool" in unknownRes.error)

      var customProv = newToolProvider()
      expect(ValueError):
        customProv.registerTool(ToolSpec(name: ""), proc(a: JsonNode): ToolResult {.gcsafe.} = toolOk())
      expect(ValueError):
        customProv.registerTool(ToolSpec(name: "nil_fn"), nil)
      customProv.registerTool(
        ToolSpec(name: "boom", description: "raises", category: "test", readOnly: true),
        proc(args: JsonNode): ToolResult {.gcsafe.} =
          discard args
          raise newException(ValueError, "simulated tool crash")
      )
      expect(ValueError):
        customProv.registerTool(
          ToolSpec(name: "boom"),
          proc(args: JsonNode): ToolResult {.gcsafe.} =
            discard args
            toolOk()
        )
      # R21: exception inside ToolFn is contained and converted to ToolResult(ok: false)
      let boomRes = customProv.run("boom", nil)
      check(not boomRes.ok)
      check("simulated tool crash" in boomRes.error)
      check(not boomRes.output.isNil)
      check(not boomRes.meta.isNil)
    finally:
      removeDir(tmp)

  test "Workspace jail: traversal, prefix collision, symlink escape, dangling symlink, NUL, empty":
    let tmp = makeTempRoot("jail")
    try:
      let ws = tmp / "ws"
      let ws2 = tmp / "ws2"
      let outside = tmp / "outside"
      createDir(ws)
      createDir(ws2)
      createDir(outside)
      writeFile(ws2 / "secret.txt", "ws2_secret")
      writeFile(outside / "secret.txt", "outside_secret")

      # Traversal & prefix collision & NUL & empty
      check(not resolveWorkspacePath(ws, "../../etc/passwd").ok)
      check(not resolveWorkspacePath(ws, "../ws2/secret.txt").ok)
      check(not resolveWorkspacePath(ws, ws2 / "secret.txt").ok)
      check(not resolveWorkspacePath(ws, "").ok)
      check(not resolveWorkspacePath(ws, "   ").ok)
      check(not resolveWorkspacePath(ws, "a\0b.txt").ok)

      # Symlink directory pointing outside (both existing file and new nested file)
      createSymlink(outside, ws / "link_out")
      check(not resolveWorkspacePath(ws, "link_out/secret.txt").ok)
      check(not resolveWorkspacePath(ws, "link_out/new_sub/new.txt").ok)

      # Dangling symlink pointing outside & inside
      createSymlink(outside / "missing.txt", ws / "dangling_out")
      check(not resolveWorkspacePath(ws, "dangling_out").ok)
      createSymlink(ws / "missing_inner.txt", ws / "dangling_in")
      check(not resolveWorkspacePath(ws, "dangling_in").ok)

      # Valid nested new file path & valid internal symlink
      let validNew = resolveWorkspacePath(ws, "sub/dir/new.txt")
      check(validNew.ok)
      check(validNew.relPath == "sub/dir/new.txt")

      createDir(ws / "real_dir")
      writeFile(ws / "real_dir" / "ok.txt", "inside")
      createSymlink(ws / "real_dir", ws / "link_in")
      let validSym = resolveWorkspacePath(ws, "link_in/ok.txt")
      check(validSym.ok)
      check(validSym.relPath == "real_dir/ok.txt")
    finally:
      removeDir(tmp)

  test "dev_file_read, dev_file_write (allowWrite gate), dev_file_list, dev_text_search":
    let tmp = makeTempRoot("files")
    try:
      let ws = tmp / "ws"
      createDir(ws)

      let roProv = defaultToolProvider(ws, allowWrite = false)
      let deniedWrite = roProv.run("dev_file_write", %*{"path": "a.txt", "content": "nope"})
      check(not deniedWrite.ok)
      check("allowWrite" in deniedWrite.error)

      let rwProv = defaultToolProvider(ws, allowWrite = true)
      let w1 = rwProv.run("dev_file_write", %*{"path": "sub/beta.nim", "content": "let x = 1\nTARGET_TOKEN\n"})
      check(w1.ok)
      check(w1.output["path"].getStr() == "sub/beta.nim")
      check(w1.output["bytes"].getInt() == 23)

      let w2 = rwProv.run("dev_file_write", %*{"path": "alpha.txt", "content": "alpha\n"})
      check(w2.ok)

      let r1 = rwProv.run("dev_file_read", %*{"path": "sub/beta.nim"})
      check(r1.ok)
      check("TARGET_TOKEN" in r1.output["content"].getStr())
      check(not rwProv.run("dev_file_read", %*{"path": "missing.txt"}).ok)
      check(not rwProv.run("dev_file_read", %*{"path": "."}).ok)
      let travRead = rwProv.run("dev_file_read", %*{"path": "../../etc/passwd"})
      check(not travRead.ok)
      check("jail" in travRead.error.toLowerAscii())

      # .git directory must be excluded from dev_file_list and dev_text_search
      createDir(ws / ".git")
      writeFile(ws / ".git" / "config", "TARGET_TOKEN")
      let lsRes = rwProv.run("dev_file_list", %*{"path": "."})
      check(lsRes.ok)
      let files = lsRes.output["files"]
      check(files.len == 2)
      check(files[0].getStr() == "alpha.txt")
      check(files[1].getStr() == "sub/beta.nim")

      let sHit = rwProv.run("dev_text_search", %*{"query": "TARGET_TOKEN", "path": "."})
      check(sHit.ok)
      check(sHit.output["matches"].len == 1)
      check(sHit.output["matches"][0]["file"].getStr() == "sub/beta.nim")
      check(sHit.output["matches"][0]["line"].getInt() == 2)

      let sMiss = rwProv.run("dev_text_search", %*{"query": "NO_SUCH_TOKEN", "path": "."})
      check(sMiss.ok)
      check(sMiss.output["matches"].len == 0)
      check(not rwProv.run("dev_text_search", %*{"query": "", "path": "."}).ok)

      # Symlink overwrite guard: inside file symlink refused; inside dir symlink to regular file allowed
      writeFile(ws / "ok.txt", "ORIGINAL")
      createSymlink(ws / "ok.txt", ws / "link_inside_file")
      let symWrite = rwProv.run("dev_file_write", %*{"path": "link_inside_file", "content": "OVERWRITTEN"})
      check(not symWrite.ok)
      check("Refusing to overwrite symlink target" in symWrite.error)
      check(readFile(ws / "ok.txt") == "ORIGINAL")

      createDir(ws / "real_dir")
      createSymlink(ws / "real_dir", ws / "link_dir")
      let dirSymWrite = rwProv.run("dev_file_write", %*{"path": "link_dir/new_sub/good.txt", "content": "GOOD"})
      check(dirSymWrite.ok)
      check(readFile(ws / "real_dir" / "new_sub" / "good.txt") == "GOOD")
    finally:
      removeDir(tmp)

  test "Cyclic directory symlinks terminate immediately with no duplicate entries in dev_file_list and dev_text_search":
    let tmp = makeTempRoot("symlink_loop")
    try:
      let ws = tmp / "ws"
      createDir(ws)
      createDir(ws / "sub")
      writeFile(ws / "root_note.txt", "LOOP_TOKEN\n")
      writeFile(ws / "sub" / "nested.txt", "LOOP_TOKEN\n")
      createSymlink(".", ws / "self_loop")
      createSymlink("..", ws / "sub" / "up_loop")

      let prov = defaultToolProvider(ws)
      let lsRes = prov.run("dev_file_list", %*{"path": "."})
      check(lsRes.ok)
      let files = lsRes.output["files"]
      check(files.len == 2)
      check(files[0].getStr() == "root_note.txt")
      check(files[1].getStr() == "sub/nested.txt")

      let sRes = prov.run("dev_text_search", %*{"query": "LOOP_TOKEN", "path": "."})
      check(sRes.ok)
      check(sRes.output["matches"].len == 2)
      check(sRes.output["matches"][0]["file"].getStr() == "root_note.md".replace(".md", ".txt"))
      check(sRes.output["matches"][1]["file"].getStr() == "sub/nested.txt")
    finally:
      removeDir(tmp)

  test "dev_git_status, dev_git_diff, dev_git_log and non-git fail-closed":
    let tmp = makeTempRoot("git")
    try:
      let nonGit = tmp / "nongit"
      createDir(nonGit)
      let ngProv = defaultToolProvider(nonGit)
      check(not ngProv.run("dev_git_status", newJObject()).ok)
      check(not ngProv.run("dev_git_diff", newJObject()).ok)
      check(not ngProv.run("dev_git_log", newJObject()).ok)

      let repo = tmp / "repo"
      createDir(repo)
      let initRes = execCmdEx("git init && git config user.email t@nimgraph.test && git config user.name Tester",
        workingDir = repo)
      check(initRes.exitCode == 0)
      writeFile(repo / "sample.nim", "let a = 1\n")
      let commitRes = execCmdEx("git add . && git commit -m \"initial commit\"", workingDir = repo)
      check(commitRes.exitCode == 0)
      writeFile(repo / "sample.nim", "let a = 2\n# TARGET_TOKEN\n")

      let gitProv = defaultToolProvider(repo)
      let gs = gitProv.run("dev_git_status", newJObject())
      check(gs.ok)
      check("sample.nim" in gs.output["output"].getStr())

      let gd = gitProv.run("dev_git_diff", newJObject())
      check(gd.ok)
      check("TARGET_TOKEN" in gd.output["output"].getStr())

      let gl = gitProv.run("dev_git_log", %*{"limit": 1})
      check(gl.ok)
      check("initial commit" in gl.output["output"].getStr())
    finally:
      removeDir(tmp)

  test "dev_shell policy gate, allowlist, non-zero exit + stderr, and timeout":
    let tmp = makeTempRoot("shell")
    try:
      let ws = tmp / "ws"
      createDir(ws)

      let noShell = defaultToolProvider(ws, allowShell = false)
      let blocked = noShell.run("dev_shell", %*{"command": "echo hi"})
      check(not blocked.ok)
      check("allowShell" in blocked.error)

      let allowProv = defaultToolProvider(ws, allowShell = true, shellAllowlist = @["echo"])
      let allowedOk = allowProv.run("dev_shell", %*{"command": "echo hello_allow"})
      check(allowedOk.ok)
      check(allowedOk.output["exitCode"].getInt() == 0)
      check(allowedOk.output["stdout"].getStr() == "hello_allow")
      check(not allowProv.run("dev_shell", %*{"command": "pwd"}).ok)
      check(not allowProv.run("dev_shell", %*{"command": "echo ok; pwd"}).ok)

      let freeShell = defaultToolProvider(ws, allowShell = true)
      let errCmd = freeShell.run("dev_shell", %*{"command": "echo err_msg >&2; exit 42"})
      check(not errCmd.ok)
      check(errCmd.output["exitCode"].getInt() == 42)
      check("err_msg" in errCmd.output["stderr"].getStr())

      let timed = freeShell.run("dev_shell", %*{"command": "sleep 2", "timeoutMs": 150})
      check(not timed.ok)
      check(timed.output["timedOut"].getBool())
      check(timed.output["exitCode"].getInt() == 124)
    finally:
      removeDir(tmp)

  test "Concurrent ToolProvider.run under std/typedthreads ({.gcsafe.})":
    when compileOption("threads"):
      let tmp = makeTempRoot("threads")
      try:
        let ws = tmp / "ws"
        createDir(ws)
        writeFile(ws / "shared.txt", "concurrent_ok")
        let prov = defaultToolProvider(ws)

        var args: array[4, DevWorkerArg]
        var threads: array[4, Thread[ptr DevWorkerArg]]
        for i in 0 ..< 4:
          args[i] = DevWorkerArg(prov: prov, idx: i, ok: false, content: "")
          createThread(threads[i], devReadWorker, addr args[i])
        joinThreads(threads)
        for i in 0 ..< 4:
          check(args[i].ok)
          check(args[i].content == "concurrent_ok")
      finally:
        removeDir(tmp)
