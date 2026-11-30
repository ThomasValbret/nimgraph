## Aides partagées des suites tests/test_events_*.nim (C6, C11.3).
import std/[options, os, atomics]
import core/[ids, types, events]

proc makeTempEventsDir*(tag: string): string =
  ## Crée un répertoire temporaire vierge pour les tests de puits d'événements.
  let dir = getTempDir() / ("nimgraph_test_events_" & tag & "_" & $getCurrentProcessId())
  if dirExists(dir):
    removeDir(dir)
  createDir(dir)
  result = dir

proc makeSimClock*(startMs: int64 = 100): tuple[clock: Clock, tickPtr: ptr Atomic[int64]] =
  ## Construit une horloge simulée monotone à compteur atomique.
  var box = create(Atomic[int64])
  box[].store(startMs, moRelaxed)
  let clk = Clock(
    nowMs: proc(): int64 {.gcsafe.} =
      result = box[].fetchAdd(1'i64, moRelaxed)
  )
  result = (clk, box)

when compileOption("threads"):
  type
    SatWorkerArg* = object
      sink*: EventSink
      err*: Option[RuntimeError]

  proc slowDownstreamWorker*(arg: ptr SatWorkerArg) {.thread.} =
    ## Émet un événement de test sur un EventSink depuis un thread secondaire.
    let ev = makeStreamEvent(sekInfo, RunId("sat_run"), 1'i64, 10'i64, 0, NodeId("w1"), "ok")
    arg[].err = arg[].sink.emitStream(ev)
