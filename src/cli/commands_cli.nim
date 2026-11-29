## Sous-commandes CLI : nodes, motifs, validate, inspect, run, resume et demo (I2, V1-V8, C4, C6, C8, C11.1).
import std/[json, os, strutils]
import ../core/types
import ../llm/[keys, budget]
import ../motifs/motifs
import ./[control, m8_helpers, events_cli, m9_helpers, runner]

proc executeNodesCommand*(jsonOutput: bool = false): CliExecResult =
  ## Exécute la sous-commande `nodes` listant NodeCategory et les 17 outils canoniques.
  if jsonOutput:
    var cats = newJArray()
    for c in CanonicalNodeCategoryNames:
      cats.add(%c)
    var tools = newJArray()
    for t in CanonicalTools:
      tools.add(%t)
    let payload = canonicalJson(%*{
      "nodeCategories": cats,
      "tools": tools
    })
    result = CliExecResult(exitCode: 0, stdoutText: toCanonicalJsonString(payload, prettyMode = true))
    return
  var lines: seq[string] = @[]
  lines.add("NodeCategories: " & CanonicalNodeCategoryNames.join(", "))
  lines.add("Tools (" & $CanonicalTools.len & "): " & CanonicalTools.join(", "))
  result = CliExecResult(exitCode: 0, stdoutText: lines.join("\n"))

proc executeMotifsCommand*(jsonOutput: bool = false): CliExecResult =
  ## Exécute la sous-commande `motifs` listant les 8 motifs canoniques (SPEC 10).
  let infos = listMotifs()
  if jsonOutput:
    var arr = newJArray()
    for m in infos:
      arr.add(%*{"name": m.name, "description": m.description, "hasCycles": m.hasCycles})
    result = CliExecResult(exitCode: 0, stdoutText: toCanonicalJsonString(canonicalJson(%*{"motifs": arr}), prettyMode = true))
    return
  var names: seq[string] = @[]
  for m in infos:
    names.add(m.name)
  result = CliExecResult(
    exitCode: 0,
    stdoutText: "Motifs (" & $names.len & "): " & names.join(", ")
  )

proc executeValidateCommand*(graphPath: string, rolesDir: string,
                             hasRolesFlag: bool, jsonOutput: bool = false,
                             extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `validate` en mode fermé (I2, V1-V8).
  let secrets = mergeSecretLists(collectRedactionSecrets(getCurrentDir()), extraSecrets)
  let loadRes = loadAndParseJson(graphPath, "GraphDef")
  if not loadRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))
    return

  let normRes = normalizeGraphJson(loadRes.doc)
  if not normRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(normRes.error, secrets))
    return

  let roleRes = resolveRoles(normRes.graph, rolesDir, hasRolesFlag, getAppDir())
  if not roleRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(roleRes.error, secrets))
    return

  if jsonOutput:
    let payload = canonicalJson(%*{
      "valid": true,
      "schemaVersion": normRes.graph.schemaVersion,
      "id": normRes.graph.id,
      "nodes": normRes.graph.nodes.len,
      "edges": normRes.graph.edges.len
    })
    result = CliExecResult(exitCode: 0, stdoutText: redactSecrets(toCanonicalJsonString(payload, prettyMode = true), secrets))
    return

  result = CliExecResult(
    exitCode: 0,
    stdoutText: redactSecrets(
      "VALID schemaVersion=" & normRes.graph.schemaVersion &
      " id=" & normRes.graph.id &
      " nodes=" & $normRes.graph.nodes.len &
      " edges=" & $normRes.graph.edges.len,
      secrets
    )
  )

