## Suite hors-ligne des sous-graphes CLI nimagent sous -d:nimgraphNimagent (C12.2, C12.3, C12.5).
when defined(nimgraphNimagent):
  import std/[unittest, json, options, os, strutils]
  import core/[types, runtime, accounting]
  import llm/budget
  import roles/[factories, accounting_bridge]
  import cli/cli
  import nimagent_test_support

  const Md = "errNimagentMandateDenied"

  proc mkSub(id, sid: string, g: JsonNode, om = "cl"): JsonNode =
    %*{"id": id, "category": "ncSubgraph", "writes": ["out"], "outputMap": {"out": om}, "subgraphId": sid, "graph": g}

  proc rcg(ws, tag: string, slots: JsonNode, nodes, edges: seq[JsonNode], extra: seq[string] = @[]): CliExecResult =
    let gp = ws / (tag & ".json")
    writeFile(gp, $ %*{"schemaVersion": "1.1", "id": "p_" & tag, "maxSteps": 16, "slots": slots, "nodes": nodes, "edges": edges})
    cliExecute(@["run", gp, "--roles", getCurrentDir() / "roles", "--workspace", ws, "--adapter", "nimagent", "--no-color"] & extra)

  proc runNimagentCliSuite*() =
    suite "C12 nimagent CLI subgraphs (AC12.1-AC12.3)":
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
