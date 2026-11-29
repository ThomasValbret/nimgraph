## Routeur principal de la CLI `orch` / `nimgraph` (P1-P6, R3, R28, R37, R38).
import std/[options, os, strutils]
import ../llm/keys
import ./[control, runner, commands_cli, replay_cli]

export control, runner, commands_cli, replay_cli

proc preScanWorkspaceAndKeys(spec: ControlSpec, args: seq[string]): tuple[workspaces: seq[string], keysPaths: seq[string]] =
  var workspaces: seq[string] = @[]
  var keysPaths: seq[string] = @[]
  if args.len == 0:
    result = (workspaces, keysPaths)
    return

  var scOpt = none(SubcommandDef)
  if not args[0].startsWith("-"):
    let subRes = findSubcommand(spec, args[0])
    if subRes.found:
      scOpt = some(subRes.def)

  var i = if scOpt.isSome: 1 else: 0
  while i < args.len:
    let tok = args[i]
    if tok == "--help" or tok == "-h":
      i = i + 1
      continue
    if tok.startsWith("-") and tok != "-":
      let eqIdx = tok.find('=')
      let flagKey = if eqIdx >= 0: tok[0 ..< eqIdx] else: tok
      if eqIdx >= 0:
        let valPart = tok[eqIdx + 1 .. ^1]
        if flagKey == "--workspace" and valPart.len > 0:
          workspaces.add(valPart)
        elif flagKey == "--keys" and valPart.len > 0:
          keysPaths.add(valPart)
        i = i + 1
        continue
      if flagKey == "--workspace":
        if i + 1 < args.len:
          workspaces.add(args[i + 1])
          i = i + 2
        else:
          i = i + 1
        continue
      if flagKey == "--keys":
        if i + 1 < args.len:
          keysPaths.add(args[i + 1])
          i = i + 2
        else:
          i = i + 1
        continue
      if scOpt.isSome:
        let flagLookup = findFlag(scOpt.get(), flagKey)
        if flagLookup.found:
          if flagLookup.def.kind == fkBool:
            i = i + 1
          else:
            # Sauter la valeur du drapeau pour éviter qu'un argument (ex. --prompt --keys) n'écrase --keys/--workspace
            i = i + 2
          continue
    i = i + 1
  result = (workspaces, keysPaths)

proc cliExecute*(args: seq[string], policy: ControlPolicy = defaultControlPolicy(),
                 noColorEnv: string = ""): CliExecResult =
  ## Exécute une invocation CLI complète de manière testable sans effet de bord sur stdout/stderr.
  let spec = buildControlSpec(policy)
  let (preWsList, preKeysList) = preScanWorkspaceAndKeys(spec, args)
  let effWsList = if preWsList.len > 0: preWsList else: @[getCurrentDir()]
  let secrets = collectRedactionSecrets(effWsList, preKeysList)
  let parsed = parseCliArgs(spec, args)

  if not parsed.ok:
    result = CliExecResult(
      exitCode: parsed.exitCode,
      stderrText: redactSecrets(parsed.error, secrets)
    )
    return

  if parsed.showHelp:
    result = CliExecResult(
      exitCode: 0,
      stdoutText: renderHelp(spec, parsed.helpTarget)
    )
    return

  let jsonOut = getFlagBool(parsed, "--json", false)
  let effNoColorEnv = if noColorEnv.len > 0: noColorEnv else: getEnv("NO_COLOR", "")

  var res: CliExecResult
  case parsed.subcommand
  of "nodes":
    res = executeNodesCommand(jsonOutput = jsonOut)
  of "motifs":
    res = executeMotifsCommand(jsonOutput = jsonOut)
  of "validate":
    res = executeValidateCommand(
      graphPath = parsed.positionals[0],
      rolesDir = getFlagStr(parsed, "--roles"),
      hasRolesFlag = hasFlag(parsed, "--roles"),
      jsonOutput = jsonOut,
      extraSecrets = secrets
    )
  of "inspect":
    res = executeInspectCommand(
      artifactPath = parsed.positionals[0],
      jsonOutput = jsonOut,
      extraSecrets = secrets
    )
  of "replay":
    res = executeReplayCommand(
      tracePath = parsed.positionals[0],
      layout = getFlagStr(parsed, "--layout", "juxtaposed"),
      width = getFlagInt(parsed, "--width", 100),
      noColor = getFlagBool(parsed, "--no-color", false),
      jsonOutput = jsonOut,
      noColorEnv = effNoColorEnv,
      extraSecrets = secrets
    )
  of "run":
    res = executeRunCommand(parsed, policy, noColorEnv = effNoColorEnv, extraSecrets = secrets)
  of "resume":
    res = executeResumeCommand(parsed, policy, noColorEnv = effNoColorEnv, extraSecrets = secrets)
  of "demo":
    res = executeDemoCommand(parsed, policy, noColorEnv = effNoColorEnv, extraSecrets = secrets)
  else:
    res = CliExecResult(exitCode: 2, stderrText: "Unknown subcommand: " & parsed.subcommand)

  res.stdoutText = redactSecrets(res.stdoutText, secrets)
  res.stderrText = redactSecrets(res.stderrText, secrets)
  result = res

proc cliRun*(args: seq[string], policy: ControlPolicy = defaultControlPolicy()): int =
  ## Exécute la CLI sur une liste d'arguments, écrit sur stdout/stderr et retourne le code de sortie.
  let res = cliExecute(args, policy)
  if res.stdoutText.len > 0:
    stdout.writeLine(res.stdoutText.strip(leading = false, trailing = true, chars = {'\n'}))
  if res.stderrText.len > 0:
    stderr.writeLine(res.stderrText.strip(leading = false, trailing = true, chars = {'\n'}))
  result = res.exitCode

proc cliMain*(): int =
  ## Point d'entrée principal lisant commandLineParams() (P5).
  result = cliRun(commandLineParams())
