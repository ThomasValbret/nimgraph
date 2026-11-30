## Aides partagées des suites tests/test_accounting_*.nim (C5, C11.3).
import std/options
import core/[ids, types]
import llm/types as llmTypes

type
  ScriptedHttpBox* = ref object
    callCount*: int
    outcomes*: seq[HttpTransportResult]

proc makeScriptedHttpTransport*(box: ScriptedHttpBox): HttpTransport =
  ## Construit un transport HTTP scripté renvoyant une séquence d'issues.
  result = HttpTransport(
    send: proc(req: HttpRequest): HttpTransportResult {.gcsafe.} =
      discard req
      let idx = box.callCount
      box.callCount = box.callCount + 1
      if idx < box.outcomes.len:
        result = box.outcomes[idx]
      else:
        result = box.outcomes[^1]
  )

when compileOption("threads"):
  type
    AcctThreadArg* = object
      sink*: AccountingSink
      runId*: RunId
      workerIdx*: int
      okCount*: int
      budgetErrCount*: int

  proc acctReserveWorker*(arg: ptr AcctThreadArg) {.thread.} =
    ## Exécute des réservations concurrentes sur AccountingSink depuis un thread.
    let scope = AccountingScope(runId: arg[].runId, subgraphId: none(string))
    for i in 0 ..< 15:
      let aid = AttemptId(
        runId: arg[].runId,
        nodeId: NodeId("n_" & $arg[].workerIdx & "_" & $i),
        branch: "b0",
        attempt: Natural(0)
      )
      let errOpt = arg[].sink.reserve(aid, scope, 5000'i64)
      if errOpt.isNone:
        arg[].okCount = arg[].okCount + 1
      elif errOpt.get().kind == ekBudget:
        arg[].budgetErrCount = arg[].budgetErrCount + 1

proc mkAid*(r, n: string, b = "main", a = 0): AttemptId =
  ## Construit un AttemptId de test.
  result = AttemptId(runId: RunId(r), nodeId: NodeId(n), branch: b, attempt: Natural(a))
