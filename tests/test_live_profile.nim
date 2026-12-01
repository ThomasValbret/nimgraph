## SI-34 / AC34.1-AC34.4 : profil CLI offline|live, garde budget, ports scriptés, rejeu.
import std/[unittest, json, options, os]
import ../src/core/[ids, types, state, graph, validate, runtime, builder]
import ../src/channels/channels
import ../src/roles/factories
import ../src/llm/types as llmTypes
import ../src/tools/types as toolTypes
import ../src/cli/[live_profile, control, control_spec, control_parse, m8_helpers]
import ../src/adapters/live_ports

proc scriptedRng(seed: uint64): Rng =
  var s = seed
  result = Rng(
    nextInt: proc(bound: int): int {.gcsafe.} =
      if bound <= 0:
        result = 0
      else:
        s = s * 6364136223846793005'u64 + 1'u64
        result = int((s shr 16) mod uint64(bound)),
    nextFloat: proc(): float {.gcsafe.} =
      s = s * 6364136223846793005'u64 + 1'u64
      result = float((s shr 11) and 0x1FFFFF'u64) / float(0x200000'u64)
  )

proc fixedClock(v: int64): Clock =
  result = Clock(nowMs: proc(): int64 {.gcsafe.} = result = v)

proc runAc34() =
  check(normalizeProfileName("") == ProfileOffline)
  check(normalizeProfileName("OFFLINE") == ProfileOffline)
  check(normalizeProfileName("live") == ProfileLive)
  check(normalizeProfileName("nope").len == 0)

  let gBudget = checkLiveBudgetGuard(ProfileLive, false)
  check(gBudget.isSome and gBudget.get().kind == ekBudget and
        gBudget.get().code == LiveBudgetRequiredCode)
  check(checkLiveBudgetGuard(ProfileLive, true).isNone)
  check(checkLiveBudgetGuard(ProfileOffline, false).isNone)

  let clk = fixedClock(42)
  let rng = scriptedRng(7)
  let res = resolveProfilePorts(ProfileLive, 0, clk, rng)
  check(res.ok)
  check(res.ports.profile == ProfileLive)
  check(res.ports.allowLiveWeb)
  check(res.ports.clock.nowMs() == 42)
  check(res.ports.rng.nextInt(10) >= 0)

  let off = resolveProfilePorts(ProfileOffline)
  check(off.ok and off.ports.profile == ProfileOffline and not off.ports.allowLiveWeb)
  check(off.ports.clock.nowMs() == 1)

  let spec = buildControlSpec()
  var saw = false
  for sc in spec.subcommands:
    if sc.name == "run":
      for f in sc.flags:
        if f.name == "--profile":
          saw = true
          check("offline" in f.enumValues and "live" in f.enumValues)
  check(saw)

  let parsed = parseCliArgs(spec, @["run", "g.json", "--profile", "live", "--max-budget-eur", "1.0"])
  check(parsed.ok)
  let m8 = extractM8RunOptions(parsed)
  check(m8.ok and m8.opts.profile == "live")

  var hb = newGraphBuilder("si34_prof", "SI-34 profile", maxSteps = 4)
  hb.addSlot("prompt", stString, defaultValue = %"hi")
  hb.addSlot("out", stString, defaultValue = %"")
  hb.addChannel("ch", csDirect)
  hb.addNode(NodeDef(id: NodeId("start"), category: ncStart))
  hb.addNode(NodeDef(id: NodeId("work"), category: ncMerge, factoryId: FactoryMerge,
    reads: @[SlotId("prompt")], writes: @[SlotId("out")],
    config: %*{"mergeMode": "concat", "outputSlot": "out"}))
  hb.addNode(NodeDef(id: NodeId("end"), category: ncEnd))
  hb.addEdge("e1", "start", "work", mkControl, "ch")
  hb.addEdge("e2", "work", "end", mkControl, "ch")
  let g = hb.build()
  check(validateGraph(g).ok)

  let ports = resolveProfilePorts(ProfileLive, 0, fixedClock(100), scriptedRng(99))
  check(ports.ok)
  let deps = RoleRuntimeDeps(
    llmClient: LlmClient(),
    toolProvider: ToolProvider(),
    roles: @[],
    executor: sequentialExecutor(),
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter()
  )
  let reg = buildNodeRegistry(deps, g)
  let r1 = runGraph(g, reg, RunConfig(
    runId: RunId("si34-r1"),
    channelRouter: some(newChannelRouter()),
    clock: ports.ports.clock,
    rng: ports.ports.rng,
    initialValues: @[(slotId: SlotId("prompt"), value: %"hi")]
  ))
  check(r1.status == rsCompleted)
  let r2 = runGraph(g, reg, RunConfig(
    runId: RunId("si34-r2"),
    channelRouter: some(newChannelRouter()),
    clock: fixedClock(100),
    rng: scriptedRng(99),
    initialValues: @[(slotId: SlotId("prompt"), value: %"hi")]
  ))
  check(r2.status == rsCompleted)
  check(toCanonicalJsonString(stateToJson(r1.finalState)) ==
        toCanonicalJsonString(stateToJson(r2.finalState)))
  check(fileExists("src/adapters/live_ports.nim"))

suite "SI-34 Live profile (AC34.1-AC34.4)":
  test "profile normalize, budget guard, scripted ports, control flag, replay equality":
    runAc34()
