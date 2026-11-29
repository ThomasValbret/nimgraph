# C11.3 justification: legacy monolithic module pending phased decomposition; kept intact for v1/Phase-2 parity.
## Surface de contrôle déclarative et politique d'exécution CLI (P1-P6, D7, I1).
import std/[strutils, tables, math]

const
  CliVersion* = "0.1.0"
  DefaultMaxBudgetCeilingEur* = 10.0

type
  PolicyTier* = enum
    cpStatic = "static"
    cpFixed = "fixed"
    cpBoundedDynamic = "bounded_dynamic"
    cpHostAttached = "host_attached"

  FlagKind* = enum
    fkBool = "bool"
    fkString = "string"
    fkInt = "int"
    fkFloat = "float"
    fkEnum = "enum"

  FlagDef* = object
    name*: string
    shortName*: string
    kind*: FlagKind
    policyTier*: PolicyTier
    enumValues*: seq[string]
    hasMinInt*: bool
    minInt*: int
    hasMaxInt*: bool
    maxInt*: int
    hasMinFloat*: bool
    minFloat*: float
    hasMaxFloat*: bool
    maxFloat*: float
    exclusiveMaxFloat*: bool
    defaultVal*: string
    valueHint*: string
    description*: string

  SubcommandDef* = object
    name*: string
    summary*: string
    positionalHint*: string
    minPositional*: int
    maxPositional*: int
    flags*: seq[FlagDef]
    policyTier*: PolicyTier

  ControlPolicy* = object
    allowedCommands*: seq[string]
    allowWrite*: bool
    allowShell*: bool
    allowLiveLlm*: bool
    allowLiveWeb*: bool
    maxBudgetCeilingEur*: float
    minWidth*: int
    minConcurrency*: int

  ControlSpec* = object
    programName*: string
    version*: string
    summary*: string
    subcommands*: seq[SubcommandDef]
    policy*: ControlPolicy

  ParsedCommand* = object
    ok*: bool
    exitCode*: int
    showHelp*: bool
    helpTarget*: string
    subcommand*: string
    positionals*: seq[string]
    flags*: OrderedTable[string, string]
    error*: string

proc defaultControlPolicy*(): ControlPolicy =
  ## Retourne la politique CLI par défaut avec garde budgétaire < 10 EUR et confinement workspace (P2-P4).
  result = ControlPolicy(
    allowedCommands: @["run", "resume", "replay", "validate", "inspect", "nodes", "motifs", "demo", "help"],
    allowWrite: true,
    allowShell: true,
    allowLiveLlm: true,
    allowLiveWeb: false,
    maxBudgetCeilingEur: DefaultMaxBudgetCeilingEur,
    minWidth: 1,
    minConcurrency: 1
  )

proc boolFlag(name, desc: string; shortName = ""; defaultVal = "false"; tier = cpStatic): FlagDef =
  result = FlagDef(
    name: name,
    shortName: shortName,
    kind: fkBool,
    policyTier: tier,
    defaultVal: defaultVal,
    description: desc
  )

proc strFlag(name, hint, desc: string; defaultVal = ""; tier = cpHostAttached): FlagDef =
  result = FlagDef(
    name: name,
    kind: fkString,
    policyTier: tier,
    defaultVal: defaultVal,
    valueHint: hint,
    description: desc
  )

proc enumFlag(name: string, values: seq[string], defaultVal, desc: string; tier = cpFixed): FlagDef =
  result = FlagDef(
    name: name,
    kind: fkEnum,
    policyTier: tier,
    enumValues: values,
    defaultVal: defaultVal,
    valueHint: values.join("|"),
    description: desc
  )

proc intFlag(name, hint, desc, defaultVal: string; minVal: int; tier = cpBoundedDynamic): FlagDef =
  result = FlagDef(
    name: name,
    kind: fkInt,
    policyTier: tier,
    hasMinInt: true,
    minInt: minVal,
    defaultVal: defaultVal,
    valueHint: hint,
    description: desc
  )

