## Suite hors-ligne des adaptateurs nimagent sur doubles de test, sans nimagent (C12.1-C12.6, AC12.1-AC12.3, C5.4, C11.3, I9).
import std/[unittest, json, options, os, strutils, tables, locks, sequtils]
import core/[ids, types, state, runtime, accounting, events]
import channels/channels
import llm/[types as llmTypes, budget]
import tools/types as toolTypes
import roles/[loader, factories, accounting_bridge]
import motifs/motifs
import adapters/[nimagent_ports, nimagent_tool_provider, nimagent_llm_client]
when defined(nimgraphNimagent):
  import cli/cli

type
  Registry = ref object  # double du registre nimFactory : coût par tentative
    lock: Lock
    costEur: Table[string, float]
    executed: seq[string]
    cAsked: seq[string]

proc nReg(): Registry = (result = Registry(costEur: initTable[string, float]()); initLock(result.lock))
proc keyStr(k: LlmAttemptKey): string = k.runId & "/" & k.nodeId & "/" & k.branch & "/" & $k.attempt
proc regMicro(r: Registry): int64 =
  for _, c in r.costEur.pairs:
    let conv = eurToMicroUsd(c); doAssert conv.ok; result = result + conv.microUsd
proc den(k: NimagentDenialKind, sc, sub, rsn: string): Option[NimagentDenial] =
  result = some(NimagentDenial(kind: k, sourceCode: sc, subject: sub, reason: rsn))
proc mkSpec(n, d, c: string, ro: bool): ToolSpec =
  ToolSpec(name: n, description: d, category: c, inputSchema: %*{"type": "object"}, readOnly: ro)
