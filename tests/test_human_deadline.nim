## SI-35 / AC35.1-AC35.5 : échéance de porte humaine (horloge scriptée, default/fail, stale, rejeu).
import std/[unittest, json, options]
import ../src/core/[ids, types, state, graph, validate, runtime, payload_schema, builder, human]
import ../src/channels/channels

type
  ClockBox = ref object
    now*: int64

proc controllableClock(box: ClockBox): Clock =
  let b = box
  result = Clock(nowMs: proc(): int64 {.gcsafe.} = result = b.now)

proc fixedClock(v: int64): Clock =
  result = Clock(nowMs: proc(): int64 {.gcsafe.} = result = v)

proc makePort(payload: JsonNode, found = true): Option[HumanInputPort] =
  let pl = payload
  let f = found
  result = some(HumanInputPort(
    poll: proc(runId: RunId, nodeId: NodeId): HumanInputResult {.gcsafe.} =
      discard runId
      discard nodeId
      result = HumanInputResult(found: f, payload: pl, error: none(RuntimeError)),
    confirm: proc(runId: RunId, nodeId: NodeId, payload: JsonNode): HumanConfirmResult {.gcsafe.} =
      discard runId
      discard nodeId
      discard payload
      result = HumanConfirmResult(approved: true, reason: "ok")
  ))

proc buildGateGraph(onTimeout: string, defaultPayload: JsonNode = nil,
                    deadlineMs: int64 = 10, withErrorEdge = false): GraphDef =
  let contractRes = payloadContractFromJson(%*{
    "type": "object",
    "required": {
      "token": {"type": "string", "enum": ["pass", "go"]}
    }
  })
  doAssert contractRes.ok
  var hb = newGraphBuilder("si35_gate", "SI-35 Human Deadline", maxSteps = 8)
  hb.addSlot("decision", stJsonObject)
  hb.addSlot("downstream_ran", stString, defaultValue = %"no")
  hb.addChannel("ch", csDirect)
  hb.addNode(NodeDef(id: NodeId("start"), category: ncStart))
  var cfg = newJObject()
  cfg["outputSlot"] = %"decision"
  cfg["deadlineMs"] = %deadlineMs
  cfg["onTimeout"] = %onTimeout
  if not defaultPayload.isNil:
    cfg["defaultPayload"] = defaultPayload
  hb.addNode(NodeDef(id: NodeId("gate"), category: ncHuman,
    writes: @[SlotId("decision")], config: cfg))
  hb.addNode(NodeDef(id: NodeId("after"), category: ncTool, factoryId: "afterTool",
    reads: @[SlotId("decision")], writes: @[SlotId("downstream_ran")]))
  hb.addNode(NodeDef(id: NodeId("finish"), category: ncEnd))
  if withErrorEdge:
    hb.addNode(NodeDef(id: NodeId("err_end"), category: ncEnd))
  hb.addEdge("e1", "start", "gate", mkControl, "ch")
  hb.addEdge("e2", "gate", "after", mkData, "ch", payloadContract = some(contractRes.contract))
  hb.addEdge("e3", "after", "finish", mkControl, "ch")
  if withErrorEdge:
    hb.addEdge("e_err", "gate", "err_end", mkError, "ch")
  result = hb.build()

proc runAc352() =
  let bad = buildGateGraph("default", defaultPayload = %*{"token": 123})
  let v = validateGraph(bad)
  check(not v.ok)
  var hit = false
  for iss in v.issues:
    if iss.code == HumanDeadlineConfigCode:
      hit = true
  check(hit)

