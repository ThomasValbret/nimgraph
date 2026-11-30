## Suite de tests hors-ligne des outils documentaires (T10, R2, R12, R21).
import std/[unittest, json, os, strutils]
import tools/[types, provider]

when compileOption("threads"):
  type
    DocWorkerArg = object
      prov: ToolProvider
      ok: bool

  proc docSearchWorker(arg: ptr DocWorkerArg) {.thread.} =
    let res = arg[].prov.run("doc_search", %*{"path": ".", "query": "schemaVersion"})
    arg[].ok = res.ok and res.output["hits"].len >= 1

proc makeTempRoot(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_doc_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

proc seedSyntheticDocs(ws: string, brokenLink: bool = false) =
  createDir(ws / "docs")
  createDir(ws / "src")
  writeFile(ws / "docs" / "guide.md",
    "# Nimgraph Guide\n\nSee [Spec Sample](spec_sample.md#section-two) for details.\n")
  let extra = if brokenLink: "\nBroken reference: [missing doc](nope.md)\n" else: ""
  writeFile(ws / "docs" / "spec_sample.md",
    "# Specification Sample\n\n" &
    "## Section One\n\n" &
    "R8: Roles live in JSON files.\n\n" &
    "## Section Two\n\n" &
    "R9: Every persisted artifact carries schemaVersion \"1.0\" and fails closed.\n" &
    extra)
  writeFile(ws / "src" / "sample_mod.nim",
    "proc validateSchema*(version: string): bool =\n" &
    "  ## Validate schemaVersion equals 1.0.\n" &
    "  result = version == \"1.0\"\n")

suite "Tools Doc (T10, R2, R12, R21)":
  test "T1/D7: static audit of zero forbidden imports and zero inheritance in doc_tools":
    const docFiles = [
      staticRead("../src/tools/doc_tools.nim"),
      staticRead("../src/tools/doc_parse.nim"),
      staticRead("../src/tools/doc_query.nim"),
      staticRead("../src/tools/doc_verify.nim")
    ]
    for docSrc in docFiles:
      for pat in ["of RootObj", "of CatchableError", "of Exception"]:
        check(not docSrc.contains(pat))
      for line in docSrc.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in ["core", "channels", "roles", "motifs", "llm", "store", "cli", "re", "db_sqlite"]:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))

  test "doc_index, doc_search (literal regex-safe), doc_extract, doc_check on synthetic workspace":
    let tmp = makeTempRoot("syn")
    try:
      let ws = tmp / "ws"
      createDir(ws)
      let emptyProv = defaultToolProvider(ws)
      let emptyIdx = emptyProv.run("doc_index", %*{"path": "."})
      check(emptyIdx.ok)
      check(emptyIdx.output["entries"].len == 0)

      seedSyntheticDocs(ws, brokenLink = false)
      let prov = defaultToolProvider(ws)

      let idxRes = prov.run("doc_index", %*{"path": "."})
      check(idxRes.ok)
      check(idxRes.output["entries"].len == 3)

      let sRes = prov.run("doc_search", %*{"path": ".", "query": "schemaVersion"})
      check(sRes.ok)
      check(sRes.output["hits"].len >= 2)

      # Literal search must not crash on invalid regex characters
      let punctRes = prov.run("doc_search", %*{"path": ".", "query": "[a-z]+(foo"})
      check(punctRes.ok)
      check(punctRes.output["hits"].len == 0)
      check(not prov.run("doc_search", %*{"path": ".", "query": ""}).ok)

      # doc_extract heading & clause & nonexistent & traversal
      let extSec = prov.run("doc_extract", %*{"path": "docs/spec_sample.md", "target": "## Section Two"})
      check(extSec.ok)
      check("R9:" in extSec.output["content"].getStr())
      check("R8:" notin extSec.output["content"].getStr())

      let extClause = prov.run("doc_extract", %*{"path": "docs/spec_sample.md", "target": "R9"})
      check(extClause.ok)
      check("schemaVersion" in extClause.output["content"].getStr())

      check(not prov.run("doc_extract", %*{"path": "docs/spec_sample.md", "target": "## Nonexistent"}).ok)
      check(not prov.run("doc_index", %*{"path": "../../etc"}).ok)

      # Valid doc_check
      let chkOk = prov.run("doc_check", %*{"path": "."})
      check(chkOk.ok)
      check(chkOk.output["passed"].getBool())
      check(chkOk.output["issues"].len == 0)

      # Broken link + broken anchor + missing Nim doc-comment + unclosed fence
      seedSyntheticDocs(ws, brokenLink = true)
      writeFile(ws / "docs" / "empty.md", "")
      writeFile(ws / "docs" / "unclosed.md", "# Title\n```nim\nproc x() = discard\n")
      writeFile(ws / "docs" / "bad_anchor.md", "# A\nSee [bad](spec_sample.md#no-such-anchor).\n")
      writeFile(ws / "src" / "missing_doc.nim",
        "proc undocumented*(a: int,\n                   b: int = 0): int =\n  result = a + b\n")
      let chkBad = prov.run("doc_check", %*{"path": "."})
      check(chkBad.ok)
      check(not chkBad.output["passed"].getBool())
      var sawBrokenLink = false
      var sawBrokenAnchor = false
      var sawMissingDoc = false
      for iss in chkBad.output["issues"]:
        let txt = iss["issue"].getStr()
        if "nope.md" in txt:
          sawBrokenLink = true
        if "broken_anchor" in txt:
          sawBrokenAnchor = true
        if "missing_doc_comment" in txt:
          sawMissingDoc = true
      check(sawBrokenLink)
      check(sawBrokenAnchor)
      check(sawMissingDoc)
    finally:
      removeDir(tmp)

  test "Real repository verification: docs/SPEC.md, src/core/, and src/tools/":
    let repoRoot = currentSourcePath().parentDir().parentDir()
    let prov = defaultToolProvider(repoRoot)

    let idxCore = prov.run("doc_index", %*{"path": "src/core"})
    check(idxCore.ok)
    check(idxCore.output["entries"].len >= 8)

    let extSpec = prov.run("doc_extract", %*{"path": "docs/SPEC.md", "target": "R9"})
    check(extSpec.ok)
    check("schemaVersion" in extSpec.output["content"].getStr())

    let extSec = prov.run("doc_extract", %*{"path": "docs/SPEC.md", "target": "### 5.6 Sémantiques de canal (`SPEC 5.6`)"})
    check(extSec.ok)
    check("csBarrier" in extSec.output["content"].getStr())

    # Multiline signatures and {.borrow.} procs in src/core/ and src/tools/ must pass with 0 false positives
    let chkCore = prov.run("doc_check", %*{"path": "src/core"})
    check(chkCore.ok)
    check(chkCore.output["passed"].getBool())

    let chkTools = prov.run("doc_check", %*{"path": "src/tools"})
    check(chkTools.ok)
    check(chkTools.output["passed"].getBool())

    let chkDocs = prov.run("doc_check", %*{"path": "docs"})
    check(chkDocs.ok)
    check(chkDocs.output["passed"].getBool())

  test "Cyclic directory symlinks terminate immediately with no duplicates across doc tools":
    let tmp = makeTempRoot("symlink_loop")
    try:
      let ws = tmp / "ws"
      createDir(ws)
      createDir(ws / "sub")
      writeFile(ws / "spec.md", "# Spec\n\nR9: Cyclic loop test clause.\n")
      writeFile(ws / "sub" / "mod.nim",
        "proc okFunc*(x: int): int =\n  ## Valid doc.\n  result = x\n")
      createSymlink(".", ws / "self_loop")
      createSymlink("..", ws / "sub" / "up_loop")

      let prov = defaultToolProvider(ws)
      let idxRes = prov.run("doc_index", %*{"path": "."})
      check(idxRes.ok)
      check(idxRes.output["entries"].len == 2)
      check(idxRes.output["entries"][0]["file"].getStr() == "spec.md")
      check(idxRes.output["entries"][1]["file"].getStr() == "sub/mod.nim")

      let sRes = prov.run("doc_search", %*{"path": ".", "query": "Cyclic loop"})
      check(sRes.ok)
      check(sRes.output["hits"].len == 1)

      let extRes = prov.run("doc_extract", %*{"path": ".", "target": "R9"})
      check(extRes.ok)
      check("Cyclic loop" in extRes.output["content"].getStr())

      let chkRes = prov.run("doc_check", %*{"path": "."})
      check(chkRes.ok)
      check(chkRes.output["passed"].getBool())
    finally:
      removeDir(tmp)

  test "Nim triple-quoted strings, char literals in signatures, and multi-backtick Markdown inline code":
    let tmp = makeTempRoot("scanner_edge")
    try:
      let ws = tmp / "ws"
      createDir(ws)
      writeFile(ws / "tricky.nim",
        "const banner = \"\"\"\n" &
        "proc fakeInMultiStr*(x: int): int =\n" &
        "  result = x\n" &
        "\"\"\"\n\n" &
        "proc charQuoteMulti*(\n" &
        "  c: char = '\"',\n" &
        "  q: char = '\\'',\n" &
        "  u: uint64 = 0'u64,\n" &
        "  d: int = 1\n" &
        "): int =\n" &
        "  ## Documented proc with char literals and uint64 suffix.\n" &
        "  discard banner\n" &
        "  discard c\n" &
        "  discard q\n" &
        "  discard u\n" &
        "  result = d\n")
      writeFile(ws / "guide.md",
        "# Guide\n\n" &
        "Inline double backticks ``[not_a_link](missing_in_code.md)`` and " &
        "triple backticks ```[also_not](missing_in_triple.md)``` and " &
        "nested ``a `b` [still_not](missing3.md)`` must be ignored.\n")

      let prov = defaultToolProvider(ws)
      let idxRes = prov.run("doc_index", %*{"path": "tricky.nim"})
      check(idxRes.ok)
      check(idxRes.output["entries"].len == 1)
      let syms = idxRes.output["entries"][0]["symbols"]
      check(syms.len == 1)
      check(syms[0]["name"].getStr() == "charQuoteMulti*")

      let chkRes = prov.run("doc_check", %*{"path": "."})
      check(chkRes.ok)
      check(chkRes.output["passed"].getBool())
      check(chkRes.output["issues"].len == 0)
    finally:
      removeDir(tmp)

  test "Concurrent doc_search execution under std/typedthreads":
    when compileOption("threads"):
      let tmp = makeTempRoot("threads")
      try:
        let ws = tmp / "ws"
        createDir(ws)
        seedSyntheticDocs(ws)
        let prov = defaultToolProvider(ws)
        var args: array[4, DocWorkerArg]
        var threads: array[4, Thread[ptr DocWorkerArg]]
        for i in 0 ..< 4:
          args[i] = DocWorkerArg(prov: prov, ok: false)
          createThread(threads[i], docSearchWorker, addr args[i])
        joinThreads(threads)
        for i in 0 ..< 4:
          check(args[i].ok)
      finally:
        removeDir(tmp)
