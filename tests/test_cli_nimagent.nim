## Suite CLI dédiée au câblage optionnel nimagent sous -d:nimgraphNimagent (C12.1-C12.6, AC12.1-AC12.3, SI-18, C11.3, I9).
import std/[unittest, json, os, strutils]
import cli/cli
when defined(nimgraphNimagent):
  import cli_test_support

proc assertNoLeakedException(res: CliExecResult) =
  let combined = (res.stdoutText & "\n" & res.stderrText).toLowerAscii()
  for pat in ["unhandled exception", "traceback (most recent", "sigsegv", "defect"]:
    check(not combined.contains(pat))

when defined(nimgraphNimagent):
  proc ndStart(id = "start"): JsonNode =
    %*{"id": id, "category": "ncStart"}

  proc ndEnd(id = "end"): JsonNode =
    %*{"id": id, "category": "ncEnd"}

  proc ndLlm(id, slot: string, metaNode: JsonNode = %*{}): JsonNode =
    %*{
      "id": id,
      "category": "ncLlm",
      "roleId": "developer",
      "interlocutorId": "developer",
      "promptTemplate": "Process {{prompt}}",
      "outputSlot": slot,
      "meta": metaNode
    }

  proc ndTool(id, tName: string, tArgs: JsonNode, slot: string, metaNode: JsonNode = %*{}): JsonNode =
    %*{
      "id": id,
      "category": "ncTool",
      "roleId": "developer",
      "interlocutorId": "developer",
      "toolName": tName,
      "toolArgs": tArgs,
      "outputSlot": slot,
      "meta": metaNode
    }

  proc ed(f, t: string, k = "mkData"): JsonNode =
    %*{"id": f & "_" & t & "_" & k, "from": f, "to": t, "kind": k, "semantics": "csDirect"}

  proc ndSub(id, outSlot, mapKey, subId: string, subGraph: JsonNode): JsonNode =
    %*{
      "id": id,
      "category": "ncSubgraph",
      "writes": [outSlot],
      "outputMap": {outSlot: mapKey},
      "subgraphId": subId,
      "graph": subGraph
    }

  proc writeGraphJson(path, gid: string, slots, nodes, edges: JsonNode) =
    writeFile(path, $ %*{
      "schemaVersion": "1.1",
      "id": gid,
      "maxSteps": 24,
      "slots": slots,
      "nodes": nodes,
      "edges": edges
    })

  proc checkNdjsonStreamValid(ndjsonPath: string) =
    let raw = readFile(ndjsonPath).strip()
    check(raw.len > 0)
    var prevSeq = 0'i64
    for line in raw.splitLines():
      if line.strip().len == 0:
        continue
      let ev = parseJson(line)
      check(ev["schemaVersion"].getStr() == "1.1")
      let curSeq = ev["seq"].getBiggestInt()
      check(curSeq > prevSeq)
      prevSeq = curSeq

