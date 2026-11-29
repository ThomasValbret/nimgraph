## Recherche, aide et analyse des arguments CLI selon ControlSpec (P1-P6, D7).
import std/[strutils, tables, math]
import ./control_types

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