proc executeInspectCommand*(artifactPath: string, jsonOutput: bool = false,
                            extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `inspect` sur un GraphDef, TraceFile, Checkpoint JSON ou flux NDJSON (I2, C4, C6).
  let secrets = mergeSecretLists(collectRedactionSecrets(getCurrentDir()), extraSecrets)
  let m8Ins = inspectArtifactM8(artifactPath, jsonOutput, secrets)
  if m8Ins.handled:
    result = CliExecResult(exitCode: m8Ins.exitCode, stdoutText: m8Ins.stdoutText, stderrText: m8Ins.stderrText)
    return
  let loadRes = loadAndParseJson(artifactPath, "Artifact")
  if not loadRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))
    return

  let doc = loadRes.doc
  let sv = doc["schemaVersion"].getStr()
  var artKind = ""
  var summary = ""

  if doc.hasKey("nodes") and doc["nodes"].kind == JArray and doc.hasKey("edges") and doc["edges"].kind == JArray:
    artKind = "GraphDef"
    summary = "nodes=" & $doc["nodes"].len & " edges=" & $doc["edges"].len
  elif (doc.hasKey("events") or doc.hasKey("infoEvents")) and doc.hasKey("finalState"):
    artKind = "TraceFile"
    let evLen = if doc.hasKey("events") and doc["events"].kind == JArray: doc["events"].len
                elif doc.hasKey("infoEvents") and doc["infoEvents"].kind == JArray: doc["infoEvents"].len
                else: 0
    let st = if doc.hasKey("status") and doc["status"].kind == JString: doc["status"].getStr() else: "unknown"
    summary = "events=" & $evLen & " status=" & st
  elif (doc.hasKey("completedNodes") or doc.hasKey("readyNodes")) and doc.hasKey("state"):
    artKind = "Checkpoint"
    let chk = validateCheckpointDocForInspect(doc)
    if not chk.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(chk.error, secrets))
      return
    summary = chk.summary
  else:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets("Unknown persisted artifact structure: " & artifactPath, secrets))
    return

  if jsonOutput:
    let payload = inspectGraphJsonPayload(
      artKind, sv, summary, doc,
      proc(d: JsonNode): tuple[ok: bool, graph: GraphDef, error: string] =
        let r = normalizeGraphJson(d)
        result = (r.ok, r.graph, r.error)
    )
    result = CliExecResult(exitCode: 0, stdoutText: redactSecrets(toCanonicalJsonString(payload, prettyMode = true), secrets))
    return

  result = CliExecResult(
    exitCode: 0,
    stdoutText: redactSecrets("Artifact: " & artKind & " schemaVersion=" & sv & " " & summary, secrets)
  )

proc executeRunCommand*(cmd: ParsedCommand, policy: ControlPolicy,
                        noColorEnv: string = "",
                        extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `run` sur un fichier GraphDef JSON.
  let wsRoot = if hasFlag(cmd, "--workspace"): getFlagStr(cmd, "--workspace") else: getCurrentDir()
  let keysPath = getFlagStr(cmd, "--keys")
  let secrets = mergeSecretLists(collectRedactionSecrets(wsRoot, keysPath), extraSecrets)
  var m8Res = extractM8RunOptions(cmd)
  if not m8Res.ok:
    result = CliExecResult(exitCode: 2, stderrText: redactSecrets(m8Res.error, secrets))
    return
  let evAliasErr = applyM9EventAliasFlag(cmd, m8Res.opts)
  if evAliasErr.len > 0:
    result = CliExecResult(exitCode: 2, stderrText: redactSecrets(evAliasErr, secrets))
    return
  let graphPath = cmd.positionals[0]
  let loadRes = loadAndParseJson(graphPath, "GraphDef")
  if not loadRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))
    return

  let normRes = normalizeGraphJson(loadRes.doc)
  if not normRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(normRes.error, secrets))
    return

  let hasRoles = hasFlag(cmd, "--roles")
  let rolesDir = getFlagStr(cmd, "--roles")
  let roleRes = resolveRoles(normRes.graph, rolesDir, hasRoles, getAppDir(), isDemo = false)
  if not roleRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(roleRes.error, secrets))
    return

  let allowWrite = if policy.allowWrite: getFlagBool(cmd, "--allow-write", true) else: false
  let allowShell = if policy.allowShell: getFlagBool(cmd, "--allow-shell", true) else: false

  result = executeNormalizedGraph(
    g = normRes.graph,
    roles = roleRes.roles,
    mode = getFlagStr(cmd, "--mode", "mock"),
    layout = getFlagStr(cmd, "--layout", "juxtaposed"),
    width = getFlagInt(cmd, "--width", 100),
    noColor = getFlagBool(cmd, "--no-color", false),
    hasMaxBudget = hasFlag(cmd, "--max-budget-eur"),
    maxBudgetEur = getFlagFloat(cmd, "--max-budget-eur", DefaultMaxBudgetEur),
    concurrency = getFlagInt(cmd, "--concurrency", 2),
    prompt = getFlagStr(cmd, "--prompt", "Evaluate nimgraph workflow"),
    tracePath = getFlagStr(cmd, "--trace"),
    checkpointPath = getFlagStr(cmd, "--checkpoint"),
    workspaceRoot = wsRoot,
    allowWrite = allowWrite,
    allowShell = allowShell,
    allowLiveWeb = policy.allowLiveWeb,
    explicitKeysPath = keysPath,
    replayFilePath = getFlagStr(cmd, "--replay-file"),
    jsonOutput = getFlagBool(cmd, "--json", false),
    noColorEnv = noColorEnv,
    extraSecrets = secrets,
    m8Opts = m8Res.opts
  )

