## Orchestration CLI mince sur le noyau : exécution de graphes normalisés (I2, R9, R28, R36, R37, C11.1, C12).
import std/[json, locks, options, os, strutils]
import ../core/[ids, types, runtime]
import ../channels/channels
import ../llm/[types as llmTypes, keys]
import ../tools/provider
import ../roles/[factories, accounting_bridge]
import ./[
  renderer, m8_helpers, events_cli, m10_helpers, live_profile,
  cli_types, secrets_cli, graph_norm_nodes, graph_norm, roles_cli,
  trace_cli, nimagent_cli, llm_cli, provider_bindings
]

export cli_types, secrets_cli, graph_norm_nodes, graph_norm, roles_cli, trace_cli, nimagent_cli, llm_cli

type
  CliExecResult* = object
    exitCode*: int
    stdoutText*: string
    stderrText*: string
    traceJson*: JsonNode
    checkpointJson*: JsonNode

proc executeNormalizedGraph*(g: GraphDef, roles: seq[RoleSpec], mode: string,
                             layout: string, width: int, noColor: bool,
                             hasMaxBudget: bool, maxBudgetEur: float,
                             concurrency: int, prompt: string,
                             tracePath: string, checkpointPath: string,
                             workspaceRoot: string, allowWrite: bool, allowShell: bool,
                             allowLiveWeb: bool, explicitKeysPath: string,
                             replayFilePath: string, jsonOutput: bool,
                             noColorEnv: string = "",
                             extraSecrets: seq[string] = @[],
                             m8Opts: M8RunOptions = M8RunOptions()): CliExecResult =
  ## Exécute un GraphDef normalisé avec suivi budgétaire, caviardage et rendu coloré (D2, D6, R28, R35, R37).
  let secrets = mergeSecretLists(collectRedactionSecrets(workspaceRoot, explicitKeysPath), extraSecrets)
  let cleanPrompt = redactSecrets(prompt, secrets)

  let budgetGuard = checkLiveBudgetGuard(m8Opts.profile, hasMaxBudget)
  if budgetGuard.isSome:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(budgetGuard.get().message, secrets))
    return
  let profRes = resolveProfilePorts(m8Opts.profile, m8Opts.clockOffsetMs)
  if not profRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(profRes.error.get().message, secrets))
    return
  let profilePorts = profRes.ports

  var resumeCpOpt = none(Checkpoint)
  if m8Opts.resumePath.len > 0:
    let cpRes = loadAndValidateResumeCheckpoint(m8Opts.resumePath, g)
    if not cpRes.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(cpRes.error, secrets))
      return
    resumeCpOpt = some(cpRes.cp)

  let storeSetup = setupCliStore(m8Opts.storeDir)
  if not storeSetup.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(storeSetup.error, secrets))
    return
  let humanSetup = newCliHumanPort(storeSetup.store, m8Opts.humanInputPath, m8Opts.hostConfirm)
  if not humanSetup.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(humanSetup.error, secrets))
    return

  let accRes = createCliAccounting(hasMaxBudget, maxBudgetEur)
  if not accRes.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(accRes.error, secrets))
    return
  let tracker = accRes.tracker

  let effReplayFile = if replayFilePath.len > 0: replayFilePath
                      elif not g.meta.isNil and g.meta.kind == JObject and g.meta.hasKey("replayFile") and g.meta["replayFile"].kind == JString:
                        g.meta["replayFile"].getStr()
                      else: ""
  let effRunId = if m8Opts.runId.len > 0: m8Opts.runId else: "cli-run"
  let useNimagent = isNimagentAdapterActive(m8Opts.adapter)
  var llmClientVal: LlmClient
  if mode == "routed":
    if useNimagent or m8Opts.llmBindingsPath.len == 0 or not hasMaxBudget or maxBudgetEur <= 0.0:
      result = CliExecResult(exitCode: 1, stderrText: "Routed mode requires bindings and an explicit positive budget; adapter mixing is unavailable")
      return
    var bindingDoc: JsonNode
    try:
      bindingDoc = parseFile(m8Opts.llmBindingsPath)
    except CatchableError:
      result = CliExecResult(exitCode: 1, stderrText: "Cannot read provider bindings")
      return
    let bindingRes = buildProviderBindings(bindingDoc, tracker)
    if not bindingRes.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(bindingRes.error, secrets))
      return
    let coverage = validateProviderCoverage(g, roles, bindingDoc)
    if not coverage.ok:
      result = CliExecResult(exitCode: 1, stderrText: coverage.error)
      return
    llmClientVal = bindingRes.client
  elif m8Opts.llmBindingsPath.len > 0:
    result = CliExecResult(exitCode: 1, stderrText: "Provider bindings require routed mode")
    return
  else:
    when defined(nimgraphNimagent):
      if useNimagent:
        if hasMaxBudget and maxBudgetEur == 0.0:
          llmClientVal = makeZeroBudgetClient("mock-model")
        else:
          let rawNimCli = buildNimagentLlmClient(g, accRes.port, tracker, m8Opts.hostConfirm, "mock-model", effRunId)
          llmClientVal = wrapLlmClientForFaults(rawNimCli, m8Opts.transportRetries, m8Opts.injectFault, tracker, accRes.port)
      else:
        let llmRes = buildLlmClientForMode(
          mode, hasMaxBudget, maxBudgetEur, workspaceRoot,
          explicitKeysPath, effReplayFile, secrets, accRes.port, tracker,
          m8Opts.transportRetries, m8Opts.injectFault
        )
        if not llmRes.ok:
          result = CliExecResult(exitCode: 1, stderrText: redactSecrets(llmRes.error, secrets))
          return
        llmClientVal = llmRes.client
    else:
      discard useNimagent
      let llmRes = buildLlmClientForMode(
        mode, hasMaxBudget, maxBudgetEur, workspaceRoot,
        explicitKeysPath, effReplayFile, secrets, accRes.port, tracker,
        m8Opts.transportRetries, m8Opts.injectFault
      )
      if not llmRes.ok:
        result = CliExecResult(exitCode: 1, stderrText: redactSecrets(llmRes.error, secrets))
        return
      llmClientVal = llmRes.client

  let evOpen = openCliEventSink(m8Opts.eventsPath, secrets, m8Opts.injectFault)
  if not evOpen.ok:
    result = CliExecResult(exitCode: 1, stderrText: redactSecrets(evOpen.error, secrets))
    return
  let closeEvFn = evOpen.closeFn
  defer: closeEvFn()

  var webFx = getEnv("NIMGRAPH_WEB_FIXTURES", "").strip()
  if webFx.len == 0:
    let candidate = parentDir(getAppDir()) / "tests" / "e2e" / "fixtures" / "web" / "mock_web_fixtures.json"
    if fileExists(candidate):
      webFx = candidate

  let effAllowLiveWeb = allowLiveWeb or profilePorts.allowLiveWeb
  let baseProvider = defaultToolProvider(
    workspaceRoot = workspaceRoot,
    allowShell = allowShell,
    allowWrite = allowWrite,
    webFixturesPath = webFx,
    allowLiveWeb = effAllowLiveWeb
  )
  var safeProvider = wrapToolProviderWithRedaction(baseProvider, secrets)
  when defined(nimgraphNimagent):
    if useNimagent:
      safeProvider = buildNimagentToolProvider(g, safeProvider, m8Opts.hostConfirm)

  let exec = if concurrency > 1: concurrentExecutor(concurrency) else: sequentialExecutor()
  var toolWrapper: proc(r: NodeRunner): NodeRunner {.gcsafe.} = nil
  when defined(nimgraphNimagent):
    if useNimagent:
      toolWrapper = wrapToolRunnerWithNimagentNode

  let deps = RoleRuntimeDeps(
    llmClient: llmClientVal,
    toolProvider: safeProvider,
    roles: roles,
    executor: exec,
    channelRouterFactory: proc(): ChannelRouter {.gcsafe.} = newChannelRouter(),
    strictErrorPaths: false,
    toolRunnerWrapper: toolWrapper
  )

  var reg = buildNodeRegistry(deps, g)
  let failBox = newFailureCaptureBox()
  for idx in 0 ..< reg.len:
    if reg[idx].factoryId in [FactoryTool, "role.tool", "ncTool"]:
      reg[idx].runner = wrapToolRunnerWithFailureCapture(reg[idx].runner, failBox)

  # SI-34 : profil live compose Clock/Rng hors core ; offline conserve défaut déterministe.
  # Store/offset hors profil live : horloge murale CLI historique préservée.
  let effClock =
    if profilePorts.profile == ProfileLive:
      profilePorts.clock
    elif m8Opts.storeDir.len > 0 or m8Opts.clockOffsetMs != 0'i64:
      newWallClock(m8Opts.clockOffsetMs)
    else:
      profilePorts.clock
  let effRng = profilePorts.rng
  let effStaleEpoch = parseStalePublishEpochArg(m8Opts.injectFault)

  let runCfg = RunConfig(
    runId: RunId(effRunId),
    leaseStore: storeSetup.leaseStore,
    leaseTtlMs: m8Opts.leaseTtlMs,
    humanPort: humanSetup.port,
    rng: effRng,
    clock: effClock,
    eventSink: evOpen.sink,
    executor: exec,
    channelRouter: some(newChannelRouter()),
    initialValues: @[(slotId: SlotId("prompt"), value: %cleanPrompt)],
    resumeFrom: resumeCpOpt,
    accountingSink: some(accRes.sink),
    estimateMicroUsd: makeRoleEstimateMicroUsd(roles, llmClientVal.model),
    interruptAt: m8Opts.interruptAt,
    injectFault: m8Opts.injectFault,
    injectedStaleEpoch: effStaleEpoch
  )
  let runRes = runGraph(g, reg, runCfg)
  let displayEvents = filterDisplayAndTraceEvents(runRes.trace.infoEvents, secrets)

  var capturedFails: seq[CapturedToolFailure] = @[]
  acquire(failBox.lock)
  try:
    capturedFails = failBox.items
  finally:
    release(failBox.lock)

  var traceJson = buildE2eTraceJson(
    g, mode, cleanPrompt, runRes, tracker, displayEvents, capturedFails, secrets
  )
  enrichTraceUsageMicroUsd(traceJson, accRes.ledger, m8Opts.resumePath.len > 0)
  let ckptJson = buildE2eCheckpointJson(
    g, runRes, traceJson["finalState"], capturedFails.len > 0, secrets
  )

  if tracePath.len > 0:
    let wRes = writeArtifactFile(tracePath, toCanonicalJsonString(traceJson, prettyMode = true))
    if not wRes.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(wRes.error, secrets))
      return

  if checkpointPath.len > 0:
    let wRes = writeArtifactFile(checkpointPath, toCanonicalJsonString(ckptJson, prettyMode = true))
    if not wRes.ok:
      result = CliExecResult(exitCode: 1, stderrText: redactSecrets(wRes.error, secrets))
      return

  let outText = if jsonOutput:
                  toCanonicalJsonString(traceJson, prettyMode = true)
                else:
                  redactSecrets(
                    renderEvents(displayEvents, layout = layout, width = width,
                                 noColor = noColor, roles = roles, noColorEnv = noColorEnv),
                    secrets
                  )

  if runRes.status in {rsRunning, rsWaiting} and runRes.error.isNone:
    result = CliExecResult(
      exitCode: 0,
      stdoutText: outText,
      stderrText: "",
      traceJson: traceJson,
      checkpointJson: ckptJson
    )
    return

  if runRes.status != rsCompleted:
    let errMsg = if runRes.error.isSome: runRes.error.get().message else: "Graph execution failed"
    result = CliExecResult(
      exitCode: 1,
      stdoutText: outText,
      stderrText: redactSecrets(errMsg, secrets),
      traceJson: traceJson,
      checkpointJson: ckptJson
    )
    return

  result = CliExecResult(
    exitCode: 0,
    stdoutText: outText,
    stderrText: "",
    traceJson: traceJson,
    checkpointJson: ckptJson
  )
