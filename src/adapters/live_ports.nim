## Closures live hors noyau : RNG OS et horloge murale monotone (SI-34, I3, I7).
## Ne doit jamais être importé depuis `src/core` (contrat I3 / test_core_standalone).
import std/[locks, random, times]
import ../core/types

type
  OsRngStateObj = object
    lock: Lock
    initialized: bool
    gen: Rand

  OsRngState = ref OsRngStateObj

  WallClockStateObj = object
    lock: Lock
    initialized: bool
    lastMs: int64
    offsetMs: int64

  WallClockState = ref WallClockStateObj

proc `=destroy`(s: OsRngStateObj) =
  if s.initialized:
    deinitLock(s.lock)

proc `=destroy`(s: WallClockStateObj) =
  if s.initialized:
    deinitLock(s.lock)

proc newOsRng*(): Rng =
  ## Construit un Rng semé par l'OS (`std/random`) ; hors `src/core` (SI-34, I7).
  var st = OsRngState()
  initLock(st.lock)
  st.initialized = true
  st.gen = initRand()
  let captured = st
  result = Rng(
    nextInt: proc(bound: int): int {.gcsafe.} =
      if bound <= 0:
        result = 0
      else:
        acquire(captured.lock)
        try:
          result = captured.gen.rand(bound - 1)
        finally:
          release(captured.lock),
    nextFloat: proc(): float {.gcsafe.} =
      acquire(captured.lock)
      try:
        result = captured.gen.rand(1.0)
      finally:
        release(captured.lock)
  )

proc newLiveWallClock*(offsetMs: int64 = 0'i64): Clock =
  ## Horloge murale monotone (epoch ms) avec décalage optionnel ; hors `src/core` (SI-34, I7).
  var st = WallClockState(lastMs: 0'i64, offsetMs: offsetMs)
  initLock(st.lock)
  st.initialized = true
  let captured = st
  result = Clock(
    nowMs: proc(): int64 {.gcsafe.} =
      let raw = int64(epochTime() * 1000.0) + captured.offsetMs
      acquire(captured.lock)
      try:
        if raw <= captured.lastMs:
          captured.lastMs = captured.lastMs + 1'i64
        else:
          captured.lastMs = raw
        result = captured.lastMs
      finally:
        release(captured.lock)
  )
