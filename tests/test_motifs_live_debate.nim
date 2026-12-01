## Suite SI-36 — motif débat vif à interruption déterministe (AC36.1-AC36.4).
import std/[unittest, json, options, os, strutils]
import core/[ids, types, validate, runtime, human]
import channels/channels
import llm/[mock, types as llmTypes]
import tools/provider
import roles/[loader, factories, speech_emit]
import motifs/motifs

proc makeTempWorkspace(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_live_debate_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  writeFile(base / "README.md", "# nimgraph live debate\n")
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

type
  ClockBox = ref object
    now*: int64

proc controllableClock(box: ClockBox): Clock =
  let b = box
  result = Clock(nowMs: proc(): int64 {.gcsafe.} = result = b.now)

proc runMatrixAndDeterminism() =
  # AC36.2 truncate determinism
  let speech = "Hello world. This is sentence two. Trailing"
  check(truncateAtSentence(speech, 5) == "Hello world.")
  check(truncateAtSentence(speech, 5) == truncateAtSentence(speech, 5))
  check(truncateAtSentence("short", 40) == "short")

  # AC36.1 matrix via scripted runs (admit / truncate / suppress)
  let ws = makeTempWorkspace("matrix")
  defer: removeDir(ws)

  proc oneTurn(rule: string, interrupts: tuple[a, b: string]): string =
    # Après intent, readyNodes triés par NodeId : intercept_a, intercept_b, speech
    let responses = @[
      resp("Intent: propose"),
      resp(interrupts.a),
      resp(interrupts.b),
      resp("AAAA BBBB CCCC DDDD EEEE FFFF GGGG. Second sentence here.")
    ]
    let deps = makeScriptedDeps(ws, responses)
    let g = buildLiveDebateMotif("topic", maxTurns = 1, maxSteps = 20,
      emissionRule = rule, truncateAtChars = 20, includeHumanSeat = false)
    check(validateGraph(g).ok)
    let reg = buildNodeRegistry(deps, g)
    let r = runGraph(g, reg, RunConfig(
      runId: RunId("ld-" & rule),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter())
    ))
    check(r.status == rsCompleted)
    result = r.finalState.getSlot(SlotId("last_act")).get().getStr()

  let admit = oneTurn(EmitAdmit, ("HOLD ON", "pass"))
  check(admit.startsWith("AAAA"))
  check("Second sentence" in admit)

  let trunc = oneTurn(EmitTruncate, ("HOLD ON", "pass"))
  check(trunc == truncateAtSentence(
    "AAAA BBBB CCCC DDDD EEEE FFFF GGGG. Second sentence here.", 20))
  check(not ("Second sentence" in trunc))

  let supp = oneTurn(EmitSuppress, ("OVERRIDE NOW", "pass"))
  check(supp == "OVERRIDE NOW")

  # No interrupt → admit full even under truncate rule
  let full = oneTurn(EmitTruncate, ("pass", "pass"))
  check("Second sentence" in full)

proc humanResponses(): seq[LlmResponse] =
  # Après human timeout : intercept_a, intercept_b, speech (tri NodeId)
  result = @[
    resp("Intent X"),
    resp("pass"),
    resp("pass"),
    resp("Speech body one. Speech body two.")
  ]

proc runHumanWindowAndReplay() =
  let ws = makeTempWorkspace("human")
  defer: removeDir(ws)
  let g = buildLiveDebateMotif("human topic", maxTurns = 1, maxSteps = 24,
    emissionRule = EmitAdmit, includeHumanSeat = true, humanDeadlineMs = 10)
  check(validateGraph(g).ok)
  var hasHuman = false
  for n in g.nodes:
    if n.category == ncHuman:
      hasHuman = true
      check(humanDeadlineMs(n).isSome)
  check(hasHuman)

  proc runWithTimeout(tag: string): RunResult =
    let deps = makeScriptedDeps(ws, humanResponses())
    let box = ClockBox(now: 0)
    let paused = runGraph(g, buildNodeRegistry(deps, g), RunConfig(
      runId: RunId(tag),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter()),
      clock: controllableClock(box)
    ))
    check(paused.status == rsWaiting)
    box.now = 100
    result = runGraph(g, buildNodeRegistry(deps, g), RunConfig(
      runId: RunId(tag),
      executor: sequentialExecutor(),
      channelRouter: some(newChannelRouter()),
      clock: controllableClock(box),
      resumeFrom: paused.lastCheckpoint
    ))

  let done = runWithTimeout("ld-human")
  check(done.status == rsCompleted)
  check(done.finalState.getSlot(SlotId("interrupt_human")).get().getStr() == "pass")

  let a = runWithTimeout("ld-a")
  let b = runWithTimeout("ld-b")
  check(a.status == rsCompleted and b.status == rsCompleted)
  check(toCanonicalJsonString(stateToJson(a.finalState)) ==
        toCanonicalJsonString(stateToJson(b.finalState)))

suite "SI-36 Live debate motif (AC36.1-AC36.4)":
  test "static: validates, floor.log csQueue, cost meta, MotifKind untouched":
    let g = buildLiveDebateMotif("x", maxTurns = 2)
    check(validateGraph(g).ok)
    check(g.meta["motif"].getStr() == "liveDebate")
    check(g.meta["floorLogSemantics"].getStr() == "csQueue")
    check(g.meta["costModel"]["speaker"].getStr() ==
          "one_intent_call_plus_one_speech_call_per_turn")
    var saw = false
    for ch in g.channels:
      if $ch.id == "floor.log":
        saw = true
        check(ch.semantics == csQueue and ch.capacity == 64)
    check(saw)
    # MotifKind remains eight values
    check(ord(high(MotifKind)) - ord(low(MotifKind)) + 1 == 8)

  test "AC36.1 & AC36.2: emission matrix admit/truncate/suppress + truncate determinism":
    runMatrixAndDeterminism()

  test "AC36.3 & AC36.4: human seat deadline window + deterministic replay":
    runHumanWindowAndReplay()