proc floatFlag(name, hint, desc: string; minVal, maxVal: float;
               exclusiveMax = true; tier = cpBoundedDynamic): FlagDef =
  result = FlagDef(
    name: name,
    kind: fkFloat,
    policyTier: tier,
    hasMinFloat: true,
    minFloat: minVal,
    hasMaxFloat: true,
    maxFloat: maxVal,
    exclusiveMaxFloat: exclusiveMax,
    valueHint: hint,
    description: desc
  )

proc buildControlSpec*(policy: ControlPolicy = defaultControlPolicy()): ControlSpec =
  ## Construit la spécification déclarative unique des sous-commandes et options CLI (P1-P4).
  let effectiveCeiling = if policy.maxBudgetCeilingEur > 0.0 and policy.maxBudgetCeilingEur <= DefaultMaxBudgetCeilingEur:
                           policy.maxBudgetCeilingEur
                         else:
                           DefaultMaxBudgetCeilingEur
  let effMinWidth = if policy.minWidth >= 1: policy.minWidth else: 1
  let effMinConc = if policy.minConcurrency >= 1: policy.minConcurrency else: 1

  let runModes = if policy.allowLiveLlm: @["mock", "replay", "gemini"] else: @["mock", "replay"]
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
    hostConfirmFlag
  ]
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
    hostConfirmFlag
  ]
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

proc findSubcommand*(spec: ControlSpec, name: string): tuple[found: bool, def: SubcommandDef] =
  ## Recherche une définition de sous-commande dans ControlSpec.
  for sc in spec.subcommands:
    if sc.name == name:
      result = (true, sc)
      return
  result = (false, SubcommandDef())

proc findFlag*(sc: SubcommandDef, rawName: string): tuple[found: bool, def: FlagDef] =
  ## Recherche une définition de drapeau dans une sous-commande.
  for f in sc.flags:
    if f.name == rawName or (f.shortName.len > 0 and f.shortName == rawName):
      result = (true, f)
      return
  result = (false, FlagDef())

proc formatFlagSignature(f: FlagDef): string =
  var sig = f.name
  if f.shortName.len > 0:
    sig = sig & ", " & f.shortName
  if f.kind != fkBool and f.valueHint.len > 0:
    sig = sig & " " & f.valueHint
  result = sig

proc renderHelp*(spec: ControlSpec, subcommand: string = ""): string =
  ## Génère le texte d'aide déterministe directement depuis ControlSpec (P1).
  if subcommand.len > 0:
    let found = findSubcommand(spec, subcommand)
    if not found.found:
      result = ""
      return
    let sc = found.def
    var lines: seq[string] = @[]
    var usage = "Usage: " & spec.programName & " " & sc.name
    if sc.positionalHint.len > 0:
      usage = usage & " " & sc.positionalHint
    var optParts: seq[string] = @[]
    for f in sc.flags:
      if f.name != "--help":
        optParts.add("[" & formatFlagSignature(f) & "]")
    if optParts.len > 0:
      usage = usage & " " & optParts.join(" ")
    lines.add(usage)
    lines.add("")
    lines.add(sc.summary)
    if sc.flags.len > 0:
      lines.add("")
      lines.add("Options:")
      for f in sc.flags:
        var detail = f.description
        if f.defaultVal.len > 0 and f.kind != fkBool:
          detail = detail & " (default: " & f.defaultVal & ")"
        if f.kind == fkInt and f.hasMinInt:
          detail = detail & " [>= " & $f.minInt & "]"
        elif f.kind == fkFloat and f.hasMinFloat and f.hasMaxFloat:
          let op = if f.exclusiveMaxFloat: "<" else: "<="
          detail = detail & " [" & $f.minFloat & " .. " & op & " " & $f.maxFloat & "]"
        lines.add("  " & formatFlagSignature(f) & "  " & detail)
    result = lines.join("\n") & "\n"
    return

  var lines: seq[string] = @[]
  lines.add(spec.summary & " v" & spec.version)
  lines.add("Usage:")
  lines.add("  " & spec.programName & " <command> [options]")
  lines.add("  nimgraph <command> [options]")
  lines.add("")
  lines.add("Commands:")
  for sc in spec.subcommands:
    let padLen = max(2, 11 - sc.name.len)
    lines.add("  " & sc.name & repeat(' ', padLen) & sc.summary)
  result = lines.join("\n") & "\n"

