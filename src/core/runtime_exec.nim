## Exécuteurs séquentiel et concurrent, RNG, horloge et puits d'événements par défaut (I7, R35, SI-2).
import std/[options]
import ./[types, state]

import ./runtime_types

proc defaultRng*(): Rng =
  ## Retourne un Rng déterministe par défaut sans dépendance OS (I7).
  var seed = 0x12345678'u64
  result = Rng(
    nextInt: proc(bound: int): int {.gcsafe.} =
      if bound <= 0:
        result = 0
      else:
        seed = seed * 6364136223846793005'u64 + 1442695040888963407'u64
        result = int((seed shr 16) mod uint64(bound)),
    nextFloat: proc(): float {.gcsafe.} =
      seed = seed * 6364136223846793005'u64 + 1442695040888963407'u64
      result = float((seed shr 11) and 0x1FFFFF'u64) / float(0x200000'u64)
  )

proc defaultClock*(): Clock =
  ## Retourne une horloge monotone déterministe sans appel OS (I7).
  var tick = 0'i64
  result = Clock(
    nowMs: proc(): int64 {.gcsafe.} =
      tick = tick + 1
      result = tick
  )

proc noopEventSink*(): EventSink =
  ## Retourne un EventSink silencieux par défaut.
  result = EventSink(
    emit: proc(ev: InfoEvent) {.gcsafe.} =
      discard ev
  )

proc sequentialExecutor*(): Executor =
  ## Exécute un lot de nœuds séquentiellement en capturant toute exception (R29).
  result = Executor(
    runBatch: proc(tasks: seq[proc(): NodeOutcome {.gcsafe.}]): seq[NodeOutcome] {.gcsafe.} =
      var outs: seq[NodeOutcome] = @[]
      for t in tasks:
        try:
          outs.add(t())
        except CatchableError as e:
          outs.add(NodeOutcome(
            err: some(makeError(ekNode, "errUnhandledNodeException", e.msg))
          ))
      result = outs
  )

when compileOption("threads"):
  type
    WorkerSlot = object
      task: proc(): NodeOutcome {.gcsafe.}
      outcome: NodeOutcome

  proc runWorkerSlot(slot: ptr WorkerSlot) {.thread.} =
    try:
      slot[].outcome = slot[].task()
    except CatchableError as e:
      slot[].outcome = NodeOutcome(
        err: some(makeError(ekNode, "errUnhandledWorkerException", e.msg))
      )

proc concurrentExecutor*(maxWorkers: int = 4): Executor =
  ## Exécute un lot de nœuds concurremment via Thread[T] sans std/threadpool (R29, R35).
  let capWorkers = if maxWorkers <= 0: 4 else: maxWorkers
  result = Executor(
    runBatch: proc(tasks: seq[proc(): NodeOutcome {.gcsafe.}]): seq[NodeOutcome] {.gcsafe.} =
      if tasks.len == 0:
        result = @[]
        return
      if tasks.len == 1:
        let seqExec = sequentialExecutor()
        result = seqExec.runBatch(tasks)
        return
      when compileOption("threads"):
        var outs = newSeq[NodeOutcome](tasks.len)
        var offset = 0
        while offset < tasks.len:
          let chunkLen = min(capWorkers, tasks.len - offset)
          var slots = newSeq[WorkerSlot](chunkLen)
          var threads = newSeq[Thread[ptr WorkerSlot]](chunkLen)
          for i in 0 ..< chunkLen:
            slots[i] = WorkerSlot(task: tasks[offset + i], outcome: NodeOutcome())
          for i in 0 ..< chunkLen:
            createThread(threads[i], runWorkerSlot, addr slots[i])
          for i in 0 ..< chunkLen:
            joinThread(threads[i])
          for i in 0 ..< chunkLen:
            outs[offset + i] = slots[i].outcome
          offset = offset + chunkLen
        result = outs
      else:
        discard capWorkers
        let seqExec = sequentialExecutor()
        result = seqExec.runBatch(tasks)
  )
