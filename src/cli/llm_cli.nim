## Construction du LlmClient CLI selon le mode d'exécution (mock, replay, gemini) (R28, R36, R37, C11.1).
import std/[options, os, strutils]
import ../llm/[types as llmTypes, keys, budget, mock, replay, gemini]
import ./m8_helpers

proc makeZeroBudgetClient*(modelName: string): LlmClient =
  ## Retourne un client LLM échouant immédiatement avec ekBudget pour plafond 0.0 EUR (R36).
  let m = if modelName.len > 0: modelName else: "mock-model"
  result = LlmClient(
    kind: lpMock,
    model: m,
    generate: proc(req: LlmRequest): LlmResult {.gcsafe.} =
      discard req
      result = llmErr(makeLlmError(lekBudget, "errBudgetExceeded", "LLM budget limit 0.0 EUR exceeded"))
    ,
    generateStream: proc(req: LlmRequest, onChunk: LlmChunkProc): LlmResult {.gcsafe.} =
      discard req
      if onChunk.isNil:
        discard
      result = llmErr(makeLlmError(lekBudget, "errBudgetExceeded", "LLM budget limit 0.0 EUR exceeded"))
  )

proc buildLlmClientForMode*(mode: string, hasMaxBudget: bool, maxBudgetEur: float,
                            workspaceRoot: string, explicitKeysPath: string,
                            replayFilePath: string, secrets: seq[string],
                            accPort: LlmAccountingPort, tracker: BudgetTracker,
                            transportRetries: bool = true,
                            injectFault: string = ""): tuple[ok: bool, client: LlmClient, error: string] =
  ## Instancie le LlmClient pour le mode mock, replay ou gemini en échec fermé (I2, R28, R36, R37).
  if hasMaxBudget and maxBudgetEur == 0.0:
    if mode == "gemini":
      # En mode gemini, vérifier d'abord la présence des clés
      discard
    else:
      result = (true, makeZeroBudgetClient("mock-model"), "")
      return

  let effRetry = transportRetries and (injectFault != "post_send_timeout") and (not injectFault.startsWith("post_send_timeout:"))
  case mode
  of "mock":
    let cli = newMockLlmClient(MockLlmConfig(
      model: "mock-model",
      mode: mmEcho,
      budget: tracker,
      accountingPort: some(accPort),
      retryEnabled: effRetry,
      simulatePostSendTimeout: (injectFault == "post_send_timeout")
    ))
    result = (true, wrapLlmClientForFaults(cli, transportRetries, injectFault, tracker, accPort), "")
  of "replay":
    let rPath = if replayFilePath.len > 0: replayFilePath
                else: getEnv("NIMGRAPH_REPLAY_FILE", "").strip()
    if rPath.len == 0:
      result = (false, LlmClient(), "Replay mode requires --replay-file or NIMGRAPH_REPLAY_FILE")
      return
    let trRes = loadReplayTrace(rPath)
    if not trRes.ok:
      let msg = if trRes.error.isSome: trRes.error.get().message else: "Failed to load replay trace"
      result = (false, LlmClient(), msg)
      return
    let rCli = newReplayLlmClient(trRes.trace)
    if not rCli.ok:
      let msg = if rCli.error.isSome: rCli.error.get().message else: "Failed to create replay client"
      result = (false, LlmClient(), msg)
      return
    result = (true, wrapLlmClientForFaults(rCli.client, transportRetries, injectFault, tracker, accPort), "")
  of "gemini":
    var apiKey = SecretValue()
    var keysToTry = ""
    if explicitKeysPath.len > 0:
      keysToTry = explicitKeysPath
    elif getEnv("NIMGRAPH_KEYS", "").strip().len > 0:
      keysToTry = getEnv("NIMGRAPH_KEYS", "").strip()
    elif fileExists(workspaceRoot / ".keys"):
      keysToTry = workspaceRoot / ".keys"

    if keysToTry.len > 0:
      let kRes = loadKeysFile(keysToTry)
      if not kRes.ok:
        let msg = if kRes.error.isSome: kRes.error.get().message else: "Failed loading .keys file"
        result = (false, LlmClient(), msg)
        return
      apiKey = kRes.keys.geminiKey

    if apiKey.isEmpty:
      let envKey = getEnv("GEMINI_API_KEY", "").strip()
      if envKey.len > 0:
        apiKey = initSecret(envKey)

    if apiKey.isEmpty:
      result = (false, LlmClient(), "Missing .keys or GEMINI_API_KEY for gemini mode (fail-closed)")
      return

    if hasMaxBudget and maxBudgetEur == 0.0:
      result = (true, makeZeroBudgetClient("gemini-3.8-flash"), "")
      return

    let gCli = newGeminiLlmClient(GeminiConfig(
      apiKey: apiKey,
      model: "gemini-3.8-flash",
      budget: tracker,
      accountingPort: some(accPort),
      retryEnabled: effRetry,
      extraSecrets: secrets
    ))
    result = (true, gCli, "")
  else:
    result = (false, LlmClient(), "Unsupported execution mode: " & mode)
