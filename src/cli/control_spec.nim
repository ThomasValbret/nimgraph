## Spécification déclarative des sous-commandes et options CLI (P1-P4, C2, C5, C6, C9, C12).
import ./control_types

proc buildControlSpec*(policy: ControlPolicy = defaultControlPolicy()): ControlSpec =
  ## Construit la spécification déclarative unique des sous-commandes et options CLI (P1-P4).
  let effectiveCeiling = if policy.maxBudgetCeilingEur > 0.0 and policy.maxBudgetCeilingEur <= DefaultMaxBudgetCeilingEur:
                           policy.maxBudgetCeilingEur
                         else:
                           DefaultMaxBudgetCeilingEur
  let effMinWidth = if policy.minWidth >= 1: policy.minWidth else: 1
  let effMinConc = if policy.minConcurrency >= 1: policy.minConcurrency else: 1

  let runModes = if policy.allowLiveLlm: @["mock", "replay", "gemini", "routed"] else: @["mock", "replay"]
  let demoModes = if policy.allowLiveLlm: @["mock", "gemini"] else: @["mock"]
  let layouts = @["juxtaposed", "stream"]
  let motifs = @["panel", "debate", "devteam"]

  let helpFlag = boolFlag("--help", "Display help", shortName = "-h")
  let jsonFlag = boolFlag("--json", "Emit structured JSON output")
  let noColorFlag = boolFlag("--no-color", "Disable ANSI color escapes", tier = cpBoundedDynamic)
  let layoutFlag = enumFlag("--layout", layouts, "juxtaposed", "Output layout (juxtaposed|stream)", tier = cpBoundedDynamic)
  let widthFlag = intFlag("--width", "<N>", "Render width in display columns", "100", effMinWidth)
  let concFlag = intFlag("--concurrency", "<N>", "Max parallel node workers", "2", effMinConc)
  let budgetFlag = floatFlag("--max-budget-eur", "<F>", "Maximum LLM spend cap in EUR (< 10.0)", 0.0, effectiveCeiling, exclusiveMax = true)
  let promptFlag = strFlag("--prompt", "<text>", "Initial prompt slot value", defaultVal = "Evaluate nimgraph workflow", tier = cpBoundedDynamic)
  let traceFlag = strFlag("--trace", "<out.json>", "Write TraceFile JSON artifact")
  let ckptFlag = strFlag("--checkpoint", "<out.json>", "Write Checkpoint JSON artifact")
  let rolesFlag = strFlag("--roles", "<dir>", "Directory of RoleSpec JSON files")
  let wsFlag = strFlag("--workspace", "<dir>", "Workspace root directory for tools")
  let keysFlag = strFlag("--keys", "<path>", "Path to .keys file for live LLM mode")
  let replayFlag = strFlag("--replay-file", "<path>", "Path to ReplayTrace JSON for --mode replay")
  let resumeFlag = strFlag("--resume", "<checkpoint.json>", "Resume execution from a Checkpoint JSON")
  let resumeFromFlag = strFlag("--resume-from", "<checkpoint.json>", "Alias for --resume")
  let eventSinkFlag = strFlag("--event-sink", "<out.ndjson>", "Write versioned NDJSON EventSink stream")
  let eventsOutFlag = strFlag("--events-out", "<out.ndjson>", "Write versioned NDJSON EventSink stream")
  let eventsAliasFlag = strFlag("--events", "<out.ndjson>", "Alias for --event-sink")
  let interruptFlag = enumFlag("--interrupt-at",
    @["pre_barrier", "post_barrier", "pre_checkpoint", "post_checkpoint", "pre_publish", "post_publish"],
    "", "Interrupt execution at a C4.4 fragility point", tier = cpBoundedDynamic)
  let retriesFlag = enumFlag("--transport-retries", @["enabled", "disabled"], "enabled",
    "Transport retry accounting mode (enabled|disabled)", tier = cpFixed)
  let faultFlag = enumFlag("--inject-fault",
    @["post_send_timeout", "lease_refused", "transport_retry", "event_sink_saturation"],
    "", "Inject deterministic offline test fault", tier = cpHostAttached)
  let faultAliasFlag = enumFlag("--fault-inject",
    @["post_send_timeout", "lease_refused", "transport_retry", "event_sink_saturation"],
    "", "Alias for --inject-fault", tier = cpHostAttached)
  let graphFlag = strFlag("--graph", "<graph.json>", "Path to GraphDef JSON for resume")
  let storeDirFlag = strFlag("--store-dir", "<dir>", "File Store root for activation leases and human inputs (C2, C9)")
  let runIdFlag = strFlag("--run-id", "<id>", "Explicit RunId for Store keys and traces (default cli-run)", tier = cpBoundedDynamic)
  let leaseTtlFlag = intFlag("--lease-ttl-ms", "<N>", "Activation lease TTL in milliseconds", "30000", 1)
  let clockOffsetFlag = intFlag("--clock-offset-ms", "<N>", "Wall-clock offset in milliseconds for lease expiry testing (C2.4)", "0", 0)
  let clockAdvanceFlag = intFlag("--clock-advance-ms", "<N>", "Alias for --clock-offset-ms (C2.4)", "", 0)
  let humanInFlag = strFlag("--human-input", "<input.json>", "Human input JSON {schemaVersion, runId, nodeId, payload} stored under (RunId, NodeId) (C9)")
  let hostConfirmFlag = enumFlag("--host-confirm", @["approve", "deny"], "",
    "Injected host confirmation decision for human nodes (approve|deny) (C9.4)", tier = cpHostAttached)
  let profileFlag = enumFlag("--profile", @["offline", "live"], "offline",
    "Injection profile: offline (deterministic default) or live (wall clock, OS RNG, live transports) (SI-34)",
    tier = cpHostAttached)
  when defined(nimgraphNimagent):
    let adapterFlag = enumFlag("--adapter", @["none", "nimagent", "mock"], "none",
      "Optional nimagent adapter backend (none|nimagent|mock)", tier = cpHostAttached)

  var runFlags: seq[FlagDef] = @[
    rolesFlag,
    enumFlag("--mode", runModes, "mock", "LLM execution mode"),
    layoutFlag,
    widthFlag,
    noColorFlag,
    budgetFlag,
    traceFlag,
    ckptFlag,
    promptFlag,
    concFlag,
    wsFlag,
    replayFlag,
    keysFlag,
    resumeFlag,
    resumeFromFlag,
    eventSinkFlag,
    eventsOutFlag,
    eventsAliasFlag,
    interruptFlag,
    retriesFlag,
    faultFlag,
    faultAliasFlag,
    storeDirFlag,
    runIdFlag,
    leaseTtlFlag,
    clockOffsetFlag,
    clockAdvanceFlag,
    humanInFlag,
    hostConfirmFlag,
    profileFlag
  ]
  if policy.allowLiveLlm:
    runFlags.add(strFlag("--llm-bindings", "<bindings.json>", "Host-attached provider routes", tier = cpHostAttached))
  when defined(nimgraphNimagent):
    runFlags.add(adapterFlag)
  if policy.allowWrite:
    runFlags.add(boolFlag("--allow-write", "Enable workspace file writes", defaultVal = "true", tier = cpHostAttached))
  if policy.allowShell:
    runFlags.add(boolFlag("--allow-shell", "Enable workspace-scoped shell tool", defaultVal = "true", tier = cpHostAttached))
  runFlags.add(jsonFlag)
  runFlags.add(helpFlag)

  var resumeFlags: seq[FlagDef] = @[
    graphFlag,
    rolesFlag,
    enumFlag("--mode", runModes, "mock", "LLM execution mode"),
    layoutFlag,
    widthFlag,
    noColorFlag,
    budgetFlag,
    traceFlag,
    ckptFlag,
    promptFlag,
    concFlag,
    wsFlag,
    replayFlag,
    keysFlag,
    eventSinkFlag,
    eventsOutFlag,
    eventsAliasFlag,
    interruptFlag,
    retriesFlag,
    faultFlag,
    faultAliasFlag,
    storeDirFlag,
    runIdFlag,
    leaseTtlFlag,
    clockOffsetFlag,
    clockAdvanceFlag,
    humanInFlag,
    hostConfirmFlag,
    profileFlag
  ]
  if policy.allowLiveLlm:
    resumeFlags.add(strFlag("--llm-bindings", "<bindings.json>", "Host-attached provider routes", tier = cpHostAttached))
  when defined(nimgraphNimagent):
    resumeFlags.add(adapterFlag)
  if policy.allowWrite:
    resumeFlags.add(boolFlag("--allow-write", "Enable workspace file writes", defaultVal = "true", tier = cpHostAttached))
  if policy.allowShell:
    resumeFlags.add(boolFlag("--allow-shell", "Enable workspace-scoped shell tool", defaultVal = "true", tier = cpHostAttached))
  resumeFlags.add(jsonFlag)
  resumeFlags.add(helpFlag)

  var demoFlags: seq[FlagDef] = @[
    enumFlag("--motif", motifs, "panel", "Built-in demo motif (panel|debate|devteam)"),
    enumFlag("--mode", demoModes, "mock", "LLM execution mode"),
    layoutFlag,
    widthFlag,
    noColorFlag,
    budgetFlag,
    traceFlag,
    ckptFlag,
    promptFlag,
    concFlag,
    wsFlag,
    keysFlag,
    eventSinkFlag,
    eventsOutFlag,
    eventsAliasFlag,
    interruptFlag,
    retriesFlag,
    faultFlag,
    faultAliasFlag,
    jsonFlag,
    helpFlag
  ]

  let allDefs = @[
    SubcommandDef(
      name: "run",
      summary: "Execute a GraphDef JSON",
      positionalHint: "<graph.json>",
      minPositional: 1,
      maxPositional: 1,
      flags: runFlags,
      policyTier: cpHostAttached
    ),
    SubcommandDef(
      name: "resume",
      summary: "Resume a GraphDef from a persisted Checkpoint JSON",
      positionalHint: "<checkpoint.json>",
      minPositional: 1,
      maxPositional: 2,
      flags: resumeFlags,
      policyTier: cpHostAttached
    ),
    SubcommandDef(
      name: "replay",
      summary: "Replay a persisted TraceFile JSON",
      positionalHint: "<trace.json>",
      minPositional: 1,
      maxPositional: 1,
      flags: @[layoutFlag, widthFlag, noColorFlag, jsonFlag, helpFlag],
      policyTier: cpFixed
    ),
    SubcommandDef(
      name: "validate",
      summary: "Validate GraphDef and optional RoleSpec directory",
      positionalHint: "<graph.json>",
      minPositional: 1,
      maxPositional: 1,
      flags: @[rolesFlag, jsonFlag, helpFlag],
      policyTier: cpStatic
    ),
    SubcommandDef(
      name: "inspect",
      summary: "Inspect GraphDef, TraceFile, or Checkpoint JSON",
      positionalHint: "<artifact.json>",
      minPositional: 1,
      maxPositional: 1,
      flags: @[jsonFlag, helpFlag],
      policyTier: cpStatic
    ),
    SubcommandDef(
      name: "nodes",
      summary: "List closed NodeCategory values and 17 canonical tools",
      positionalHint: "",
      minPositional: 0,
      maxPositional: 0,
      flags: @[jsonFlag, helpFlag],
      policyTier: cpStatic
    ),
    SubcommandDef(
      name: "motifs",
      summary: "List the 8 built-in composable motifs",
      positionalHint: "",
      minPositional: 0,
      maxPositional: 0,
      flags: @[jsonFlag, helpFlag],
      policyTier: cpStatic
    ),
    SubcommandDef(
      name: "demo",
      summary: "Run built-in multi-interlocutor / tool showcase",
      positionalHint: "",
      minPositional: 0,
      maxPositional: 0,
      flags: demoFlags,
      policyTier: cpBoundedDynamic
    ),
    SubcommandDef(
      name: "help",
      summary: "Display help",
      positionalHint: "[subcommand]",
      minPositional: 0,
      maxPositional: 1,
      flags: @[helpFlag],
      policyTier: cpStatic
    )
  ]

  var filtered: seq[SubcommandDef] = @[]
  for sc in allDefs:
    if sc.name in policy.allowedCommands:
      filtered.add(sc)

  result = ControlSpec(
    programName: "orch",
    version: CliVersion,
    summary: "nimgraph / orch declarative CLI",
    subcommands: filtered,
    policy: policy
  )