proc failParse(msg: string): ParsedCommand =
  result = ParsedCommand(
    ok: false,
    exitCode: 2,
    showHelp: false,
    flags: initOrderedTable[string, string](),
    error: msg
  )

proc validateAndStoreFlag(f: FlagDef, rawVal: string, hasExplicitVal: bool,
                          flagsOut: var OrderedTable[string, string]): string =
  case f.kind
  of fkBool:
    if not hasExplicitVal:
      flagsOut[f.name] = "true"
    else:
      let low = rawVal.toLowerAscii()
      if low in ["true", "1", "yes"]:
        flagsOut[f.name] = "true"
      elif low in ["false", "0", "no"]:
        flagsOut[f.name] = "false"
      else:
        result = "Invalid boolean for " & f.name & ": '" & rawVal & "'"
        return
  of fkString:
    flagsOut[f.name] = rawVal
  of fkEnum:
    var accepted = rawVal in f.enumValues
    if (not accepted) and (f.name == "--inject-fault" or f.name == "--fault-inject" or f.name == "--interrupt-at"):
      let colonIdx = rawVal.find(':')
      if colonIdx > 0:
        let pt = rawVal[0 ..< colonIdx]
        let nid = rawVal[colonIdx + 1 .. ^1].strip()
        if nid.len > 0 and pt in ["pre_barrier", "post_barrier", "pre_checkpoint",
                                  "post_checkpoint", "pre_publish", "post_publish"]:
          accepted = true
        elif f.name == "--inject-fault" or f.name == "--fault-inject":
          if pt == "post_send_timeout" and nid.len > 0:
            accepted = true
          elif pt == "slow_provider" and nid.len > 0:
            try:
              if parseInt(nid) >= 1:
                accepted = true
            except ValueError:
              discard
          elif pt == "stale_publish" and nid.startsWith("epoch="):
            let epStr = nid[6 .. ^1].strip()
            if epStr.len > 0:
              try:
                if parseBiggestInt(epStr) >= 1'i64:
                  accepted = true
              except ValueError:
                discard
    if not accepted:
      result = "Invalid " & f.name & " '" & rawVal & "'; expected " & f.enumValues.join("|")
      return
    flagsOut[f.name] = rawVal
  of fkInt:
    var iv = 0
    try:
      iv = parseInt(rawVal)
    except ValueError:
      result = "Invalid integer for " & f.name & ": '" & rawVal & "'"
      return
    if f.hasMinInt and iv < f.minInt:
      result = f.name & " must be >= " & $f.minInt & ", got " & $iv
      return
    if f.hasMaxInt and iv > f.maxInt:
      result = f.name & " must be <= " & $f.maxInt & ", got " & $iv
      return
    flagsOut[f.name] = $iv
  of fkFloat:
    var fv = 0.0
    try:
      fv = parseFloat(rawVal)
    except ValueError:
      result = "Invalid float for " & f.name & ": '" & rawVal & "'"
      return
    let cls = classify(fv)
    if cls in {fcNan, fcInf, fcNegInf}:
      result = "Invalid non-finite float for " & f.name & ": '" & rawVal & "'"
      return
    if f.hasMinFloat and fv < f.minFloat:
      result = f.name & " must be >= " & $f.minFloat & ", got " & rawVal
      return
    if f.hasMaxFloat:
      if f.exclusiveMaxFloat and fv >= f.maxFloat:
        result = f.name & " must be < " & $f.maxFloat & ", got " & rawVal
        return
      if not f.exclusiveMaxFloat and fv > f.maxFloat:
        result = f.name & " must be <= " & $f.maxFloat & ", got " & rawVal
        return
    flagsOut[f.name] = rawVal
  result = ""

