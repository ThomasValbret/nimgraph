## Aides partagées des suites tests/test_llm_*.nim (C11.3, C11.4).
import std/options
import llm/llm

type
  CapturedTransport* = ref object
    requests*: seq[HttpRequest]
    nextResult*: HttpTransportResult
    callCount*: int

  ChunkCollector* = ref object
    chunks*: seq[string]

proc makeChunkCollector*(col: ChunkCollector): LlmChunkProc =
  ## Construit un collecteur de fragments SSE/stream pour les tests.
  result = proc(chunk: string) {.gcsafe.} =
    col.chunks.add(chunk)

proc makeMockTransport*(box: CapturedTransport): HttpTransport =
  ## Construit un transport HTTP factice enregistrant les requêtes émises.
  result = HttpTransport(
    send: proc(req: HttpRequest): HttpTransportResult {.gcsafe.} =
      box.callCount = box.callCount + 1
      box.requests.add(req)
      result = box.nextResult
  )

when compileOption("threads"):
  type
    BudgetThreadTask* = object
      tracker*: BudgetTracker
      pricing*: ModelPricing
      succeeded*: int
      rejected*: int

  proc budgetWorker*(arg: ptr BudgetThreadTask) {.thread.} =
    ## Exécute des réservations et validations concurrentes sur BudgetTracker.
    for i in 0 ..< 10:
      let resv = reserveCall(arg[].tracker, 0.005)
      if resv.ok:
        let errOpt = commitCall(
          arg[].tracker,
          resv.reservedEur,
          LlmUsage(inputTokens: 1000, outputTokens: 500, totalTokens: 1500, estimatedCostEur: 0.005),
          arg[].pricing
        )
        if errOpt.isNone:
          arg[].succeeded = arg[].succeeded + 1
        else:
          arg[].rejected = arg[].rejected + 1
      else:
        arg[].rejected = arg[].rejected + 1