proc mkLdg(): MemoryAccountingLedger = newMemoryAccountingLedger(some(50_000_000'i64))
const
  Am = "agent-model"
  Uu = "errNimagentUsageUnreported"
  Cu = "errNimagentConfirmationUnavailable"
  De = "doc_extract"
  Cd = "errNimagentConfirmationDenied"
let gRoles = (let c = loadRolesDir("roles"); doAssert c.ok; c.catalog.roles)
proc lc(s: string): JsonNode = %*{"promptTemplate": "{{prompt}}", "outputSlot": s}
proc mkG(id, p: string, ns: seq[NodeDef], es: seq[EdgeDef], ent = "start", s2 = "out"): GraphDef =
  GraphDef(schemaVersion: CurrentSchemaVersion, id: id, entryNode: NodeId(ent), maxSteps: 12,
    slots: @[SlotDecl(id: SlotId("prompt"), slotType: stString, defaultValue: %p), SlotDecl(id: SlotId(s2), slotType: stString)],
    channels: @[ChannelDef(id: ChannelId("ch"), semantics: csDirect)], nodes: ns, edges: es)
proc nd(id: string, c: NodeCategory, w = "", cfg = newJNull(), m = newJNull()): NodeDef =
  let fid = if c == ncLlm: FactoryLlm elif c == ncSubgraph: FactorySubgraph else: ""
  NodeDef(id: NodeId(id), category: c, factoryId: fid, roleId: (if c == ncLlm: "developer" else: ""),
    writes: (if w.len > 0: @[SlotId(w)] else: @[]), config: cfg, meta: m)
proc sNd(id = "start"): NodeDef = nd(id, ncStart)
proc eNn(id = "end"): NodeDef = nd(id, ncEnd)
proc gEd(f, t: string, k = mkData): EdgeDef =
  EdgeDef(id: EdgeId(f & t), fromNode: NodeId(f), toNode: NodeId(t), kind: k, channelId: ChannelId("ch"), isErrorEdge: (k == mkError))

proc mTP(reg: Registry): NimagentGatedToolPort =
  let sp = @[mkSpec("doc_search", "s", "doc", true), mkSpec(De, "e", "doc", false),
    mkSpec("web_fetch", "f", "web", true), mkSpec("web_search", "b", "web", true)]
  NimagentGatedToolPort(listTools: proc(): seq[ToolSpec] {.gcsafe.} = sp,
    hasTool: proc(n: string): bool {.gcsafe.} = (for s in sp: (if s.name == n: return true)); false,
    executionGate: proc(n: string, a: JsonNode, c: ConfirmationHook): NimagentToolOutcome {.gcsafe.} =
      if n == "web_search": raise newException(ValueError, "boom")
      if n == "web_fetch": return NimagentToolOutcome(denial: den(ndkMandate, "msOutOfScope", n, "no"))
      if n == De:
        acquire(reg.lock); reg.cAsked.add(n); release(reg.lock)
        if c.isNil: return NimagentToolOutcome(denial: den(ndkConfirmationUnavailable, "confirmation_required", n, "no host"))
        if not c(ConfirmationRequest(toolName: n, arguments: a, reason: "w")):
          return NimagentToolOutcome(denial: den(ndkConfirmationDenied, "user_denied", n, "denied"))
      acquire(reg.lock); reg.executed.add(n); release(reg.lock)
      NimagentToolOutcome(ok: true, output: %*{"hits": ["README.md"]}, meta: newJObject()))

proc mAP(reg: Registry): NimagentAgentPort =
  NimagentAgentPort(run: proc(req: NimagentRunRequest): NimagentRunOutcome {.gcsafe.} =
    let u = NimagentUsage(reported: true, inputTokens: 100, outputTokens: 50, costEur: some(0.015))
    if "BLOCK" in req.prompt: return NimagentRunOutcome(status: nrsBlocked, code: "inference_blocked", message: "refused")
    if "RAISE" in req.prompt: raise newException(ValueError, "exploded")
    if "TIMEOUT" in req.prompt: return NimagentRunOutcome(status: nrsFailed, outcomeUnknown: true, message: "timeout")
    if "NOUSAGE" in req.prompt: return NimagentRunOutcome(status: nrsCompleted, text: "ok")
    if "MANDATE" in req.prompt: return NimagentRunOutcome(status: nrsFailed, denial: den(ndkMandate, "msExpired", De, "exp"))
    if "CONFIRM" in req.prompt:
      if req.confirm.isNil or not req.confirm(ConfirmationRequest(toolName: De, arguments: %*{}, reason: "t")):
        return NimagentRunOutcome(status: nrsCompleted, denial: den(ndkConfirmationDenied, "user_denied", De, "denied"))
    let k = if req.attemptKey.isSome: keyStr(req.attemptKey.get()) else: "_nokey/" & $reg.costEur.len
    acquire(reg.lock); reg.costEur[k] = 0.015; release(reg.lock)
    NimagentRunOutcome(status: nrsCompleted, text: req.prompt, usage: u))

proc llmReq(p: string, nid = "n1", att = 0): LlmRequest =
  LlmRequest(model: Am, messages: @[LlmMessage(role: lrUser, content: p)],
    attemptKey: some(LlmAttemptKey(runId: "r12", nodeId: nid, branch: "main", attempt: att)))

proc mkTp(c: ConfirmationHook = nil): ToolProvider = newNimagentToolProvider(mTP(nReg()), c)
proc mkCl(a: NimagentAgentPort, p: Option[LlmAccountingPort] = none(LlmAccountingPort), m = Am): LlmClient =
  newNimagentLlmClient(NimagentLlmConfig(agent: a, model: m, accountingPort: p))
proc cr(): ChannelRouter {.gcsafe.} = newChannelRouter()
proc mkDeps(reg: Registry, c: ConfirmationHook, sp: Option[LlmAccountingPort] = none(LlmAccountingPort)): RoleRuntimeDeps =
  RoleRuntimeDeps(llmClient: mkCl(mAP(reg), sp), toolProvider: newNimagentToolProvider(mTP(reg), c),
    roles: gRoles, channelRouterFactory: cr)
proc mkE(id, f, t, k: string): JsonNode = %*{"id": id, "from": f, "to": t, "kind": k, "semantics": "csDirect"}
proc eC(f, t: string): JsonNode = mkE(f & t, f, t, "mkControl")
proc eD(f, t: string): JsonNode = mkE(f & t, f, t, "mkData")
proc nS(id = "start"): JsonNode = %*{"id": id, "category": "ncStart"}
proc nE(id = "end"): JsonNode = %*{"id": id, "category": "ncEnd"}
proc mLN(id, slot: string, m = %*{}): JsonNode =
  %*{"id": id, "category": "ncLlm", "roleId": "developer", "promptTemplate": "{{prompt}}", "outputSlot": slot, "meta": m}
proc runG(deps: RoleRuntimeDeps, g: GraphDef, rid = "", sink: Option[AccountingSink] = none(AccountingSink),
          ev: EventSink = noopEventSink(), est: proc(c: NodeContext): int64 {.gcsafe.} = nil): RunResult =
  runGraph(g, buildNodeRegistry(deps, g), RunConfig(runId: RunId(rid), channelRouter: some(cr()),
    accountingSink: sink, eventSink: ev, estimateMicroUsd: est))

proc codeLines(p: string): string =
  for l in readFile(p).splitLines():
    if not l.strip().startsWith("#"): result.add(l & "\n")
proc ec(r: ToolResult): string = r.meta["errorCode"].getStr()
proc ak(nid: string): AttemptId = toAttemptId(LlmAttemptKey(runId: "r12", nodeId: nid, branch: "main", attempt: 0))
let cT: ConfirmationHook = proc(r: ConfirmationRequest): bool {.gcsafe.} = true
let cF: ConfirmationHook = proc(r: ConfirmationRequest): bool {.gcsafe.} = false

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
    const Md = "errNimagentMandateDenied"
    proc mkSub(id, sid: string, g: JsonNode, om = "cl"): JsonNode =
      %*{"id": id, "category": "ncSubgraph", "writes": ["out"], "outputMap": {"out": om}, "subgraphId": sid, "graph": g}
    proc rcg(ws, tag: string, slots: JsonNode, nodes, edges: seq[JsonNode], extra: seq[string] = @[]): CliExecResult =
      let gp = ws / (tag & ".json")
      writeFile(gp, $ %*{"schemaVersion": "1.1", "id": "p_" & tag, "maxSteps": 16, "slots": slots, "nodes": nodes, "edges": edges})
      cliExecute(@["run", gp, "--roles", getCurrentDir() / "roles", "--workspace", ws, "--adapter", "nimagent", "--no-color"] & extra)

    test "C12.2/C12.3/C12.5: CLI subgraphs":
      let ws = getTempDir() / ("nim_sub_" & $getCurrentProcessId()); createDir(ws); defer: removeDir(ws)
      writeFile(ws / "in.txt", "sub-secret-ok")
      let reqC = %*{"requireConfirmation": true}; let mR = %*{"mandateRefusal": true}; let emp = %*{}
      proc runSub(tag: string, tm, lm: JsonNode, extra: seq[string] = @[]): CliExecResult =
        let sub = %*{"schemaVersion": "1.1", "id": "c_sub", "maxSteps": 12, "slots": {"prompt": "hi", "cl": "", "co": {}},
          "nodes": [nS("cs"), mLN("cllm", "cl", lm),
            %*{"id": "ctool", "category": "ncTool", "roleId": "developer", "toolName": "dev_file_read", "toolArgs": {"path": "in.txt"}, "outputSlot": "co", "meta": tm},
            nE("ce")], "edges": [eC("cs", "cllm"), eD("cllm", "ctool"), eD("ctool", "ce")]}
        rcg(ws, tag, %*{"prompt": "hi", "out": {}}, @[nS(), mkSub("sub_n", "c_sub", sub, "co"), nE()],
          @[eC("start", "sub_n"), eD("sub_n", "end")], extra)
      let rU = runSub("c", reqC, emp); check(rU.exitCode == 1 and Cu in $rU.traceJson)
      let rD = runSub("cd", reqC, emp, @["--host-confirm", "deny"]); check(rD.exitCode == 1 and Cd in $rD.traceJson)
      check(runSub("ca", reqC, emp, @["--host-confirm", "approve"]).exitCode == 0)
      let rTM = runSub("tm", mR, emp); check(rTM.exitCode == 1 and Md in $rTM.traceJson)
      check(Md in $runSub("lm", emp, mR).traceJson)

    test "C12.2/C12.5: --run-id '/' et sans rootRunId":
      let ws = getTempDir() / ("nim_slash_" & $getCurrentProcessId()); createDir(ws); defer: removeDir(ws)
      let mR = %*{"mandateRefusal": true}; let emp = %*{}; let sl = %*{"prompt": "hi", "out": ""}
      proc ch(cid, nid: string, lm: JsonNode): JsonNode =
        %*{"schemaVersion": "1.1", "id": cid, "maxSteps": 10, "slots": {"prompt": "hi", "cl": ""},
          "nodes": [nS("cs"), mLN(nid, "cl", lm), nE("ce")], "edges": [eC("cs", nid), eD(nid, "ce")]}
      proc runS(tag, rid: string, nodes: seq[JsonNode], a, b: string): CliExecResult =
        rcg(ws, tag, sl, nodes, @[eC("start", a), eD(a, b), eD(b, "end")], @["--run-id", rid])
      proc sibN(a, b: JsonNode): seq[JsonNode] = @[nS(), mkSub("sub_a", "ca", a), mkSub("sub_b", "cb", b), nE()]
      check(Md in $runS("sib", "org/run1", sibN(ch("ca", "llm2", emp), ch("cb", "llm2", mR)), "sub_a", "sub_b").traceJson)
      check(runS("sibok", "org/run1", sibN(ch("ca", "llm2", emp), ch("cb", "llm2", emp)), "sub_a", "sub_b").exitCode == 0)
      check(Md in $runS("topm", "team/run1", @[nS(), mkSub("sub_n", "cn", ch("cn", "llm1", emp)), mLN("llm1", "out", mR), nE()], "sub_n", "llm1").traceJson)
      check(Md in $runS("subm", "team/run1", @[nS(), mLN("llm1", "out", emp), mkSub("sub_n", "cn", ch("cn", "llm1", mR)), nE()], "llm1", "sub_n").traceJson)
      proc sgG(cid, nid: string, m: JsonNode): GraphDef =
        mkG(cid, "hi", @[sNd("cs"), nd(nid, ncLlm, "cl", lc("cl"), m), eNn("ce")],
          @[gEd("cs", nid, mkControl), gEd(nid, "ce")], ent = "cs", s2 = "cl")
      proc subNd(id, sid: string): NodeDef = nd(id, ncSubgraph, "out", %*{"subgraphId": sid, "outputMap": {"out": "cl"}})
      proc runP(p: GraphDef, subs: seq[tuple[id: string, graph: GraphDef]], rid: string): RunResult =
        let s = mkLdg().asSink(); let t = newBudgetTracker(1.0, port = some(toLlmAccountingPort(s))).tracker
        let cli = buildNimagentLlmClient(p, toLlmAccountingPort(s), t, "", "mock-model", extraSubgraphs = subs)
        runG(RoleRuntimeDeps(llmClient: cli, toolProvider: mkTp(cT), roles: gRoles,
          subgraphs: subs, channelRouterFactory: cr), p, rid, some(s))
      let pSib = mkG("p_sib", "hi", @[sNd(), subNd("sub_a", "ca"), subNd("sub_b", "cb"), eNn()],
        @[gEd("start", "sub_a", mkControl), gEd("sub_a", "sub_b"), gEd("sub_b", "end")])
      let rPS = runP(pSib, @[("ca", sgG("ca", "llm2", emp)), ("cb", sgG("cb", "llm2", mR))], "org/run1")
      check(rPS.status == rsFailed and rPS.error.get().code == Md)
      check(runP(pSib, @[("ca", sgG("ca", "llm2", emp)), ("cb", sgG("cb", "llm2", emp))], "org/run1").status == rsCompleted)
      let pTop = mkG("p_top", "hi", @[sNd(), subNd("sub_n", "cn"), nd("llm1", ncLlm, "out", lc("out"), mR), eNn()],
        @[gEd("start", "sub_n", mkControl), gEd("sub_n", "llm1"), gEd("llm1", "end")])
      let rPT = runP(pTop, @[("cn", sgG("cn", "llm1", emp))], "team/run1")
      check(rPT.status == rsFailed and rPT.error.get().code == Md)