proc executeResumeCommand*(cmd: ParsedCommand, policy: ControlPolicy,
                           noColorEnv: string = "",
                           extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `resume` pour reprendre un GraphDef depuis un Checkpoint JSON (C4).
  let wsRoot = if hasFlag(cmd, "--workspace"): getFlagStr(cmd, "--workspace") else: getCurrentDir()
  let keysPath = getFlagStr(cmd, "--keys")
  let secrets = mergeSecretLists(collectRedactionSecrets(wsRoot, keysPath), extraSecrets)
  let tgtRes = resolveResumeTargets(cmd)
  if not tgtRes.ok:
    result = CliExecResult(exitCode: 2, stderrText: redactSecrets(tgtRes.error, secrets))
    return
  var m8Res = extractM8RunOptions(cmd)
  if not m8Res.ok:
    result = CliExecResult(exitCode: 2, stderrText: redactSecrets(m8Res.error, secrets))
    return
  let evAliasErr = applyM9EventAliasFlag(cmd, m8Res.opts)
  if evAliasErr.len > 0:
    result = CliExecResult(exitCode: 2, stderrText: redactSecrets(evAliasErr, secrets))
    return
  var m8Opts = m8Res.opts
  m8Opts.resumePath = tgtRes.resumePath

  let loadRes = loadAndParseJson(tgtRes.graphPath, "GraphDef")
  if not loadRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(loadRes.error, secrets))
    return

  let normRes = normalizeGraphJson(loadRes.doc)
  if not normRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(normRes.error, secrets))
    return

  let hasRoles = hasFlag(cmd, "--roles")
  let rolesDir = getFlagStr(cmd, "--roles")
  let roleRes = resolveRoles(normRes.graph, rolesDir, hasRoles, getAppDir(), isDemo = false)
  if not roleRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(roleRes.error, secrets))
    return

  let allowWrite = if policy.allowWrite: getFlagBool(cmd, "--allow-write", true) else: false
  let allowShell = if policy.allowShell: getFlagBool(cmd, "--allow-shell", true) else: false

  result = executeNormalizedGraph(
    g = normRes.graph,
    roles = roleRes.roles,
    mode = getFlagStr(cmd, "--mode", "mock"),
    layout = getFlagStr(cmd, "--layout", "juxtaposed"),
    width = getFlagInt(cmd, "--width", 100),
    noColor = getFlagBool(cmd, "--no-color", false),
    hasMaxBudget = hasFlag(cmd, "--max-budget-eur"),
    maxBudgetEur = getFlagFloat(cmd, "--max-budget-eur", DefaultMaxBudgetEur),
    concurrency = getFlagInt(cmd, "--concurrency", 2),
    prompt = getFlagStr(cmd, "--prompt", "Evaluate nimgraph workflow"),
    tracePath = getFlagStr(cmd, "--trace"),
    checkpointPath = getFlagStr(cmd, "--checkpoint"),
    workspaceRoot = wsRoot,
    allowWrite = allowWrite,
    allowShell = allowShell,
    allowLiveWeb = policy.allowLiveWeb,
    explicitKeysPath = keysPath,
    replayFilePath = getFlagStr(cmd, "--replay-file"),
    jsonOutput = getFlagBool(cmd, "--json", false),
    noColorEnv = noColorEnv,
    extraSecrets = secrets,
    m8Opts = m8Opts
  )

