## Suite de tests unitaires et CLI M8 : ControlSpec, Checkpoint 1.1, Resume C4, AccountingSink C5 et NDJSON EventSink C6.
import std/[unittest, json, os, strutils]
import core/[types, events]
import tools/provider
import cli/[control, cli, m8_helpers, events_cli]

proc makeTempWs(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_m8_cli_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

proc writeSeq3Graph(path: string, schemaVer = "1.1", id = "m8_cli_seq", maxSteps = 16) =
  writeFile(path, toCanonicalJsonString(%*{
    "schemaVersion": schemaVer,
    "id": id,
    "maxSteps": maxSteps,
    "slots": {"prompt": "Evaluate M8 CLI", "s1": nil, "s2": nil, "s3": nil},
    "nodes": [
      {"id": "start", "category": "ncStart"},
      {"id": "n1", "category": "ncLlm", "roleId": "architect", "interlocutorId": "architect",
       "promptTemplate": "Step 1: {{prompt}}", "outputSlot": "s1"},
      {"id": "n2", "category": "ncLlm", "roleId": "developer", "interlocutorId": "developer",
       "promptTemplate": "Step 2: {{slot:s1}}", "outputSlot": "s2"},
      {"id": "n3", "category": "ncLlm", "roleId": "reviewer", "interlocutorId": "reviewer",
       "promptTemplate": "Step 3: {{slot:s2}}", "outputSlot": "s3"},
      {"id": "end", "category": "ncEnd"}
    ],
    "edges": [
      {"id": "e1", "from": "start", "to": "n1", "kind": "mkControl", "semantics": "csDirect"},
      {"id": "e2", "from": "n1", "to": "n2", "kind": "mkData", "semantics": "csDirect"},
      {"id": "e3", "from": "n2", "to": "n3", "kind": "mkData", "semantics": "csDirect"},
      {"id": "e4", "from": "n3", "to": "end", "kind": "mkControl", "semantics": "csDirect"}
    ]
  }, prettyMode = true))

suite "M8 CLI Wiring (C4 Checkpoint/Resume, C5 Accounting, C6 NDJSON EventSink)":
  test "Static hygiene: m8_helpers.nim and events_cli.nim have zero inheritance and pass doc_check":
    const files = [
      staticRead("../src/cli/m8_helpers.nim"),
      staticRead("../src/cli/events_cli.nim")
    ]
    for item in files:
      for pat in ["of RootObj", "of CatchableError", "of Exception", "threadpool"]:
        check(not item.contains(pat))
    let tp = defaultToolProvider(getCurrentDir())
    let chk = tp.run("doc_check", %*{"path": "src/cli"})
    check(chk.ok and chk.output["passed"].getBool())

  test "P1/C4/C5/C6: ControlSpec declares M8 flags and resume subcommand":
    let spec = buildControlSpec()
    let hGlobal = renderHelp(spec)
    check("resume" in hGlobal)
    let hRun = renderHelp(spec, "run")
    for flag in ["--resume", "--resume-from", "--event-sink", "--events-out",
                 "--interrupt-at", "--transport-retries", "--inject-fault"]:
      check(flag in hRun)
    let hResume = renderHelp(spec, "resume")
    check("--graph" in hResume)

    let pRun = parseCliArgs(spec, @[
      "run", "g.json", "--resume", "cp.json", "--events-out", "ev.ndjson",
      "--interrupt-at", "post_checkpoint", "--transport-retries", "disabled",
      "--inject-fault", "lease_refused"
    ])
    check(pRun.ok)
    let m8 = extractM8RunOptions(pRun)
    check(m8.ok)
    check(m8.opts.resumePath == "cp.json")
    check(m8.opts.eventsPath == "ev.ndjson")
    check(m8.opts.interruptAt == "post_checkpoint")
    check(not m8.opts.transportRetries)
    check(m8.opts.injectFault == "lease_refused")

    # Conflicting --resume and --resume-from fails extractM8RunOptions
    let pConflict = parseCliArgs(spec, @["run", "g.json", "--resume", "a.json", "--resume-from", "b.json"])
    check(pConflict.ok)
    check(not extractM8RunOptions(pConflict).ok)

    # Invalid enum values fail parseCliArgs with exit 2
    check(parseCliArgs(spec, @["run", "g.json", "--interrupt-at", "bogus"]).exitCode == 2)
    check(parseCliArgs(spec, @["run", "g.json", "--transport-retries", "maybe"]).exitCode == 2)
    check(parseCliArgs(spec, @["run", "g.json", "--inject-fault", "bogus"]).exitCode == 2)

    # Both resume invocation shapes parse and resolve cleanly
    let rGraphFlag = parseCliArgs(spec, @["resume", "cp.json", "--graph", "g.json"])
    check(rGraphFlag.ok)
    let tgt1 = resolveResumeTargets(rGraphFlag)
    check(tgt1.ok and tgt1.graphPath == "g.json" and tgt1.resumePath == "cp.json")

    let rPos = parseCliArgs(spec, @["resume", "g.json", "cp.json"])
    check(rPos.ok)
    let tgt2 = resolveResumeTargets(rPos)
    check(tgt2.ok and tgt2.graphPath == "g.json" and tgt2.resumePath == "cp.json")

    let rBad = parseCliArgs(spec, @["resume", "only_cp.json"])
    check(rBad.ok)
    check(not resolveResumeTargets(rBad).ok)

  test "C4: Unified checkpointToJson preserves 1.1 fields, rsRunning, and resumes all 6 fragility points":
    let ws = makeTempWs("fragility")
    defer: removeDir(ws)
    let gp = ws / "seq3.json"
    writeSeq3Graph(gp)

    let baseT = ws / "base_tr.json"
    let baseC = ws / "base_cp.json"
    let baseRes = cliExecute(@["run", gp, "--workspace", ws, "--mode", "mock",
                               "--trace", baseT, "--checkpoint", baseC, "--no-color"])
    check(baseRes.exitCode == 0)
    let baseTr = parseJson(readFile(baseT))
    let baseCp = parseJson(readFile(baseC))
    check(baseCp["schemaVersion"].getStr() == "1.1")
    for k in ["graphHash", "completedNodes", "activations", "inTransitEnvelopes", "completedAttempts", "unknownEffects"]:
      check(baseCp.hasKey(k))
    check(baseCp["status"].getStr() == "completed")
    check(baseCp["completedAttempts"].len >= 3)

    for pt in ["pre_barrier", "post_barrier", "pre_publish", "post_publish", "pre_checkpoint", "post_checkpoint"]:
      let pTrace = ws / ("pt_" & pt & "_tr.json")
      let pCkpt = ws / ("pt_" & pt & "_cp.json")
      let pRes = cliExecute(@["run", gp, "--workspace", ws, "--mode", "mock",
                              "--interrupt-at", pt, "--trace", pTrace, "--checkpoint", pCkpt, "--no-color"])
      check(pRes.exitCode == 0)
      let midCp = parseJson(readFile(pCkpt))
      check(midCp["status"].getStr() == "running")
      let midTr = parseJson(readFile(pTrace))
      let preReqs = midTr["usage"]["requestCount"].getInt()
      check(preReqs == 1)

      let rTrace = ws / ("res_" & pt & "_tr.json")
      let rCkpt = ws / ("res_" & pt & "_cp.json")
      let resRun = if pt == "post_checkpoint":
                     cliExecute(@["resume", pCkpt, "--graph", gp, "--workspace", ws, "--mode", "mock",
                                 "--trace", rTrace, "--checkpoint", rCkpt, "--no-color"])
                   else:
                     cliExecute(@["run", gp, "--resume", pCkpt, "--workspace", ws, "--mode", "mock",
                                 "--trace", rTrace, "--checkpoint", rCkpt, "--no-color"])
      check(resRun.exitCode == 0)
      let rTr = parseJson(readFile(rTrace))
      check(rTr["finalState"]["slots"] == baseTr["finalState"]["slots"])
      check(preReqs + rTr["usage"]["requestCount"].getInt() == baseTr["usage"]["requestCount"].getInt())

  test "C4/J03: Resume fails closed on mismatch/corrupt checkpoint and exposes unknownEffects without auto-retry":
    let ws = makeTempWs("j03_mismatch")
    defer: removeDir(ws)
    let gp = ws / "seq3.json"
    let altGp = ws / "seq3_alt.json"
    writeSeq3Graph(gp, id = "g_main", maxSteps = 16)
    writeSeq3Graph(altGp, id = "g_main", maxSteps = 99)

    let baseT = ws / "t.json"
    let baseC = ws / "c.json"
    check(cliExecute(@["run", gp, "--workspace", ws, "--mode", "mock",
                       "--trace", baseT, "--checkpoint", baseC, "--no-color"]).exitCode == 0)
    var ck = parseJson(readFile(baseC))

    # Corrupt / mismatch cases fail closed exit 1
    var noAct = cloneJson(ck)
    noAct.delete("activations")
    let noActPath = ws / "no_act.json"
    writeFile(noActPath, $noAct)
    check(cliExecute(@["resume", noActPath, "--graph", gp, "--workspace", ws, "--mode", "mock"]).exitCode == 1)

    var badVer = cloneJson(ck)
    badVer["schemaVersion"] = %"1.2"
    let badVerPath = ws / "bad_ver.json"
    writeFile(badVerPath, $badVer)
    let badVerRes = cliExecute(@["resume", badVerPath, "--graph", gp, "--workspace", ws, "--mode", "mock"])
    check(badVerRes.exitCode == 1 and "schemaVersion" in badVerRes.stderrText)

    check(cliExecute(@["resume", baseC, "--graph", altGp, "--workspace", ws, "--mode", "mock"]).exitCode == 1)

    # J03 unknownEffects on resume exposes error without executing n2
    var j03Cp = cloneJson(ck)
    j03Cp["status"] = %"running"
    j03Cp["step"] = %2
    j03Cp["readyNodes"] = %*["n2"]
    j03Cp["completedNodes"] = %*["start", "n1"]
    j03Cp["unknownEffects"] = %*[{
      "activationId": {"runId": "cli-run", "nodeId": "n2", "branch": "step-2", "attempt": 0},
      "epoch": 1,
      "effectKind": "llm",
      "status": "unknown",
      "reason": "timeout_after_send"
    }]
    let j03Path = ws / "j03.json"
    let j03Tr = ws / "j03_tr.json"
    let j03Ev = ws / "j03_ev.ndjson"
    writeFile(j03Path, $j03Cp)
    let j03Res = cliExecute(@["resume", gp, j03Path, "--workspace", ws, "--mode", "mock",
                             "--trace", j03Tr, "--events-out", j03Ev, "--no-color"])
    check(j03Res.exitCode == 1)
    let trDoc = parseJson(readFile(j03Tr))
    check(trDoc["usage"]["requestCount"].getInt() == 0)
    check("unknown" in j03Res.stderrText.toLowerAscii())
    check("unknown" in readFile(j03Ev).toLowerAscii())

  test "C5/C6: EventSink NDJSON, orch inspect validation, and fault injection (--inject-fault, --transport-retries)":
    let ws = makeTempWs("c5_c6")
    defer: removeDir(ws)
    let gp = ws / "seq3.json"
    writeSeq3Graph(gp)

    let evPath = ws / "events.ndjson"
    let trPath = ws / "trace.json"
    let runOk = cliExecute(@[
      "run", gp, "--workspace", ws, "--mode", "mock", "--max-budget-eur", "1.0",
      "--trace", trPath, "--event-sink", evPath, "--no-color"
    ])
    check(runOk.exitCode == 0)
    let parsed = parseNdjsonStream(readFile(evPath))
    check(parsed.ok and parsed.events.len > 0)
    let trDoc = parseJson(readFile(trPath))
    check(trDoc["usage"].hasKey("spentMicroUsd"))
    check(trDoc["usage"]["spentMicroUsd"].getBiggestInt() > 0)

    # orch inspect on valid NDJSON (text and --json)
    let insOk = cliExecute(@["inspect", evPath])
    check(insOk.exitCode == 0 and "EventStream" in insOk.stdoutText)
    let insJson = cliExecute(@["inspect", evPath, "--json"])
    check(insJson.exitCode == 0)
    let insDoc = parseJson(insJson.stdoutText)
    check(insDoc["artifact"].getStr() == "EventStream")
    check(insDoc["schemaVersion"].getStr() == "1.1")

    # orch inspect rejects 1.2 NDJSON, truncated NDJSON, and corrupt checkpoint
    let badVerNdjson = ws / "bad_ver.ndjson"
    writeFile(badVerNdjson, "{\"eventType\":\"run_start\",\"runId\":\"r\",\"schemaVersion\":\"1.2\",\"seq\":1,\"step\":0,\"timestampMs\":1}\n")
    let insBadVer = cliExecute(@["inspect", badVerNdjson])
    check(insBadVer.exitCode == 1 and "1.2" in insBadVer.stderrText)

    let truncNdjson = ws / "trunc.ndjson"
    writeFile(truncNdjson, "{\"eventType\":\"run_start\",\"runId\":\"r\",\"schemaVersion\":\"1.1\",\"seq\":1,\"step\":0,\"timestampMs\":1}\n{\"eventType\":\n")
    check(cliExecute(@["inspect", truncNdjson]).exitCode == 1)

    let corruptCkpt = ws / "corrupt_cp.json"
    let corruptDoc = %*{
      "schemaVersion": "1.1", "runId": "r1", "graphId": "g1", "step": 1,
      "status": "completed", "state": {"schemaVersion": "1.1", "version": 0, "slots": {}},
      "readyNodes": [], "completedNodes": ["start"]
    }
    writeFile(corruptCkpt, toCanonicalJsonString(corruptDoc))
    check(not validateCheckpointDocForInspect(corruptDoc).ok)
    check(cliExecute(@["inspect", corruptCkpt]).exitCode == 1)
    check(isNdjsonPath(evPath) and not isNdjsonPath(corruptCkpt))
    let badOpen = openCliEventSink(ws / "no_parent" / "ev.ndjson", @[])
    check(not badOpen.ok)

    # Missing destination dir for --events-out fails closed exit 1
    check(cliExecute(@["run", gp, "--workspace", ws, "--mode", "mock",
                       "--events-out", ws / "missing_dir" / "ev.ndjson"]).exitCode == 1)

    # Fault injections: post_send_timeout, lease_refused, transport_retry, event_sink_saturation
    let evTo = ws / "to.ndjson"
    let resTo = cliExecute(@["run", gp, "--workspace", ws, "--mode", "mock",
                            "--events-out", evTo, "--inject-fault", "post_send_timeout"])
    check(resTo.exitCode == 1)
    check("accounting_unknown" in readFile(evTo))

    let evLease = ws / "lease.ndjson"
    let trLease = ws / "lease_tr.json"
    let resLease = cliExecute(@["run", gp, "--workspace", ws, "--mode", "mock",
                               "--trace", trLease, "--events-out", evLease, "--inject-fault", "lease_refused"])
    check(resLease.exitCode == 1)
    check("accounting_release_before_send" in readFile(evLease))
    check(parseJson(readFile(trLease))["usage"]["spentMicroUsd"].getBiggestInt() == 0)

    let evRetryTight = ws / "retry_tight.ndjson"
    let resRetryTight = cliExecute(@[
      "run", gp, "--workspace", ws, "--mode", "mock", "--max-budget-eur", "0.0015",
      "--transport-retries", "enabled", "--events-out", evRetryTight, "--inject-fault", "transport_retry"
    ])
    check(resRetryTight.exitCode == 1 and "budget" in resRetryTight.stderrText.toLowerAscii())

    let evRetryDis = ws / "retry_dis.ndjson"
    let resRetryDis = cliExecute(@[
      "run", gp, "--workspace", ws, "--mode", "mock", "--max-budget-eur", "1.0",
      "--transport-retries", "disabled", "--events-out", evRetryDis, "--inject-fault", "transport_retry"
    ])
    check(resRetryDis.exitCode == 1)
    let evDisTxt = readFile(evRetryDis)
    check("accounting_release_before_send" in evDisTxt and not ("accounting_settle" in evDisTxt))

    let evRetryOk = ws / "retry_ok.ndjson"
    let resRetryOk = cliExecute(@[
      "run", gp, "--workspace", ws, "--mode", "mock", "--max-budget-eur", "1.0",
      "--transport-retries", "enabled", "--events-out", evRetryOk, "--inject-fault", "transport_retry"
    ])
    check(resRetryOk.exitCode == 0)
    let evOkTxt = readFile(evRetryOk)
    check("accounting_release_before_send" in evOkTxt and "accounting_settle" in evOkTxt)
    check(not ("accounting_unknown" in evOkTxt))

    let evSat = ws / "sat.ndjson"
    let resSat = cliExecute(@[
      "run", gp, "--workspace", ws, "--mode", "mock",
      "--events-out", evSat, "--inject-fault", "event_sink_saturation"
    ])
    check(resSat.exitCode == 1 and resSat.stderrText.len > 0)