suite "CLI Nimagent Wiring (C12.1-C12.6, AC12.1-AC12.3, SI-18)":
  test "C11.3/C12.6: static size audit and closed nodes command":
    for rel in [
      "src/cli/nimagent_cli.nim",
      "src/cli/control_spec.nim",
      "src/cli/runner.nim",
      "src/cli/commands_cli.nim",
      "src/cli/cli.nim"
    ]:
      check(getFileSize(rel) <= 20480)
      let src = readFile(rel)
      for pat in ["of RootObj", "of CatchableError", "of Exception", "threadpool", "import nimagent"]:
        check(not src.contains(pat))

    let nodesRes = cliExecute(@["nodes", "--json"])
    check(nodesRes.exitCode == 0)
    assertNoLeakedException(nodesRes)
    let nodesDoc = parseJson(nodesRes.stdoutText)
    check(nodesDoc["nodeCategories"].len == 8)
    check(nodesDoc["tools"].len == 17)

  when not defined(nimgraphNimagent):
    test "C12.6/P3: default build omits adapter flags and rejects --adapter fail-closed":
      check(not isNimagentAdapterActive("nimagent"))
      check(not isNimagentAdapterActive("mock"))
      check(not isNimagentAdapterActive("none"))

      let helpRun = cliExecute(@["run", "--help"])
      check(helpRun.exitCode == 0)
      check("--adapter" notin helpRun.stdoutText)
      check("nimagent" notin helpRun.stdoutText.toLowerAscii())

      let helpRes = cliExecute(@["resume", "--help"])
      check(helpRes.exitCode == 0)
      check("--adapter" notin helpRes.stdoutText)
      check("nimagent" notin helpRes.stdoutText.toLowerAscii())

      for argv in @[
        @["run", "g.json", "--adapter", "nimagent"],
        @["run", "g.json", "--adapter=mock"],
        @["resume", "cp.json", "--graph", "g.json", "--adapter", "nimagent"]
      ]:
        let r = cliExecute(argv)
        check(r.exitCode == 2)
        check("--adapter" in r.stderrText)
        assertNoLeakedException(r)

  when defined(nimgraphNimagent):
    test "C12.1/C12.6: adapter flags exposed in help and invalid value fails closed with exit 2":
      check(isNimagentAdapterActive("nimagent"))
      check(isNimagentAdapterActive("mock"))
      check(not isNimagentAdapterActive("none"))

      for sub in ["run", "resume"]:
        let h = cliExecute(@[sub, "--help"])
        check(h.exitCode == 0)
        check("--adapter" in h.stdoutText)
        check("--host-confirm" in h.stdoutText)
        assertNoLeakedException(h)

      let badAdp = cliExecute(@["run", "g.json", "--adapter", "unknown_backend"])
      check(badAdp.exitCode == 2)
      assertNoLeakedException(badAdp)

    test "C12.1/C12.4/C6/R28: sequential run, NDJSON, inspect, replay, and secret redaction":
      let ws = makeTempWs("nimagent_seq")
      defer: removeDir(ws)
      let sentinel = "DUMMY_CLI_NIMAGENT_SECRET_987654"
      writeFile(ws / ".keys", "geminiKey: " & sentinel & "\n")
      writeFile(ws / "in.txt", "safe_payload_" & sentinel)

      let gp = ws / "seq.json"
      let tp = ws / "seq.trace.json"
      let cp = ws / "seq.ckpt.json"
      let ep = ws / "seq.events.ndjson"
      writeGraphJson(
        gp,
        "cli_nimagent_seq",
        %*{"prompt": "hi", "tool_out": {}, "ans": ""},
        %*[
          ndStart(),
          ndTool("rd", "dev_file_read", %*{"path": "in.txt"}, "tool_out"),
          ndLlm("llm", "ans"),
          ndEnd()
        ],
        %*[ed("start", "rd", "mkControl"), ed("rd", "llm"), ed("llm", "end")]
      )

      let runRes = cliExecute(@[
        "run", gp, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--prompt", "Audit " & sentinel,
        "--trace", tp, "--checkpoint", cp, "--event-sink", ep, "--no-color"
      ])
      check(runRes.exitCode == 0)
      assertNoLeakedException(runRes)
      check(runRes.traceJson["schemaVersion"].getStr() == "1.1")
      check(runRes.traceJson["status"].getStr() == "ok")
      check(runRes.traceJson["usage"]["requestCount"].getInt() >= 1)
      check(runRes.traceJson["usage"]["spentMicroUsd"].getBiggestInt() > 0'i64)
      checkNdjsonStreamValid(ep)

      for txt in [runRes.stdoutText, runRes.stderrText, readFile(tp), readFile(cp), readFile(ep)]:
        check(sentinel notin txt)

      let insTrace = cliExecute(@["inspect", tp, "--json"])
      check(insTrace.exitCode == 0)
      check("TraceFile" in insTrace.stdoutText)
      let insEv = cliExecute(@["inspect", ep, "--json"])
      check(insEv.exitCode == 0)
      check("EventStream" in insEv.stdoutText)
      let repRes = cliExecute(@["replay", tp, "--no-color"])
      check(repRes.exitCode == 0)
      check(repRes.stdoutText == runRes.stdoutText)

    test "AC12.1/C12.3: --host-confirm unavailable, deny, and approve on ncTool and ncLlm":
      let ws = makeTempWs("nimagent_confirm")
      defer: removeDir(ws)
      let gpTool = ws / "tool_confirm.json"
      writeGraphJson(
        gpTool,
        "cli_tool_confirm",
        %*{"prompt": "hi", "tool_out": {}},
        %*[
          ndStart(),
          ndTool("wr", "dev_file_write", %*{"path": "side_effect.txt", "content": "written"},
            "tool_out", %*{"requireConfirmation": true}),
          ndEnd()
        ],
        %*[ed("start", "wr", "mkControl"), ed("wr", "end")]
      )

      let rUnavail = cliExecute(@[
        "run", gpTool, "--roles", "roles", "--workspace", ws, "--adapter", "nimagent", "--no-color"
      ])
      check(rUnavail.exitCode == 1)
      assertNoLeakedException(rUnavail)
      check("errNimagentConfirmationUnavailable" in $rUnavail.traceJson)
      check(not fileExists(ws / "side_effect.txt"))

      let rDeny = cliExecute(@[
        "run", gpTool, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--host-confirm", "deny", "--no-color"
      ])
      check(rDeny.exitCode == 1)
      assertNoLeakedException(rDeny)
      check("errNimagentConfirmationDenied" in $rDeny.traceJson)
      check(not fileExists(ws / "side_effect.txt"))

      let rApprove = cliExecute(@[
        "run", gpTool, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--host-confirm", "approve", "--no-color"
      ])
      check(rApprove.exitCode == 0)
      assertNoLeakedException(rApprove)
      check(fileExists(ws / "side_effect.txt"))

      let gpLlm = ws / "llm_confirm.json"
      writeGraphJson(
        gpLlm,
        "cli_llm_confirm",
        %*{"prompt": "hi", "ans": ""},
        %*[ndStart(), ndLlm("llm_c", "ans", %*{"requireConfirmation": true}), ndEnd()],
        %*[ed("start", "llm_c", "mkControl"), ed("llm_c", "end")]
      )
      let lDeny = cliExecute(@[
        "run", gpLlm, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--host-confirm", "deny", "--no-color"
      ])
      check(lDeny.exitCode == 1)
      check("errNimagentConfirmationDenied" in $lDeny.traceJson)
      let lApprove = cliExecute(@[
        "run", gpLlm, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--host-confirm", "approve", "--no-color"
      ])
      check(lApprove.exitCode == 0)

    test "AC12.2/C12.4/C12.5/I9: mandate refusal, ekBudget ceiling, and timeout unknown":
      let ws = makeTempWs("nimagent_neg")
      defer: removeDir(ws)

      let gpMand = ws / "mandate_routed.json"
      let epMand = ws / "mandate.events.ndjson"
      writeGraphJson(
        gpMand,
        "cli_mandate_routed",
        %*{"prompt": "hi", "ans": ""},
        %*[ndStart(), ndLlm("llm_m", "ans", %*{"mandateRefusal": true}), ndEnd()],
        %*[ed("start", "llm_m", "mkControl"), ed("llm_m", "end"), ed("llm_m", "end", "mkError")]
      )
      let rMand = cliExecute(@[
        "run", gpMand, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--events", epMand, "--no-color"
      ])
      check(rMand.exitCode == 0)
      assertNoLeakedException(rMand)
      check("errNimagentMandateDenied" in $rMand.traceJson)
      check("errNimagentMandateDenied" in readFile(epMand))

      let gpSeq = ws / "seq_budget.json"
      let epBud = ws / "budget.events.ndjson"
      writeGraphJson(
        gpSeq,
        "cli_budget_test",
        %*{"prompt": "hi", "ans": ""},
        %*[ndStart(), ndLlm("llm_b", "ans"), ndEnd()],
        %*[ed("start", "llm_b", "mkControl"), ed("llm_b", "end")]
      )
      let rZero = cliExecute(@[
        "run", gpSeq, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--max-budget-eur", "0.0", "--no-color"
      ])
      check(rZero.exitCode == 1)
      assertNoLeakedException(rZero)
      check("budget" in rZero.stderrText.toLowerAscii())

      let rCap = cliExecute(@[
        "run", gpSeq, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--max-budget-eur", "0.000001", "--events", epBud, "--no-color"
      ])
      check(rCap.exitCode == 1)
      assertNoLeakedException(rCap)
      check(rCap.traceJson["error"]["kind"].getStr() == "budget")
      check("budget" in readFile(epBud).toLowerAscii())

      let gpTo = ws / "timeout.json"
      writeGraphJson(
        gpTo,
        "cli_timeout_test",
        %*{"prompt": "hi", "ans": ""},
        %*[ndStart(), ndLlm("llm_t", "ans", %*{"simulateAdapterFault": "timeout_after_send"}), ndEnd()],
        %*[ed("start", "llm_t", "mkControl"), ed("llm_t", "end")]
      )
      let rTo = cliExecute(@[
        "run", gpTo, "--roles", "roles", "--workspace", ws, "--adapter", "nimagent", "--no-color"
      ])
      check(rTo.exitCode == 1)
      assertNoLeakedException(rTo)
      check("errNimagentOutcomeUnknown" in $rTo.traceJson)
      check(rTo.traceJson["usage"]["unknownHeldMicroUsd"].getBiggestInt() > 0'i64)

    test "C8/C12.2/C12.3/C4: nested subgraphs and resume under --adapter nimagent":
      let ws = makeTempWs("nimagent_nested")
      defer: removeDir(ws)
      writeFile(ws / "leaf.txt", "nested-leaf-ok")

      proc mkNestedGraph(innerToolMeta: JsonNode): JsonNode =
        let innerSub = %*{
          "schemaVersion": "1.1",
          "id": "inner_sub",
          "maxSteps": 12,
          "slots": {"prompt": "hi", "leaf_out": {}},
          "nodes": [
            ndStart("is"),
            ndTool("itool", "dev_file_read", %*{"path": "leaf.txt"}, "leaf_out", innerToolMeta),
            ndEnd("ie")
          ],
          "edges": [ed("is", "itool", "mkControl"), ed("itool", "ie")]
        }
        let midSub = %*{
          "schemaVersion": "1.1",
          "id": "mid_sub",
          "maxSteps": 12,
          "slots": {"prompt": "hi", "mid_out": {}, "mid_ans": ""},
          "nodes": [
            ndStart("ms"),
            ndLlm("mllm", "mid_ans"),
            ndSub("msub", "mid_out", "leaf_out", "inner_sub", innerSub),
            ndEnd("me")
          ],
          "edges": [ed("ms", "mllm", "mkControl"), ed("mllm", "msub"), ed("msub", "me")]
        }
        result = %*{
          "schemaVersion": "1.1",
          "id": "outer_nested",
          "maxSteps": 16,
          "slots": {"prompt": "hi", "out": {}},
          "nodes": [
            ndStart(),
            ndSub("outer_sub", "out", "mid_out", "mid_sub", midSub),
            ndEnd()
          ],
          "edges": [ed("start", "outer_sub", "mkControl"), ed("outer_sub", "end")]
        }

      let gpDeny = ws / "nested_confirm.json"
      writeFile(gpDeny, $mkNestedGraph(%*{"requireConfirmation": true}))
      let rNestDeny = cliExecute(@[
        "run", gpDeny, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--host-confirm", "deny", "--no-color"
      ])
      check(rNestDeny.exitCode == 1)
      assertNoLeakedException(rNestDeny)
      check("errNimagentConfirmationDenied" in $rNestDeny.traceJson)

      let rNestOk = cliExecute(@[
        "run", gpDeny, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--host-confirm", "approve", "--no-color"
      ])
      check(rNestOk.exitCode == 0)
      assertNoLeakedException(rNestOk)
      check("nested-leaf-ok" in $rNestOk.traceJson["finalState"]["slots"]["out"])

      let gpMand = ws / "nested_mandate.json"
      writeFile(gpMand, $mkNestedGraph(%*{"mandateRefusal": true}))
      let rNestMand = cliExecute(@[
        "run", gpMand, "--roles", "roles", "--workspace", ws, "--adapter", "nimagent", "--no-color"
      ])
      check(rNestMand.exitCode == 1)
      check("errNimagentMandateDenied" in $rNestMand.traceJson)

      # Resume subcommand with --adapter nimagent and --host-confirm
      let gpRes = ws / "resumable.json"
      let cpRes = ws / "resumable.ckpt.json"
      writeGraphJson(
        gpRes,
        "cli_nimagent_resume",
        %*{"prompt": "hi", "a": "", "tool_out": {}},
        %*[
          ndStart(),
          ndLlm("step1", "a"),
          ndTool("step2", "dev_file_read", %*{"path": "leaf.txt"}, "tool_out", %*{"requireConfirmation": true}),
          ndEnd()
        ],
        %*[ed("start", "step1", "mkControl"), ed("step1", "step2"), ed("step2", "end")]
      )
      let rInt = cliExecute(@[
        "run", gpRes, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--interrupt-at", "post_publish:step1",
        "--checkpoint", cpRes, "--no-color"
      ])
      check(rInt.exitCode == 0)
      check(fileExists(cpRes))
      check(rInt.checkpointJson["status"].getStr() == "running")
      let rResumed = cliExecute(@[
        "resume", cpRes, "--graph", gpRes, "--roles", "roles", "--workspace", ws,
        "--adapter", "nimagent", "--host-confirm", "approve", "--no-color"
      ])
      check(rResumed.exitCode == 0)
      assertNoLeakedException(rResumed)
      check("nested-leaf-ok" in $rResumed.traceJson["finalState"]["slots"]["tool_out"])
