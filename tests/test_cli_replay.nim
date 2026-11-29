## Suite de tests R28 : réconciliation de `orch replay` avec `core/runtime.replayTrace` (D2, I2, R28, T5, T8).
import std/[unittest, json, options, os, strutils, algorithm]
import core/[ids, types, state, delta, trace, runtime]
import cli/cli

proc makeReplayTempDir(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_replay_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

proc buildCoreTestTrace(decls: seq[SlotDecl]): tuple[tf: TraceFile, jsonDoc: JsonNode] =
  let initRes = newState(decls)
  doAssert initRes.err.isNone
  let initJson = stateToJson(initRes.state)
  var st = initRes.state
  let d1 = Delta(
    sourceNode: NodeId("n1"),
    seqInNode: 0,
    slotId: SlotId("msg"),
    op: doSet,
    value: %"hello replay",
    step: 1,
    reason: "step1",
    meta: newJNull()
  )
  let a1 = applyDelta(st, d1)
  doAssert a1.ok
  let finalJson = stateToJson(st)
  let ev1 = InfoEvent(
    seq: 1'i64,
    timestampMs: 100'i64,
    nodeId: NodeId("n1"),
    interlocutorId: InterlocutorId("architect"),
    kind: "utterance",
    text: "core trace utterance",
    meta: newJNull()
  )
  let tf = TraceFile(
    schemaVersion: CurrentSchemaVersion,
    runId: RunId("core-replay-1"),
    graphId: "core_replay_graph",
    graphHash: "abcd1234",
    initialState: initJson,
    finalState: finalJson,
    records: @[
      TraceRecord(
        seq: 1'i64,
        step: 1,
        timestampMs: 100'i64,
        kind: teDeltaApplied,
        nodeId: NodeId("n1"),
        details: deltaToJson(d1)
      )
    ],
    infoEvents: @[ev1],
    status: rsCompleted,
    error: none(RuntimeError),
    meta: newJNull()
  )
  result = (tf, traceToJson(tf))

suite "CLI Replay Reconciliation (R28, D2, T5, T8)":
  test "Core TraceFile valid passes cliExecute replay and matches replayTrace":
    let ws = makeReplayTempDir("core_ok")
    defer: removeDir(ws)

    let decls = @[
      SlotDecl(id: SlotId("msg"), slotType: stString, required: false, defaultValue: newJNull())
    ]
    let (tf, doc) = buildCoreTestTrace(decls)
    let rep = replayTrace(tf, decls)
    check(rep.ok)

    let tracePath = ws / "core_trace.json"
    writeFile(tracePath, toCanonicalJsonString(doc, prettyMode = true))

    let rText = cliExecute(@["replay", tracePath, "--no-color"])
    check(rText.exitCode == 0)
    check("core trace utterance" in rText.stdoutText)

    let rJson = cliExecute(@["replay", tracePath, "--json"])
    check(rJson.exitCode == 0)
    let parsedOut = parseJson(rJson.stdoutText)
    check(toCanonicalJsonString(parsedOut) == toCanonicalJsonString(doc))

  test "Tampered Core TraceFile fails closed (finalState mismatch, bad op, malformed details, null initialState)":
    let ws = makeReplayTempDir("core_tampered")
    defer: removeDir(ws)

    let decls = @[
      SlotDecl(id: SlotId("msg"), slotType: stString, required: false, defaultValue: newJNull())
    ]
    let (_, baseDoc) = buildCoreTestTrace(decls)

    var mismatchDoc = cloneJson(baseDoc)
    mismatchDoc["finalState"]["slots"]["msg"] = %"tampered"
    let pMismatch = ws / "core_mismatch.json"
    writeFile(pMismatch, toCanonicalJsonString(mismatchDoc))
    let rMismatch = cliExecute(@["replay", pMismatch, "--no-color"])
    check(rMismatch.exitCode == 1)
    check("finalState" in rMismatch.stderrText or "match" in rMismatch.stderrText)

    var badOpDoc = cloneJson(baseDoc)
    badOpDoc["records"][0]["details"]["op"] = %"bogus_op"
    let pBadOp = ws / "core_bad_op.json"
    writeFile(pBadOp, toCanonicalJsonString(badOpDoc))
    let rBadOp = cliExecute(@["replay", pBadOp, "--no-color"])
    check(rBadOp.exitCode == 1)

    var badDetailsDoc = cloneJson(baseDoc)
    badDetailsDoc["records"][0]["details"] = %"not_an_object"
    let pBadDetails = ws / "core_bad_details.json"
    writeFile(pBadDetails, toCanonicalJsonString(badDetailsDoc))
    let rBadDetails = cliExecute(@["replay", pBadDetails, "--no-color"])
    check(rBadDetails.exitCode == 1)

    var nullInitDoc = cloneJson(baseDoc)
    nullInitDoc["initialState"] = newJNull()
    let pNullInit = ws / "core_null_init.json"
    writeFile(pNullInit, toCanonicalJsonString(nullInitDoc))
    let rNullInit = cliExecute(@["replay", pNullInit, "--no-color"])
    check(rNullInit.exitCode == 1)

  test "E2E trace from orch run --trace passes replay and detects tampered finalState or deltas":
    let ws = makeReplayTempDir("e2e_delta")
    defer: removeDir(ws)

    let graphPath = getCurrentDir() / "examples" / "spec" / "01_sequential.json"
    let rolesDir = getCurrentDir() / "roles"
    let tracePath = ws / "seq_trace.json"

    let rRun = cliExecute(@[
      "run", graphPath,
      "--roles", rolesDir,
      "--mode", "mock",
      "--no-color",
      "--trace", tracePath
    ])
    check(rRun.exitCode == 0)
    check(fileExists(tracePath))

    let rReplay = cliExecute(@["replay", tracePath, "--no-color"])
    check(rReplay.exitCode == 0)
    check(rReplay.stdoutText == rRun.stdoutText)

    let origDoc = parseJson(readFile(tracePath))

    var tamperedFinal = cloneJson(origDoc)
    tamperedFinal["finalState"]["version"] = %999
    let pTamperFinal = ws / "tamper_final.json"
    writeFile(pTamperFinal, toCanonicalJsonString(tamperedFinal))
    let rTamperFinal = cliExecute(@["replay", pTamperFinal, "--no-color"])
    check(rTamperFinal.exitCode == 1)

    var tamperedDelta = cloneJson(origDoc)
    if tamperedDelta["deltas"].len > 0:
      tamperedDelta["deltas"][0]["value"] = %"mutated_delta_value"
    let pTamperDelta = ws / "tamper_delta.json"
    writeFile(pTamperDelta, toCanonicalJsonString(tamperedDelta))
    let rTamperDelta = cliExecute(@["replay", pTamperDelta, "--no-color"])
    check(rTamperDelta.exitCode == 1)

    var badDeltaOp = cloneJson(origDoc)
    if badDeltaOp["deltas"].len > 0:
      badDeltaOp["deltas"][0]["op"] = %"invalid_op"
    let pBadDeltaOp = ws / "bad_delta_op.json"
    writeFile(pBadDeltaOp, toCanonicalJsonString(badDeltaOp))
    let rBadDeltaOp = cliExecute(@["replay", pBadDeltaOp, "--no-color"])
    check(rBadDeltaOp.exitCode == 1)

  test "All 9 archived examples/spec/results/traces/*.json pass replay with delta verification":
    let tracesDir = getCurrentDir() / "examples" / "spec" / "results" / "traces"
    var files: seq[string] = @[]
    for kind, path in walkDir(tracesDir):
      if kind == pcFile and path.endsWith(".json"):
        files.add(path)
    sort(files)
    check(files.len == 9)
    for f in files:
      let res = cliExecute(@["replay", f, "--no-color"])
      check(res.exitCode == 0)
      check(res.stdoutText.len > 0)
      let resJson = cliExecute(@["replay", f, "--json"])
      check(resJson.exitCode == 0)

  test "SI-19/I2/R9: E2E-format 1.0 traces reject waiting status, 1.1 finalState, and stale error even without deltas":
    let ws = makeReplayTempDir("e2e_v10_gates")
    defer: removeDir(ws)

    let wait10 = ws / "wait_v10.json"
    writeFile(wait10, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "graphId": "g_wait_10",
      "status": "waiting",
      "events": [],
      "finalState": {"schemaVersion": "1.0", "version": 0, "slots": {}}
    }))
    let rWait10 = cliExecute(@["replay", wait10, "--no-color"])
    check(rWait10.exitCode == 1)
    check("waiting" in rWait10.stderrText)

    let fin11In10 = ws / "fin11_in_10.json"
    writeFile(fin11In10, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "graphId": "g_fin11",
      "status": "ok",
      "events": [],
      "finalState": {"schemaVersion": "1.1", "version": 0, "slots": {}}
    }))
    let rFin11 = cliExecute(@["replay", fin11In10, "--no-color"])
    check(rFin11.exitCode == 1)

    let stale10NoDeltas = ws / "stale10_nodeltas.json"
    writeFile(stale10NoDeltas, toCanonicalJsonString(%*{
      "schemaVersion": "1.0",
      "graphId": "g_stale_10",
      "status": "failed",
      "events": [],
      "finalState": {"schemaVersion": "1.0", "version": 0, "slots": {}},
      "error": {"kind": "stale", "code": "errStaleEpoch", "message": "stale in 1.0"}
    }))
    let rStale10 = cliExecute(@["replay", stale10NoDeltas, "--no-color"])
    check(rStale10.exitCode == 1)
    check("stale" in rStale10.stderrText)

    let wait11 = ws / "wait_v11.json"
    writeFile(wait11, toCanonicalJsonString(%*{
      "schemaVersion": "1.1",
      "graphId": "g_wait_11",
      "status": "waiting",
      "events": [],
      "initialState": {"schemaVersion": "1.1", "version": 0, "slots": {}},
      "finalState": {"schemaVersion": "1.1", "version": 0, "slots": {}},
      "deltas": []
    }))
    let rWait11 = cliExecute(@["replay", wait11, "--no-color"])
    check(rWait11.exitCode == 0)
