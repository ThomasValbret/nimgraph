## Suite de tests autonome du noyau (I3, T1-T6, T8).
import std/unittest
import core_standalone_static, core_standalone_state, core_standalone_runtime, core_standalone_phase2

suite "Core Standalone (I3, T1-T6, T8)":
  test "T1: static audit of forbidden imports and zero inheritance":
    testCoreT1()

  test "T2: distinct IDs, closed enums, and compile-time State immutability":
    testCoreT2()

  test "T3: delta mutations, isolation, and conflict policies":
    testCoreT3()

  test "T4 & T5: strict schemaVersion and deterministic canonical JSON":
    testCoreT4T5()

  test "T6: static validation V1-V8 and SPEC 5.4 mkInfo ban":
    testCoreT6()

  test "T8: diamond concurrent execution, error routing, checkpoint/resume, and replay":
    let mid = testCoreT8Part1()
    testCoreT8Part2(mid.graph, mid.reg)

  test "SI-19, C-VER-1.2, C2 lease skip/stale hook, C4 1.0 channelStates":
    testCoreSi19C2C4()
