## Suite hors-ligne des adaptateurs nimagent sur doubles de test, sans nimagent (C12.1-C12.6, AC12.1-AC12.3, C5.4, C11.3, I9).
import std/[unittest, json, options, os, strutils, tables, sequtils]
import core/[ids, types, state, runtime, accounting, events]
import llm/types as llmTypes
import tools/types as toolTypes
import roles/accounting_bridge
import motifs/motifs
import adapters/[nimagent_ports, nimagent_tool_provider, nimagent_llm_client]
import nimagent_test_support
when defined(nimgraphNimagent):
  import nimagent_adapters_cli_suite

suite "C12 nimagent (AC12.1-AC12.3)":
  test "C12.2/C12.6/C11.3/D7: audit statique":
    for f in ["nimagent_ports", "nimagent_tool_provider", "nimagent_llm_client"]:
      let p = "src/adapters/" & f & ".nim"; check(getFileSize(p) <= 20480)
      let code = codeLines(p)
      for pat in ["of RootObj", "of CatchableError", "of Exception", "callTool(", "invokeToolRaw", "import nimagent",
                  "core/", "threadpool", "httpclient", "std/random", "std/times"]:
        check(not code.contains(pat))
    check(not readFile("nimgraph.nimble").toLowerAscii().contains("nimagent"))
    let port = mTP(nReg())
    check(not compiles(port.callTool) and not compiles(port.invokeToolRaw))

  test "C12.1/C12.5: ToolProvider refus":
    let tp = mkTp(cT)
    check(tp.listTools().len == 4 and tp.hasTool("doc_search") and not tp.hasTool("rm"))
    let ok = tp.run("doc_search", %*{"q": "x"}); check(ok.ok and ok.output["hits"].len == 1)
    check(ec(tp.run("rm", %*{})) == "errNimagentUnknownTool" and ec(tp.run("doc_search", newJArray())) == "errNimagentInvalidArguments")
    check(ec(tp.run(" doc_search", %*{})) == "errNimagentInvalidToolName")
    let mand = tp.run("web_fetch", %*{})
    check(not mand.ok and ec(mand) == "errNimagentMandateDenied" and mand.meta["denial"]["sourceCode"].getStr() == "msOutOfScope" and mand.meta["denial"]["denied"].getBool())
    check(ec(tp.run("web_search", %*{})) == "errNimagentPortException")
    var raised = false
    try: tp.registerTool(ToolSpec(name: "x"), proc(a: JsonNode): ToolResult {.gcsafe.} = toolOk())
    except ValueError: raised = true
    check(raised)
    let empty = newNimagentToolProvider(NimagentGatedToolPort())
    check(ec(empty.run("doc_search", %*{})) == "errNimagentNoGatedPort" and empty.listTools().len == 0 and not empty.hasTool("doc_search"))
    let incons = newNimagentToolProvider(NimagentGatedToolPort(
      hasTool: proc(n: string): bool {.gcsafe.} = true,
      executionGate: proc(n: string, a: JsonNode, c: ConfirmationHook): NimagentToolOutcome {.gcsafe.} =
        NimagentToolOutcome(ok: true, denial: some(NimagentDenial(kind: ndkSecurity, reason: "x")))))
    check(ec(incons.run("t", %*{})) == "errNimagentInconsistentOutcome")

  test "C12.3/AC12.1: confirmation hôte":
    let reg = nReg(); var asked = 0
    let approve = proc(r: ConfirmationRequest): bool {.gcsafe.} = ({.cast(gcsafe).}: inc asked); true
    check(newNimagentToolProvider(mTP(reg), approve).run(De, %*{"p": "a"}).ok and asked == 1 and reg.executed == @[De])
    check(ec(mkTp(cF).run(De, %*{})) == Cd)
    check(ec(mkTp().run(De, %*{})) == Cu)
    let tpX = mkTp(proc(r: ConfirmationRequest): bool {.gcsafe.} = raise newException(ValueError, "host crashed"))
    check(ec(tpX.run(De, %*{})) == Cd)

  test "AC12.1/AC12.2: toolLoop":
    let args = %*{"query": "nimgraph", "limit": 2}
    let regA = nReg()
    let resA = runG(mkDeps(regA, cT), buildToolLoopMotif("audit", toolName = De, toolArgs = args))
    check(resA.status == rsCompleted and regA.executed == @[De] and resA.finalState.getSlot(SlotId("tool_result")).get()["ok"].getBool())
    let regD = nReg()
    let resD = runG(mkDeps(regD, cF), buildToolLoopMotif("audit", toolName = De, toolArgs = args))
    check(resD.status == rsFailed and resD.error.get().code == "errToolFailed" and
      resD.error.get().meta["meta"]["errorCode"].getStr() == Cd and regD.executed.len == 0 and regD.cAsked == @[De])
    let regM = nReg(); var gM = buildToolLoopMotif("audit", toolName = "web_fetch", toolArgs = args)
    gM.nodes.add(NodeDef(id: NodeId("err_end"), category: ncEnd))
    gM.edges.add(EdgeDef(id: EdgeId("e_err"), fromNode: NodeId("tool_exec"), toNode: NodeId("err_end"), kind: mkError, channelId: ChannelId("ch_direct"), isErrorEdge: true))
    let resM = runG(mkDeps(regM, nil), gM)
    check(resM.status == rsCompleted)
    var sawMand = false
    for ev in resM.trace.infoEvents:
      if ev.kind == "error" and ev.meta["code"].getStr() == "errToolFailed" and ev.meta["meta"]["meta"]["errorCode"].getStr() == "errNimagentMandateDenied": sawMand = true
    check(sawMand and regM.executed.len == 0)

  test "C12.5/C5.4: LlmClient refus":
    let reg = nReg(); let lg = mkLdg()
    let cl = mkCl(mAP(reg), some(toLlmAccountingPort(lg.asSink())))
    check(cl.kind == lpOpenAiCompat and cl.generate(llmReq("BLOCK me", "nb")).error.get().code == "errNimagentBlocked")
    check(lg.getRecord(ak("nb")).get().status == asReleased)
    let mand = cl.generate(llmReq("MANDATE", "nm"))
    check(not mand.ok and mand.error.get().code == "errNimagentMandateDenied" and
      mand.error.get().meta["nimagent"]["denial"]["sourceCode"].getStr() == "msExpired" and llmErrorToRuntimeError(mand.error.get()).kind == ekContract)
    check(cl.generate(llmReq("CONFIRM please", "nc")).error.get().code == Cd)
    check(cl.generate(llmReq("  ", "ne")).error.get().code == "errNimagentEmptyPrompt")
    check(newNimagentLlmClient(NimagentLlmConfig()).generate(llmReq("x")).error.get().code == "errNimagentNoAgent")

  test "C5.2/C5.4/AC5.2: issue inconnue":
    let lg = mkLdg(); let cl = mkCl(mAP(nReg()), some(toLlmAccountingPort(lg.asSink())))
    for (tag, code) in [("TIMEOUT", "errNimagentOutcomeUnknown"), ("NOUSAGE", Uu), ("RAISE", "errNimagentAgentException")]:
      let nid = "n_" & tag; let r = cl.generate(llmReq(tag, nid))
      check(not r.ok and r.error.get().code == code)
      let rec = lg.getRecord(ak(nid)).get(); check(rec.status == asUnknown and rec.settledMicroUsd.isNone)
    let gU = mkG("g_nousage_unk", "NOUSAGE",
      @[sNd(), nd("llm1", ncLlm, "ans", lc("ans")), eNn(), eNn("err_end")],
      @[gEd("start", "llm1", mkControl), gEd("llm1", "end"), gEd("llm1", "err_end", mkError)], s2 = "ans")
    let s2 = mkLdg().asSink(); let d2 = mkDeps(nReg(), cT); var se = new(seq[StreamEvent])
    let rU0 = runG(d2, gU, "r_nu", some(s2), newMemoryEventSink(se), makeRoleEstimateMicroUsd(d2.roles, Am))
    check(rU0.status == rsCompleted and rU0.lastCheckpoint.isSome and rU0.lastCheckpoint.get().unknownEffects.len == 1)
    check(s2.snapshot().unknownCount == 1 and s2.snapshot().unknownHeldMicroUsd > 0'i64)
    check(se[].anyIt(it.kind == sekError and it.payload{"code"}.getStr() == Uu and
      it.payload{"meta"}{"status"}.getStr() == "unknown"))

  test "C5.5: retries désactivés et stream":
    var calls = 0
    let flaky = NimagentAgentPort(run: proc(req: NimagentRunRequest): NimagentRunOutcome {.gcsafe.} =
      ({.cast(gcsafe).}: inc calls); NimagentRunOutcome(status: nrsFailed, message: "transient"))
    check(not mkCl(flaky, m = "m").generate(llmReq("go")).ok and calls == 1)
    var chunks: seq[string] = @[]
    let sr = mkCl(mAP(nReg()), m = "m").generateStream(llmReq("stream me"), proc(c: string) {.gcsafe.} = {.cast(gcsafe).}: chunks.add(c))
    check(sr.ok and chunks == @["stream me"] and sr.response.usage.totalTokens == 150)

  test "C12.4/AC12.3/AC5.4: coût identique":
    let reg = nReg(); let lg = mkLdg(); let sink = lg.asSink(); let deps = mkDeps(reg, cT)
    let g = buildToolLoopMotif("audit", toolName = "doc_search", toolArgs = %*{"query": "nimgraph"})
    let res = runG(deps, g, "r_acct", some(sink), est = makeRoleEstimateMicroUsd(deps.roles, Am))
    check(res.status == rsCompleted)
    let snap = sink.snapshot()
    check(snap.settledCount == reg.costEur.len and reg.costEur.len >= 2 and snap.spentMicroUsd == regMicro(reg) and snap.spentMicroUsd > 0 and snap.unknownCount == 0)
    for rec in lg.allRecords(): check(rec.settledMicroUsd.isSome)
    check(mkCl(mAP(reg), some(toLlmAccountingPort(sink))).generate(llmReq("direct", "n_direct")).ok)
    check(sink.snapshot().spentMicroUsd == regMicro(reg))

when defined(nimgraphNimagent):
  runNimagentCliSuite()