proc parseCliArgs*(spec: ControlSpec, args: seq[string]): ParsedCommand =
  ## Parse et valide les arguments CLI contre ControlSpec en échouant avec code 2 (P1, P3, P5).
  var flagsOut = initOrderedTable[string, string]()
  if args.len == 0:
    result = ParsedCommand(
      ok: true,
      exitCode: 0,
      showHelp: true,
      helpTarget: "",
      flags: flagsOut
    )
    return

  if args[0] == "--help" or args[0] == "-h" or args[0].startsWith("--help=") or args[0].startsWith("-h="):
    var topHelp = true
    if args[0].contains('='):
      let eqIdx = args[0].find('=')
      let flagKey = args[0][0 ..< eqIdx]
      let valPart = args[0][eqIdx + 1 .. ^1]
      let low = valPart.toLowerAscii()
      if low in ["true", "1", "yes"]:
        topHelp = true
      elif low in ["false", "0", "no"]:
        topHelp = false
      else:
        result = failParse("Invalid boolean for " & flagKey & ": '" & valPart & "'")
        return
    if not topHelp:
      result = failParse("Unknown flag or missing subcommand: " & args[0])
      return
    var helpPos: seq[string] = @[]
    for idx in 1 ..< args.len:
      let tok = args[idx]
      if tok.startsWith("-"):
        result = failParse("Unknown flag: " & tok)
        return
      helpPos.add(tok)
    if helpPos.len > 1:
      result = failParse("Usage error: too many arguments for help")
      return
    var target = ""
    if helpPos.len == 1:
      target = helpPos[0]
      if not findSubcommand(spec, target).found:
        result = failParse("Unknown subcommand in help: " & target)
        return
    result = ParsedCommand(
      ok: true,
      exitCode: 0,
      showHelp: true,
      helpTarget: target,
      flags: flagsOut
    )
    return

  if args[0].startsWith("-"):
    result = failParse("Unknown flag or missing subcommand: " & args[0])
    return

  let subName = args[0]
  let foundSub = findSubcommand(spec, subName)
  if not foundSub.found:
    result = failParse("Unknown subcommand: " & subName)
    return
  let sc = foundSub.def

  for f in sc.flags:
    if f.defaultVal.len > 0:
      flagsOut[f.name] = f.defaultVal

  var pos: seq[string] = @[]
  var wantHelp = false
  var i = 1
  while i < args.len:
    let tok = args[i]
    if tok == "--help" or tok == "-h":
      flagsOut["--help"] = "true"
      wantHelp = true
      i = i + 1
      continue

    if tok.startsWith("--"):
      let eqIdx = tok.find('=')
      let flagKey = if eqIdx >= 0: tok[0 ..< eqIdx] else: tok
      let flagLookup = findFlag(sc, flagKey)
      if not flagLookup.found:
        result = failParse("Unknown flag: " & flagKey)
        return
      let f = flagLookup.def
      if eqIdx >= 0:
        let valPart = tok[eqIdx + 1 .. ^1]
        if f.kind != fkBool and valPart.len == 0:
          result = failParse("Flag " & flagKey & " requires a non-empty value")
          return
        let err = validateAndStoreFlag(f, valPart, hasExplicitVal = true, flagsOut)
        if err.len > 0:
          result = failParse(err)
          return
        if f.name == "--help":
          wantHelp = (flagsOut["--help"] == "true")
        i = i + 1
      elif f.kind == fkBool:
        let err = validateAndStoreFlag(f, "true", hasExplicitVal = false, flagsOut)
        if err.len > 0:
          result = failParse(err)
          return
        if f.name == "--help":
          wantHelp = true
        i = i + 1
      else:
        if i + 1 >= args.len:
          result = failParse("Flag " & flagKey & " requires a value")
          return
        let valPart = args[i + 1]
        let err = validateAndStoreFlag(f, valPart, hasExplicitVal = true, flagsOut)
        if err.len > 0:
          result = failParse(err)
          return
        i = i + 2
    elif tok.startsWith("-") and tok != "-":
      let eqIdx = tok.find('=')
      let flagKey = if eqIdx >= 0: tok[0 ..< eqIdx] else: tok
      let flagLookup = findFlag(sc, flagKey)
      if not flagLookup.found:
        result = failParse("Unknown flag: " & flagKey)
        return
      let f = flagLookup.def
      if eqIdx >= 0:
        let valPart = tok[eqIdx + 1 .. ^1]
        if f.kind != fkBool and valPart.len == 0:
          result = failParse("Flag " & flagKey & " requires a non-empty value")
          return
        let err = validateAndStoreFlag(f, valPart, hasExplicitVal = true, flagsOut)
        if err.len > 0:
          result = failParse(err)
          return
        if f.name == "--help":
          wantHelp = (flagsOut["--help"] == "true")
        i = i + 1
      elif f.kind == fkBool:
        let err = validateAndStoreFlag(f, "true", hasExplicitVal = false, flagsOut)
        if err.len > 0:
          result = failParse(err)
          return
        if f.name == "--help":
          wantHelp = true
        i = i + 1
      else:
        if i + 1 >= args.len:
          result = failParse("Flag " & flagKey & " requires a value")
          return
        let valPart = args[i + 1]
        let err = validateAndStoreFlag(f, valPart, hasExplicitVal = true, flagsOut)
        if err.len > 0:
          result = failParse(err)
          return
        i = i + 2
    else:
      pos.add(tok)
      i = i + 1

  if wantHelp:
    result = ParsedCommand(
      ok: true,
      exitCode: 0,
      showHelp: true,
      helpTarget: subName,
      subcommand: subName,
      positionals: pos,
      flags: flagsOut
    )
    return

  if subName == "help":
    if pos.len > 1:
      result = failParse("Usage error: too many arguments for help")
      return
    var target = ""
    if pos.len == 1:
      target = pos[0]
      if not findSubcommand(spec, target).found:
        result = failParse("Unknown subcommand in help: " & target)
        return
    result = ParsedCommand(
      ok: true,
      exitCode: 0,
      showHelp: true,
      helpTarget: target,
      subcommand: "help",
      positionals: pos,
      flags: flagsOut
    )
    return

  if pos.len < sc.minPositional:
    result = failParse("Usage error: " & sc.name & " requires " & sc.positionalHint)
    return
  if pos.len > sc.maxPositional:
    result = failParse("Unexpected positional arguments for " & sc.name & ": " & pos.join(" "))
    return

  result = ParsedCommand(
    ok: true,
    exitCode: 0,
    showHelp: false,
    subcommand: subName,
    positionals: pos,
    flags: flagsOut
  )