proc runAc351And355() =
  let g = buildGateGraph("default", defaultPayload = %*{"token": "pass"}, deadlineMs = 5)
  check(validateGraph(g).ok)
  let effectBox = new(int)
  effectBox[] = 0
  let reg: NodeRegistry = @[
    ("afterTool", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      inc effectBox[]
      let tok = ctx.stateSnapshot.getSlot(SlotId("decision")).get()["token"].getStr()
      result = NodeOutcome(
        deltas: @[Delta(slotId: SlotId("downstream_ran"), op: doSet, value: %("ran:" & tok))],
        outbound: @[Envelope(schemaVersion: CurrentSchemaVersion, id: "after-fin",
          kind: mkControl, channelId: ChannelId("ch"), fromNode: ctx.node.id,
          toNode: some(NodeId("finish")), payload: newJObject())]
      )
    ))
  ]
  let box = ClockBox(now: 0)
  let paused = runGraph(g, reg, RunConfig(
    runId: RunId("si35-default"),
    channelRouter: some(newChannelRouter()),
    clock: controllableClock(box),
    humanPort: none(HumanInputPort)
  ))
  check(paused.status == rsWaiting)
  check(paused.lastCheckpoint.isSome)
  check(effectBox[] == 0)
  let meta = paused.lastCheckpoint.get().meta
  check(meta.kind == JObject and meta.hasKey("humanWaitStarted"))

  box.now = 100
  let r1 = runGraph(g, reg, RunConfig(
    runId: RunId("si35-default"),
    channelRouter: some(newChannelRouter()),
    clock: controllableClock(box),
    humanPort: none(HumanInputPort),
    resumeFrom: paused.lastCheckpoint
  ))
  check(r1.status == rsCompleted)
  check(effectBox[] == 1)
  check(r1.finalState.getSlot(SlotId("downstream_ran")).get().getStr() == "ran:pass")
  var sawTimeoutReason = false
  for ev in r1.trace.infoEvents:
    if ev.kind == "human_timeout":
      sawTimeoutReason = true
  check(sawTimeoutReason)

  let dec = evaluateHumanGate(g, g.findNode(NodeId("gate")).get(), RunId("x"), 1,
    none(HumanInputPort), fixedClock(10), some(0'i64), false)
  check(dec.state == hgsReady and dec.timedOut and dec.reason == "human_timeout")

  # AC35.5 : deux reprises timeout identiques → états égaux
  effectBox[] = 0
  let boxA = ClockBox(now: 0)
  let pauseA = runGraph(g, reg, RunConfig(runId: RunId("si35-a"), channelRouter: some(newChannelRouter()),
    clock: controllableClock(boxA), humanPort: none(HumanInputPort)))
  boxA.now = 100
  let a = runGraph(g, reg, RunConfig(runId: RunId("si35-a"), channelRouter: some(newChannelRouter()),
    clock: controllableClock(boxA), humanPort: none(HumanInputPort), resumeFrom: pauseA.lastCheckpoint))
  let boxB = ClockBox(now: 0)
  let pauseB = runGraph(g, reg, RunConfig(runId: RunId("si35-b"), channelRouter: some(newChannelRouter()),
    clock: controllableClock(boxB), humanPort: none(HumanInputPort)))
  boxB.now = 100
  let b = runGraph(g, reg, RunConfig(runId: RunId("si35-b"), channelRouter: some(newChannelRouter()),
    clock: controllableClock(boxB), humanPort: none(HumanInputPort), resumeFrom: pauseB.lastCheckpoint))
  check(a.status == rsCompleted and b.status == rsCompleted)
  check(toCanonicalJsonString(stateToJson(a.finalState)) ==
        toCanonicalJsonString(stateToJson(b.finalState)))

proc runAc353() =
  let g = buildGateGraph("fail", deadlineMs = 3, withErrorEdge = true)
  check(validateGraph(g).ok)
  let reg: NodeRegistry = @[
    ("afterTool", NodeRunner(run: proc(ctx: NodeContext): NodeOutcome {.gcsafe.} =
      discard ctx
      result = NodeOutcome()
    ))
  ]
  let box = ClockBox(now: 0)
  let paused = runGraph(g, reg, RunConfig(
    runId: RunId("si35-fail"),
    channelRouter: some(newChannelRouter()),
    clock: controllableClock(box),
    humanPort: none(HumanInputPort)
  ))
  check(paused.status == rsWaiting)
  box.now = 50
  let r = runGraph(g, reg, RunConfig(
    runId: RunId("si35-fail"),
    channelRouter: some(newChannelRouter()),
    clock: controllableClock(box),
    humanPort: none(HumanInputPort),
    resumeFrom: paused.lastCheckpoint
  ))
  check(r.status == rsFailed)
  check(r.error.isSome)
  check(r.error.get().kind == ekTimeout)
  check(r.error.get().code == HumanTimeoutCode)

proc runAc354() =
  let g = buildGateGraph("default", defaultPayload = %*{"token": "pass"}, deadlineMs = 5)
  let node = g.findNode(NodeId("gate")).get()
  let late = makePort(%*{"token": "go"})
  let stale = evaluateHumanGate(g, node, RunId("si35-stale"), 2, late,
    fixedClock(100), none(int64), alreadyResolved = true)
  check(stale.state == hgsStale)
  check(stale.error.isSome and stale.error.get().kind == ekStale)
  check(stale.error.get().code == HumanStaleCode)

suite "SI-35 Human gate deadline (AC35.1-AC35.5)":
  test "AC35.2: non-conforming defaultPayload refused at graph construction":
    runAc352()
  test "AC35.1 & AC35.5: scripted clock default timeout ready + deterministic replay":
    runAc351And355()
  test "AC35.3: onTimeout=fail yields ekTimeout":
    runAc353()
  test "AC35.4: late input after resolution is ekStale without effect":
    runAc354()
