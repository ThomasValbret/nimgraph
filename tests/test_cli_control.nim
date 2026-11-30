## Suite hors-ligne de la CLI : ControlSpec déclarative, aide et audit statique (T1, D7, I1, P1-P5, C11.4).
import std/[unittest, json, os, strutils]
import tools/provider
import cli/[control, runner, cli]

suite "CLI ControlSpec (T1, P1-P5, C11.4)":
  test "T1/D7/I1: static audit of src/cli/*.nim for zero inheritance, zero std/threadpool, and valid doc-comments":
    const files = [
      ("src/cli/control.nim", staticRead("../src/cli/control.nim")),
      ("src/cli/control_types.nim", staticRead("../src/cli/control_types.nim")),
      ("src/cli/control_spec.nim", staticRead("../src/cli/control_spec.nim")),
      ("src/cli/control_parse.nim", staticRead("../src/cli/control_parse.nim")),
      ("src/cli/renderer.nim", staticRead("../src/cli/renderer.nim")),
      ("src/cli/runner.nim", staticRead("../src/cli/runner.nim")),
      ("src/cli/cli.nim", staticRead("../src/cli/cli.nim")),
      ("src/cli/orch.nim", staticRead("../src/cli/orch.nim")),
      ("src/cli/nimgraph.nim", staticRead("../src/cli/nimgraph.nim"))
    ]
    for item in files:
      let src = item[1]
      for pat in ["of RootObj", "of CatchableError", "of Exception", "threadpool"]:
        check(not src.contains(pat))

    let tp = defaultToolProvider(getCurrentDir())
    let chkCli = tp.run("doc_check", %*{"path": "src/cli"})
    check(chkCli.ok)
    check(chkCli.output["passed"].getBool())
    let chkReadme = tp.run("doc_check", %*{"path": "README.md"})
    check(chkReadme.ok)
    if not chkReadme.output["passed"].getBool():
      echo "README doc_check issues: ", chkReadme.output["issues"]
    check(chkReadme.output["passed"].getBool())

  test "P1-P5: ControlSpec declarative help, --flag=val, bounds, and policy exit 2":
    let spec = buildControlSpec()
    let helpGlobal = renderHelp(spec)
    check("Usage:" in helpGlobal)
    for cmd in ["run", "replay", "validate", "inspect", "nodes", "motifs", "demo", "help"]:
      check(cmd in helpGlobal)
    let helpRun = renderHelp(spec, "run")
    check("Usage: orch run" in helpRun)
    check("--max-budget-eur" in helpRun)

    # Valid --flag=val and --flag val forms
    let p1 = parseCliArgs(spec, @[
      "run", "g.json", "--mode=mock", "--layout=stream",
      "--width=80", "--no-color=false", "--max-budget-eur=0.25",
      "--concurrency=3", "--prompt=hello"
    ])
    check(p1.ok)
    check(getFlagStr(p1, "--mode") == "mock")
    check(getFlagStr(p1, "--layout") == "stream")
    check(getFlagInt(p1, "--width") == 80)
    check(not getFlagBool(p1, "--no-color"))
    check(getFlagFloat(p1, "--max-budget-eur") == 0.25)
    check(getFlagInt(p1, "--concurrency") == 3)
    check(getFlagStr(p1, "--prompt") == "hello")

    # --max-budget-eur 0.0 allowed at parse time (blocked at runtime with exit 1)
    let pZero = parseCliArgs(spec, @["run", "g.json", "--max-budget-eur", "0.0"])
    check(pZero.ok)

    # Exit 2 usage errors
    let badCases = @[
      @["unknowncmd"],
      @["run", "g.json", "--unknown-flag"],
      @["run"],
      @["nodes", "extra"],
      @["help", "nonexistent"],
      @["help", "a", "b"],
      @["run", "g.json", "--mode", "bogus"],
      @["demo", "--layout", "grid"],
      @["demo", "--motif", "unknown"],
      @["demo", "--width", "0"],
      @["demo", "--width", "-5"],
      @["demo", "--width", "abc"],
      @["demo", "--width="],
      @["demo", "--concurrency", "0"],
      @["run", "g.json", "--no-color=maybe"],
      @["run", "g.json", "--max-budget-eur", "-0.1"],
      @["run", "g.json", "--max-budget-eur", "10.0"],
      @["run", "g.json", "--max-budget-eur", "nan"]
    ]
    for argv in badCases:
      let res = parseCliArgs(spec, argv)
      check(not res.ok)
      check(res.exitCode == 2)
      check(res.error.len > 0)

    # Least-privilege ControlPolicy rejection (P3)
    var restricted = defaultControlPolicy()
    restricted.allowedCommands = @["nodes", "motifs", "help"]
    restricted.allowWrite = false
    restricted.allowShell = false
    restricted.allowLiveLlm = false
    let rSpec = buildControlSpec(restricted)
    check(parseCliArgs(rSpec, @["demo"]).exitCode == 2)

    var noLivePolicy = defaultControlPolicy()
    noLivePolicy.allowWrite = false
    noLivePolicy.allowShell = false
    noLivePolicy.allowLiveLlm = false
    let nlSpec = buildControlSpec(noLivePolicy)
    check(parseCliArgs(nlSpec, @["run", "g.json", "--mode", "gemini"]).exitCode == 2)
    check(parseCliArgs(nlSpec, @["run", "g.json", "--allow-write"]).exitCode == 2)
    check(parseCliArgs(nlSpec, @["run", "g.json", "--allow-shell"]).exitCode == 2)

  test "M5-R2 #7: control.nim --help=true, --help=false, --help=bogus, --help <subcommand>, and --prompt=":
    let spec = buildControlSpec()
    let hRunEq = cliExecute(@["run", "--help=true"])
    check(hRunEq.exitCode == 0)
    check("Usage: orch run" in hRunEq.stdoutText)

    let hRunMissingFile = cliExecute(@["run", "nonexistent_graph_never_opened.json", "--help=true"])
    check(hRunMissingFile.exitCode == 0)
    check("Usage: orch run" in hRunMissingFile.stdoutText)

    let hRunShortEq = cliExecute(@["run", "-h=true"])
    check(hRunShortEq.exitCode == 0)
    check("Usage: orch run" in hRunShortEq.stdoutText)

    let hTopSub = parseCliArgs(spec, @["--help", "run"])
    check(hTopSub.ok)
    check(hTopSub.showHelp)
    check(hTopSub.helpTarget == "run")

    let hTopSubEq = parseCliArgs(spec, @["--help=true", "demo"])
    check(hTopSubEq.ok)
    check(hTopSubEq.showHelp)
    check(hTopSubEq.helpTarget == "demo")

    let hRunFalse = parseCliArgs(spec, @["run", "--help=false"])
    check(not hRunFalse.ok)
    check(hRunFalse.exitCode == 2)

    let hRunBogus = parseCliArgs(spec, @["run", "--help=bogus"])
    check(not hRunBogus.ok)
    check(hRunBogus.exitCode == 2)

    let hTopBogus = parseCliArgs(spec, @["--help", "bogus"])
    check(not hTopBogus.ok)
    check(hTopBogus.exitCode == 2)

    let pEmptyPrompt = parseCliArgs(spec, @["run", "g.json", "--prompt="])
    check(not pEmptyPrompt.ok)
    check(pEmptyPrompt.exitCode == 2)