proc hasFlag*(cmd: ParsedCommand, name: string): bool =
  ## Indique si un drapeau a été explicitement fourni ou initialisé dans ParsedCommand.
  result = cmd.flags.hasKey(name)

proc getFlagStr*(cmd: ParsedCommand, name: string, defaultVal = ""): string =
  ## Lit la valeur textuelle d'un drapeau CLI.
  if cmd.flags.hasKey(name):
    result = cmd.flags[name]
  else:
    result = defaultVal

proc getFlagBool*(cmd: ParsedCommand, name: string, defaultVal = false): bool =
  ## Lit la valeur booléenne d'un drapeau CLI.
  if cmd.flags.hasKey(name):
    result = cmd.flags[name].toLowerAscii() in ["true", "1", "yes"]
  else:
    result = defaultVal

proc getFlagInt*(cmd: ParsedCommand, name: string, defaultVal = 0): int =
  ## Lit la valeur entière d'un drapeau CLI.
  if cmd.flags.hasKey(name):
    try:
      result = parseInt(cmd.flags[name])
    except ValueError:
      result = defaultVal
  else:
    result = defaultVal

proc getFlagFloat*(cmd: ParsedCommand, name: string, defaultVal = 0.0): float =
  ## Lit la valeur flottante d'un drapeau CLI.
  if cmd.flags.hasKey(name):
    try:
      result = parseFloat(cmd.flags[name])
    except ValueError:
      result = defaultVal
  else:
    result = defaultVal
