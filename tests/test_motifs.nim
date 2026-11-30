## Suite de tests hors-ligne des huit motifs composables (T1, T2, T6, T8, T11, R1, R2, R12, R15, R28, R31, R34, R35, SPEC 10).
import std/[unittest, json, options, os, strutils]
import core/[ids, types, validate, runtime]
import channels/channels
import llm/mock
import tools/provider
import roles/[loader, factories]
import motifs/motifs

proc makeTempWorkspace(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_motifs_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  writeFile(base / "README.md", "# nimgraph test doc\n\nnimgraph motif verification.\n")
  result = base

proc makeOfflineDeps(ws: string): RoleRuntimeDeps =
  let catRes = loadRolesDir("roles")
  doAssert catRes.ok
  result = RoleRuntimeDeps(
    llmClient: newEchoMockClient("mock-model"),
    toolProvider: defaultToolProvider(ws),
    roles: catRes.catalog.roles,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
  )

suite "Motifs (T1, T2, T6, T8, T11, SPEC 10)":
  test "T1/D7/R2: static audit of src/motifs/motifs.nim for zero inheritance and zero forbidden imports":
    const motifFiles = [
      staticRead("../src/motifs/motifs.nim"),
      staticRead("../src/motifs/motifs_types.nim"),
      staticRead("../src/motifs/motifs_linear.nim"),
      staticRead("../src/motifs/motifs_loops.nim"),
      staticRead("../src/motifs/motifs_multi.nim"),
      staticRead("../src/motifs/motifs_debate_arb.nim"),
      staticRead("../src/motifs/contracts.nim")
    ]
    for motifSrc in motifFiles:
      for pat in ["of RootObj", "of CatchableError", "of Exception"]:
        check(not motifSrc.contains(pat))
      for line in motifSrc.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in [
            "os", "times", "random", "httpclient", "envvars",
            "threadpool", "llm", "tools", "store", "cli"
          ]:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))
            check(not trimmed.contains("," & modName))
            check(not trimmed.contains("[" & modName))

  test "SPEC 10: listMotifs, parseMotifKind, buildMotif and V1-V8 validation across all 8 motifs":
    let infos = listMotifs()
    check(infos.len == 8)
    let expectedNames = @[
      "sequential", "router", "fanOutFanIn", "critiqueLoop",
      "toolLoop", "supervisor", "concurrentPanel", "debate"
    ]
    var gotNames: seq[string] = @[]
    for info in infos:
      gotNames.add(info.name)
      check(parseMotifKind(info.name) == some(info.kind))
      let built = buildMotif(info.name, "test prompt")
      check(built.ok)
      let vRes = validateGraph(built.graph)
      check(vRes.ok)
      check(vRes.hasCycles == info.hasCycles)
    check(gotNames == expectedNames)

    let bad = buildMotif("nonexistent_motif")
    check(not bad.ok)
    check(bad.error.get().kind == ekValidation)
    check(bad.error.get().code == "errUnknownMotif")

  test "T8/T11/R28/R35: all 8 motifs execute, match sequential vs concurrent bit-for-bit, and replay":
    let ws = makeTempWorkspace("all8")
    defer: removeDir(ws)
    let deps = makeOfflineDeps(ws)

    for info in listMotifs():
      let g = buildMotif(info.kind, "audit nimgraph")
      let reg = buildNodeRegistry(deps, g)
      let seqRes = runGraph(g, reg, RunConfig(
        runId: RunId("motif-" & info.name),
        executor: sequentialExecutor(),
        channelRouter: some(newChannelRouter())
      ))
      let concRes = runGraph(g, reg, RunConfig(
        runId: RunId("motif-" & info.name),
        executor: concurrentExecutor(4),
        channelRouter: some(newChannelRouter())
      ))
      check(seqRes.status == rsCompleted)
      check(concRes.status == rsCompleted)
      check(toCanonicalJsonString(traceToJson(seqRes.trace)) == toCanonicalJsonString(traceToJson(concRes.trace)))

      let rep = replayTrace(seqRes.trace, g.slots)
      check(rep.ok)

      case info.kind
      of mkSequential:
        check(seqRes.finalState.getSlot(SlotId("slot_c")).isSome)
        check("Analyze: audit nimgraph" in seqRes.finalState.getSlot(SlotId("slot_c")).get().getStr())
      of mkRouter:
        check(seqRes.finalState.getSlot(SlotId("chosen")).get().getStr() == "Alpha branch: audit nimgraph")
      of mkFanOutFanIn:
        let merged = parseJson(seqRes.finalState.getSlot(SlotId("merged_branches")).get().getStr())
        check(merged.hasKey("branch_a") and merged.hasKey("branch_b") and merged.hasKey("branch_c"))
      of mkCritiqueLoop:
        check(seqRes.finalState.getSlot(SlotId("iteration")).get().getInt() == 2)
        check(seqRes.finalState.getSlot(SlotId("approved")).get().getBool() == true)
        check(seqRes.finalState.getSlot(SlotId("critique")).isSome)
      of mkToolLoop:
        let toolOut = seqRes.finalState.getSlot(SlotId("tool_result")).get()
        check(toolOut["ok"].getBool() == true)
        check(seqRes.finalState.getSlot(SlotId("tool_iteration")).get().getInt() == 1)
        check(seqRes.finalState.getSlot(SlotId("tool_done")).get().getBool() == true)
        check(seqRes.finalState.getSlot(SlotId("answer")).isSome)
      of mkSupervisor:
        check(seqRes.finalState.getSlot(SlotId("final_decision")).isSome)
        let reports = parseJson(seqRes.finalState.getSlot(SlotId("worker_reports")).get().getStr())
        check(reports.hasKey("arch_report") and reports.hasKey("dev_report"))
      of mkConcurrentPanel:
        let merged = parseJson(seqRes.finalState.getSlot(SlotId("panel_merged")).get().getStr())
        check(merged.hasKey("panel_arch") and merged.hasKey("panel_rev") and merged.hasKey("panel_sql"))
        var panelIids: seq[string] = @[]
        for ev in seqRes.trace.infoEvents:
          if ev.kind == "utterance" and not ($ev.interlocutorId in panelIids):
            panelIids.add($ev.interlocutorId)
        check(panelIids == @["architect", "reviewer", "sql_auditor"])
      of mkDebate:
        check(seqRes.finalState.getSlot(SlotId("round")).get().getInt() == 2)
        check(seqRes.finalState.getSlot(SlotId("debate_done")).get().getBool() == true)
        check(seqRes.finalState.getSlot(SlotId("consensus")).isSome)
        var uttCount = 0
        var iids: seq[string] = @[]
        for ev in seqRes.trace.infoEvents:
          if ev.kind == "utterance":
            uttCount = uttCount + 1
            if not ($ev.interlocutorId in iids):
              iids.add($ev.interlocutorId)
        check(uttCount == 5)
        check("architect" in iids and "reviewer" in iids and "moderator" in iids)

  test "Parameterized motif variants & fail-closed paths (router, critiqueLoop timeout, toolLoop error)":
    let ws = makeTempWorkspace("fail_closed")
    defer: removeDir(ws)
    let deps = makeOfflineDeps(ws)

    # Router beta branch & unmatched fail-closed
    let rBeta = buildRouterMotif("check beta", routeChoice = "beta")
    let betaRes = runGraph(rBeta, buildNodeRegistry(deps, rBeta), RunConfig(channelRouter: some(newChannelRouter())))
    check(betaRes.status == rsCompleted)
    check(betaRes.finalState.getSlot(SlotId("chosen")).get().getStr() == "Beta branch: check beta")

    let rBad = buildRouterMotif("check gamma", routeChoice = "gamma")
    let badRes = runGraph(rBad, buildNodeRegistry(deps, rBad), RunConfig(channelRouter: some(newChannelRouter())))
    check(badRes.status == rsFailed)
    check(badRes.error.get().code == "errNoMatchingRoute")

    # CritiqueLoop 3 iterations vs tiny maxSteps timeout
    let cl3 = buildCritiqueLoopMotif("refine", maxIterations = 3, maxSteps = 24)
    let cl3Res = runGraph(cl3, buildNodeRegistry(deps, cl3), RunConfig(channelRouter: some(newChannelRouter())))
    check(cl3Res.status == rsCompleted)
    check(cl3Res.finalState.getSlot(SlotId("iteration")).get().getInt() == 3)

    let clTimeout = buildCritiqueLoopMotif("refine", maxIterations = 3, maxSteps = 4)
    let toRes = runGraph(clTimeout, buildNodeRegistry(deps, clTimeout), RunConfig(channelRouter: some(newChannelRouter())))
    check(toRes.status == rsFailed)
    check(toRes.error.get().kind == ekTimeout)
    check(toRes.error.get().code == "errMaxStepsExceeded")

    # ToolLoop with failing tool fails closed (D6) and routes on mkError if wired
    var failTl = buildToolLoopMotif("fail test", toolName = "web_search", toolArgs = %*{"query": "nim", "limit": 2})
    let failRes = runGraph(failTl, buildNodeRegistry(deps, failTl), RunConfig(channelRouter: some(newChannelRouter())))
    check(failRes.status == rsFailed)
    check(failRes.error.get().kind == ekNode)
    check(failRes.error.get().code == "errToolFailed")

    failTl.nodes.add(NodeDef(id: NodeId("err_end"), category: ncEnd))
    failTl.edges.add(EdgeDef(
      id: EdgeId("e_err"),
      fromNode: NodeId("tool_exec"),
      toNode: NodeId("err_end"),
      kind: mkError,
      channelId: ChannelId("ch_direct"),
      isErrorEdge: true
    ))
    let errRoutedRes = runGraph(failTl, buildNodeRegistry(deps, failTl), RunConfig(channelRouter: some(newChannelRouter())))
    check(errRoutedRes.status == rsCompleted)
    var sawToolErr = false
    for ev in errRoutedRes.trace.infoEvents:
      if ev.kind == "error" and ev.meta["code"].getStr() == "errToolFailed":
        sawToolErr = true
    check(sawToolErr)