proc executeDemoCommand*(cmd: ParsedCommand, policy: ControlPolicy,
                         noColorEnv: string = "",
                         extraSecrets: seq[string] = @[]): CliExecResult =
  ## Exécute la sous-commande `demo` à partir des motifs composables (SPEC 10, P6).
  let wsRoot = if hasFlag(cmd, "--workspace"): getFlagStr(cmd, "--workspace") else: getCurrentDir()
  let keysPath = getFlagStr(cmd, "--keys")
  let secrets = mergeSecretLists(collectRedactionSecrets(wsRoot, keysPath), extraSecrets)
  var m8Res = extractM8RunOptions(cmd)
  if not m8Res.ok:
    result = CliExecResult(exitCode: 2, stderrText: redactSecrets(m8Res.error, secrets))
    return
  let evAliasErr = applyM9EventAliasFlag(cmd, m8Res.opts)
  if evAliasErr.len > 0:
    result = CliExecResult(exitCode: 2, stderrText: redactSecrets(evAliasErr, secrets))
    return
  let motifChoice = getFlagStr(cmd, "--motif", "panel")
  let prompt = getFlagStr(cmd, "--prompt", "Evaluate nimgraph workflow")
  let g = case motifChoice
    of "panel": buildConcurrentPanelMotif(prompt)
    of "debate": buildDebateMotif(prompt)
    of "devteam": buildSupervisorMotif(prompt)
    else:
      result = CliExecResult(exitCode: 2, stderrText: redactSecrets("Invalid --motif '" & motifChoice & "'", secrets))
      return

  let roleRes = resolveRoles(g, "", requireExplicit = false, getAppDir(), isDemo = true)
  if not roleRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(roleRes.error, secrets))
    return

  result = executeNormalizedGraph(
    g = g,
    roles = roleRes.roles,
    mode = getFlagStr(cmd, "--mode", "mock"),
    layout = getFlagStr(cmd, "--layout", "juxtaposed"),
    width = getFlagInt(cmd, "--width", 100),
    noColor = getFlagBool(cmd, "--no-color", false),
    hasMaxBudget = hasFlag(cmd, "--max-budget-eur"),
    maxBudgetEur = getFlagFloat(cmd, "--max-budget-eur", DefaultMaxBudgetEur),
    concurrency = getFlagInt(cmd, "--concurrency", 2),
    prompt = prompt,
    tracePath = getFlagStr(cmd, "--trace"),
    checkpointPath = getFlagStr(cmd, "--checkpoint"),
    workspaceRoot = wsRoot,
    allowWrite = policy.allowWrite,
    allowShell = policy.allowShell,
    allowLiveWeb = policy.allowLiveWeb,
    explicitKeysPath = keysPath,
    replayFilePath = "",
    jsonOutput = getFlagBool(cmd, "--json", false),
    noColorEnv = noColorEnv,
    extraSecrets = secrets,
    m8Opts = m8Res.opts
  )
