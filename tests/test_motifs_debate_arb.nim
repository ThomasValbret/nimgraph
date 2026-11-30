## Suite W5.3 — motif débat à arbitrage de locuteur (C1, SPEC 10, SI-33, R28, R31, R34).
import std/[unittest, json, options, os, strutils]
import core/[ids, types, validate, runtime]
import channels/channels
import llm/[mock, types as llmTypes]
import tools/provider
import roles/[loader, factories]
import motifs/motifs

proc makeTempWorkspace(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_debate_arb_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  writeFile(base / "README.md", "# nimgraph debate arb\n")
  result = base

proc makeScriptedDeps(ws: string, responses: seq[LlmResponse]): RoleRuntimeDeps =
  let catRes = loadRolesDir("roles")
  doAssert catRes.ok
  result = RoleRuntimeDeps(
    llmClient: newScriptedMockClient(responses, model = "mock-model"),
    toolProvider: defaultToolProvider(ws),
    roles: catRes.catalog.roles,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
  )

proc resp(content: string): LlmResponse =
  result = LlmResponse(
    model: "mock-model",
    content: content,
    finishReason: "stop",
    usage: LlmUsage(inputTokens: 4, outputTokens: 2, totalTokens: 6, estimatedCostEur: 0.0001)
  )

suite "W5.3 Debate arbitration motif (C1, SI-33, SPEC 10)":
  test "static: builder validates, floor.log is csQueue, cost meta, no undeclared seats":
    let g = buildDebateArbitrationMotif("arbitrate", maxTurns = 3, maxSteps = 32)
    let v = validateGraph(g)
    check(v.ok)
    check(g.meta["motif"].getStr() == "debateArbitration")
    check(g.meta["costModel"].getStr() == "one_moderator_call_per_turn")
    check(g.meta["floorLogChannel"].getStr() == "floor.log")
    check(g.meta["floorLogSemantics"].getStr() == "csQueue")
    var sawFloor = false
    for ch in g.channels:
      if $ch.id == "floor.log":
        sawFloor = true
        check(ch.semantics == csQueue)
    check(sawFloor)
    var nodeIds: seq[string] = @[]
    for n in g.nodes:
      nodeIds.add($n.id)
    check("moderator_select" in nodeIds)
    check("arb_router" in nodeIds)
    check("typed_pass" in nodeIds)
    check("turn_gate" in nodeIds)
    check(not ("seat_duel_a" in nodeIds))
    let gd = buildDebateArbitrationMotif("duel", includeDuel = true, maxTurns = 2)
    var hasDuel = false
    for n in gd.nodes:
      if $n.id == "seat_duel_a":
        hasDuel = true
    check(hasDuel)
    check(validateGraph(gd).ok)
    check(speakerSelectionValues(false) == @[
      SelectContinuerArchitect, SelectContinuerReviewer, SelectContinuerPass, SelectCloturer
    ])

  test "acceptance: scripted run — consecutive turns, typed pass, maxTurns, cost, canonical replay":
    let ws = makeTempWorkspace("main")
    defer: removeDir(ws)
    # Sequence: arch, arch again (consecutive), pass, reviewer, then turn_gate closes at maxTurns=4
    let responses = @[
      resp(SelectContinuerArchitect),
      resp("Arch turn one"),
      resp(SelectContinuerArchitect),
      resp("Arch turn two consecutive"),
      resp(SelectContinuerPass),
      resp(SelectContinuerReviewer),
      resp("Reviewer after pass")
    ]
    let deps = makeScriptedDeps(ws, responses)
    let g = buildDebateArbitrationMotif("floor rules", maxTurns = 4, maxSteps = 40)
    let reg = buildNodeRegistry(deps, g)
    let run1 = runGraph(g, reg, RunConfig(
      runId: RunId("debate-arb-1"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(run1.status == rsCompleted)
    check(run1.finalState.getSlot(SlotId("turn")).get().getInt() == 4)
    let floor = run1.finalState.getSlot(SlotId("floor_log")).get().getStr()
    check("Arch turn one" in floor)
    check("Arch turn two consecutive" in floor)
    check("pass" in floor)
    check("Reviewer after pass" in floor)
    check(run1.finalState.getSlot(SlotId("consensus")).isSome)

    var modCalls = 0
    var seatCalls = 0
    var speakers: seq[string] = @[]
    for ev in run1.trace.infoEvents:
      if ev.kind == "utterance":
        speakers.add($ev.interlocutorId)
        if $ev.interlocutorId == "moderator":
          modCalls = modCalls + 1
        else:
          seatCalls = seatCalls + 1
    # one moderator call per turn (4 turns) ; seats: arch, arch, (pass=0), reviewer = 3
    check(modCalls == 4)
    check(seatCalls == 3)
    var archCount = 0
    for s in speakers:
      if s == "architect":
        archCount = archCount + 1
    check(archCount == 2)

    let canon1 = toCanonicalJsonString(traceToJson(run1.trace))
    let deps2 = makeScriptedDeps(ws, responses)
    let reg2 = buildNodeRegistry(deps2, g)
    let run2 = runGraph(g, reg2, RunConfig(
      runId: RunId("debate-arb-1"),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(run2.status == rsCompleted)
    let canon2 = toCanonicalJsonString(traceToJson(run2.trace))
    check(canon1 == canon2)

    let rep = replayTrace(run1.trace, g.slots)
    check(rep.ok)

  test "acceptance: cloturer path closes without waiting maxTurns":
    let ws = makeTempWorkspace("cloturer")
    defer: removeDir(ws)
    let responses = @[
      resp(SelectContinuerReviewer),
      resp("Only reviewer"),
      resp(SelectCloturer)
    ]
    let deps = makeScriptedDeps(ws, responses)
    let g = buildDebateArbitrationMotif("early close", maxTurns = 8, maxSteps = 24)
    let runRes = runGraph(g, buildNodeRegistry(deps, g), RunConfig(
      runId: RunId("debate-arb-close"),
      channelRouter: some(newChannelRouter())
    ))
    check(runRes.status == rsCompleted)
    check(runRes.finalState.getSlot(SlotId("turn")).get().getInt() == 1)
    check(runRes.finalState.getSlot(SlotId("selection")).get().getStr() == SelectCloturer)
    check("Only reviewer" in runRes.finalState.getSlot(SlotId("floor_log")).get().getStr())

  test "optional duel seats are reachable and still replay-stable":
    let ws = makeTempWorkspace("duel")
    defer: removeDir(ws)
    let responses = @[
      resp(SelectContinuerDuelA),
      resp("Duel A line"),
      resp(SelectContinuerDuelB),
      resp("Duel B line"),
      resp(SelectCloturer)
    ]
    let deps = makeScriptedDeps(ws, responses)
    let g = buildDebateArbitrationMotif("duel floor", maxTurns = 8, maxSteps = 32, includeDuel = true)
    check(validateGraph(g).ok)
    let runRes = runGraph(g, buildNodeRegistry(deps, g), RunConfig(
      runId: RunId("debate-arb-duel"),
      channelRouter: some(newChannelRouter())
    ))
    check(runRes.status == rsCompleted)
    let floor = runRes.finalState.getSlot(SlotId("floor_log")).get().getStr()
    check("Duel A line" in floor)
    check("Duel B line" in floor)
    var iids: seq[string] = @[]
    for ev in runRes.trace.infoEvents:
      if ev.kind == "utterance" and not ($ev.interlocutorId in iids):
        iids.add($ev.interlocutorId)
    check("duel_a" in iids and "duel_b" in iids and "moderator" in iids)
    check(replayTrace(runRes.trace, g.slots).ok)

  test "T1 static audit: motifs_debate_arb has zero inheritance and no forbidden imports":
    const src = staticRead("../src/motifs/motifs_debate_arb.nim")
    for pat in ["of RootObj", "of CatchableError", "of Exception"]:
      check(not src.contains(pat))
    for line in src.splitLines():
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
