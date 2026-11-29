## Suite de tests hors-ligne de la persistance Store (T1, T4, T5, T9, I1, I2, R2, R9, R12).
import std/[unittest, json, options, strutils, os, math]
import store/store

when compileOption("threads"):
  type
    StoreWriteTask = object
      store: Store
      key: string
      value: int
      ok: bool

    StoreMultiHandleTask = object
      rootDir: string
      tid: int
      iters: int
      errCount: int

  proc storeWriteWorker(arg: ptr StoreWriteTask) {.thread.} =
    let payload = %*{
      "schemaVersion": StoreSchemaVersion,
      "workerValue": arg[].value
    }
    let res = arg[].store.saveJson(arg[].key, payload)
    arg[].ok = res.ok

  proc storeMultiHandleWorker(arg: ptr StoreMultiHandleTask) {.thread.} =
    let st = newFileStore(arg[].rootDir)
    var errs = 0
    for i in 0 ..< arg[].iters:
      let key = "mh/item_" & $arg[].tid & "_" & $i & ".json"
      let payload = %*{
        "schemaVersion": StoreSchemaVersion,
        "tid": arg[].tid,
        "iter": i
      }
      let res = st.saveJson(key, payload)
      if not res.ok:
        errs = errs + 1
    arg[].errCount = errs

proc makeTempRoot(tag: string): string =
  let base = getTempDir() / ("nimgraph_test_store_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

suite "Store (T1, T4, T5, T9, I2, R2, R12)":
  test "T1: static audit of forbidden imports and zero inheritance":
    const storeSrc = staticRead("../src/store/store.nim")
    const atomicSrc = staticRead("../src/store/atomic.nim")
    for src in [storeSrc, atomicSrc]:
      for pat in ["of RootObj", "of CatchableError", "of Exception"]:
        check(not src.contains(pat))
      for line in src.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("import ") or trimmed.startsWith("from "):
          for modName in [
            "core", "channels", "llm", "tools", "roles", "motifs", "cli",
            "httpclient", "threadpool", "random", "osproc", "dynlib", "sha1"
          ]:
            check(not trimmed.contains("/" & modName))
            check(not trimmed.contains(" " & modName))
            check(not trimmed.contains("," & modName))

  test "T4: schemaVersion 1.0 fail-closed enforcement on saveJson and loadJson":
    let tmpRoot = makeTempRoot("schema")
    try:
      let st = newFileStore(tmpRoot / "store")

      # Invalid saveJson payloads
      check(not st.saveJson("nil.json", nil).ok)
      check(not st.saveJson("int.json", %*42).ok)
      check(not st.saveJson("arr.json", %*[1, 2]).ok)
      check(not st.saveJson("missing.json", %*{"a": 1}).ok)
      check(not st.saveJson("badtype.json", %*{"schemaVersion": 1}).ok)
      check(not st.saveJson("badbool.json", %*{"schemaVersion": true}).ok)
      check(not st.saveJson("badver.json", %*{"schemaVersion": "2.0"}).ok)
      check(not st.saveJson("emptyver.json", %*{"schemaVersion": ""}).ok)

      for k in ["nil.json", "int.json", "arr.json", "missing.json",
                "badtype.json", "badbool.json", "badver.json", "emptyver.json"]:
        check(not st.exists(k))

      # Valid save then load with wrong expectedSchemaVersion
      let validSave = st.saveJson("valid.json", %*{"schemaVersion": "1.0", "name": "ok"})
      check(validSave.ok)
      check(st.exists("valid.json"))

      let wrongExp = st.loadJson("valid.json", "2.0")
      check(not wrongExp.ok)
      check(wrongExp.error.isSome)
      check(wrongExp.error.get().kind == sekSchemaVersion)

      let emptyExp = st.loadJson("valid.json", "")
      check(not emptyExp.ok)
      check(emptyExp.error.isSome)
      check(emptyExp.error.get().kind == sekSchemaVersion)

      # Manual corrupt / malformed files on disk
      writeFile(tmpRoot / "store" / "corrupt.json", "{bad json")
      let corruptRes = st.loadJson("corrupt.json", StoreSchemaVersion)
      check(not corruptRes.ok)
      check(corruptRes.error.get().kind == sekCorruptJson)

      writeFile(tmpRoot / "store" / "empty.json", "")
      let emptyRes = st.loadJson("empty.json", StoreSchemaVersion)
      check(not emptyRes.ok)
      check(emptyRes.error.get().kind == sekCorruptJson)

      writeFile(tmpRoot / "store" / "manual_nover.json", """{"x":1}""")
      let noVerRes = st.loadJson("manual_nover.json", StoreSchemaVersion)
      check(not noVerRes.ok)
      check(noVerRes.error.get().kind == sekSchemaVersion)

      writeFile(tmpRoot / "store" / "manual_v2.json", """{"schemaVersion":"2.0","x":1}""")
      let v2Res = st.loadJson("manual_v2.json", StoreSchemaVersion)
      check(not v2Res.ok)
      check(v2Res.error.get().kind == sekSchemaVersion)

      let notFoundRes = st.loadJson("does_not_exist.json", StoreSchemaVersion)
      check(not notFoundRes.ok)
      check(notFoundRes.error.get().kind == sekNotFound)
    finally:
      removeDir(tmpRoot)

  test "T5 & R12: recursive deterministic canonical JSON serialization":
    let tmpRoot = makeTempRoot("canon")
    try:
      let st = newFileStore(tmpRoot / "store", prettyJson = false)

      var obj1 = newJObject()
      obj1["z"] = %1
      var inner1 = newJObject()
      inner1["d"] = %4
      inner1["b"] = %2
      obj1["a"] = %[inner1]
      obj1["schemaVersion"] = %"1.0"

      var obj2 = newJObject()
      obj2["schemaVersion"] = %"1.0"
      var inner2 = newJObject()
      inner2["b"] = %2
      inner2["d"] = %4
      obj2["a"] = %[inner2]
      obj2["z"] = %1

      check(st.saveJson("one.json", obj1).ok)
      check(st.saveJson("two.json", obj2).ok)

      let raw1 = readFile(tmpRoot / "store" / "one.json")
      let raw2 = readFile(tmpRoot / "store" / "two.json")
      check(raw1 == raw2)
      check(raw1 == """{"a":[{"b":2,"d":4}],"schemaVersion":"1.0","z":1}""" & "\n")

      let loaded = st.loadJson("one.json", StoreSchemaVersion)
      check(loaded.ok)
      check(loaded.payload["z"].getInt() == 1)
      check(loaded.payload["a"][0]["b"].getInt() == 2)
    finally:
      removeDir(tmpRoot)

  test "Atomic write integrity and temporary file cleanup":
    let tmpRoot = makeTempRoot("atomic")
    try:
      let st = newFileStore(tmpRoot / "store")
      let v1 = %*{"schemaVersion": "1.0", "val": "initial"}
      check(st.saveJson("nested/item.json", v1).ok)
      let rawBefore = readFile(tmpRoot / "store" / "nested" / "item.json")

      # Failing save must preserve previous file and leave no temp artifacts
      let failSave = st.saveJson("nested/item.json", %*{"schemaVersion": "2.0", "val": "bad"})
      check(not failSave.ok)
      check(failSave.error.get().kind == sekSchemaVersion)
      check(readFile(tmpRoot / "store" / "nested" / "item.json") == rawBefore)

      # Parent is an existing file -> fail closed with sekIo and no temp files
      let fileParentFail = st.saveJson("nested/item.json/child.json", v1)
      check(not fileParentFail.ok)
      check(fileParentFail.error.get().kind == sekIo)

      # Atomic overwrite
      let v2 = %*{"schemaVersion": "1.0", "val": "updated"}
      check(st.saveJson("nested/item.json", v2).ok)
      let loaded = st.loadJson("nested/item.json", StoreSchemaVersion)
      check(loaded.ok)
      check(loaded.payload["val"].getStr() == "updated")

      let keysRes = st.listKeys()
      check(keysRes.ok)
      check(keysRes.keys == @["nested/item.json"])
      for kind, name in walkDir(tmpRoot / "store" / "nested", relative = true):
        check(not name.startsWith(".nimgraph_tmp_"))
    finally:
      removeDir(tmpRoot)

  test "Path and symlink traversal containment":
    let tmpRoot = makeTempRoot("traversal")
    try:
      let storeDir = tmpRoot / "store"
      createDir(storeDir)
      let outsideFile = tmpRoot / "outside.json"
      writeFile(outsideFile, """{"schemaVersion":"1.0","secret":"nope"}""")
      let outsideDir = tmpRoot / "outside_dir"
      createDir(outsideDir)
      writeFile(outsideDir / "inner.json", """{"schemaVersion":"1.0","secret":"nope"}""")

      let st = newFileStore(storeDir)
      check(st.saveJson("real/sub.json", %*{"schemaVersion": "1.0"}).ok)

      const badKeys = [
        "", ".", "..", "../outside.json", "a/../../outside.json",
        "/etc/passwd", "a//b.json", "a/b/", "a\\b.json", "bad\0key.json", "real"
      ]
      for k in badKeys:
        let sRes = st.saveJson(k, %*{"schemaVersion": "1.0"})
        check(not sRes.ok)
        check(sRes.error.get().kind == sekInvalidKey)
        let lRes = st.loadJson(k, StoreSchemaVersion)
        check(not lRes.ok)
        check(lRes.error.get().kind == sekInvalidKey)
        let dRes = st.deleteKey(k)
        check(not dRes.ok)
        check(dRes.error.get().kind == sekInvalidKey)
        check(not st.exists(k))

      check(not st.exists("../outside.json"))

      when defined(posix):
        createSymlink(outsideDir, storeDir / "esc_dir")
        createSymlink(outsideFile, storeDir / "esc_file.json")

        for symKey in ["esc_dir/inner.json", "esc_file.json"]:
          check(not st.exists(symKey))
          let sRes = st.saveJson(symKey, %*{"schemaVersion": "1.0"})
          check(not sRes.ok)
          check(sRes.error.get().kind == sekInvalidKey)
          let lRes = st.loadJson(symKey, StoreSchemaVersion)
          check(not lRes.ok)
          check(lRes.error.get().kind == sekInvalidKey)
          let dRes = st.deleteKey(symKey)
          check(not dRes.ok)
          check(dRes.error.get().kind == sekInvalidKey)

        let listed = st.listKeys()
        check(listed.ok)
        check("esc_file.json" notin listed.keys)
        check("esc_dir/inner.json" notin listed.keys)

      # Empty rootDir fails closed without raising
      let emptyStore = newFileStore("")
      check(not emptyStore.saveJson("a.json", %*{"schemaVersion": "1.0"}).ok)
      check(not emptyStore.loadJson("a.json", StoreSchemaVersion).ok)
      check(not emptyStore.exists("a.json"))
      check(not emptyStore.listKeys().ok)
      check(not emptyStore.deleteKey("a.json").ok)
    finally:
      removeDir(tmpRoot)

  test "exists, sorted listKeys, deleteKey, and concurrent thread saves":
    let tmpRoot = makeTempRoot("ops")
    try:
      let st = newFileStore(tmpRoot / "store")
      for k in ["z/b.json", "a.json", "m/c.json", "m/a.json"]:
        check(st.saveJson(k, %*{"schemaVersion": "1.0", "k": k}).ok)

      let list1 = st.listKeys()
      check(list1.ok)
      check(list1.keys == @["a.json", "m/a.json", "m/c.json", "z/b.json"])
      check(st.exists("m/a.json"))
      check(not st.exists("m"))

      let delOk = st.deleteKey("m/a.json")
      check(delOk.ok)
      check(not st.exists("m/a.json"))
      let delAgain = st.deleteKey("m/a.json")
      check(not delAgain.ok)
      check(delAgain.error.get().kind == sekNotFound)

      let list2 = st.listKeys()
      check(list2.ok)
      check(list2.keys == @["a.json", "m/c.json", "z/b.json"])

      when compileOption("threads"):
        var tasks: array[4, StoreWriteTask]
        var threads: array[4, Thread[ptr StoreWriteTask]]
        for i in 0 .. 3:
          tasks[i] = StoreWriteTask(
            store: st,
            key: "concurrent/item_" & $i & ".json",
            value: i * 10,
            ok: false
          )
        for i in 0 .. 3:
          createThread(threads[i], storeWriteWorker, addr tasks[i])
        joinThreads(threads)
        for i in 0 .. 3:
          check(tasks[i].ok)
          let loaded = st.loadJson("concurrent/item_" & $i & ".json", StoreSchemaVersion)
          check(loaded.ok)
          check(loaded.payload["workerValue"].getInt() == i * 10)

        # Multiple independent newFileStore handles on the same rootDir must not collide on temp files
        let mhRoot = tmpRoot / "multi_handle_store"
        var mhTasks: array[6, StoreMultiHandleTask]
        var mhThreads: array[6, Thread[ptr StoreMultiHandleTask]]
        for t in 0 .. 5:
          mhTasks[t] = StoreMultiHandleTask(rootDir: mhRoot, tid: t, iters: 15, errCount: 0)
        for t in 0 .. 5:
          createThread(mhThreads[t], storeMultiHandleWorker, addr mhTasks[t])
        joinThreads(mhThreads)
        for t in 0 .. 5:
          check(mhTasks[t].errCount == 0)
        let mhList = newFileStore(mhRoot).listKeys()
        check(mhList.ok)
        check(mhList.keys.len == 90)
    finally:
      removeDir(tmpRoot)

  test "Non-finite floats (NaN/Inf/NegInf) fail closed on saveJson":
    let tmpRoot = makeTempRoot("nonfinite")
    try:
      let st = newFileStore(tmpRoot / "store")
      let baseline = %*{"schemaVersion": "1.0", "val": 1.5}
      check(st.saveJson("keep.json", baseline).ok)
      let rawBefore = readFile(tmpRoot / "store" / "keep.json")

      for badFloat in [NaN, Inf, NegInf]:
        var topBad = newJObject()
        topBad["schemaVersion"] = %"1.0"
        topBad["x"] = newJFloat(badFloat)
        let resTop = st.saveJson("keep.json", topBad)
        check(not resTop.ok)
        check(resTop.error.isSome)
        check(resTop.error.get().kind == sekCorruptJson)
        check(resTop.error.get().code == "errNonFiniteFloat")
        check(readFile(tmpRoot / "store" / "keep.json") == rawBefore)

        var nestedBad = newJObject()
        nestedBad["schemaVersion"] = %"1.0"
        nestedBad["arr"] = %[%1, %*{"nested": newJFloat(badFloat)}]
        let resNested = st.saveJson("nested_bad.json", nestedBad)
        check(not resNested.ok)
        check(resNested.error.get().kind == sekCorruptJson)
        check(resNested.error.get().code == "errNonFiniteFloat")
        check(not st.exists("nested_bad.json"))

      for kind, name in walkDir(tmpRoot / "store", relative = true):
        check(not name.startsWith(".nimgraph_tmp_"))
    finally:
      removeDir(tmpRoot)

  test "C-VER-1 & C2.7: 1.0/1.1 compat, saveJsonIfAbsent, CAS, and deleteKeyIfMatch":
    let tmpRoot = makeTempRoot("c27_cas")
    try:
      let st = newFileStore(tmpRoot / "store", prettyJson = false)
      # 1.1 reader accepts 1.0; strict 1.0 reader rejects 1.1
      check(st.saveJson("v10.json", %*{"schemaVersion": "1.0", "n": 1}).ok)
      check(st.saveJson("v11.json", %*{"schemaVersion": "1.1", "n": 2}).ok)
      check(st.loadJson("v10.json", "1.1").ok)
      check(st.loadJson("v10.json", "1.0").ok)
      check(st.loadJson("v11.json", "1.1").ok)
      let v10ReadsV11 = st.loadJson("v11.json", "1.0")
      check(not v10ReadsV11.ok and v10ReadsV11.error.get().kind == sekSchemaVersion)

      # saveJsonIfAbsent exclusivity
      let p1 = %*{"schemaVersion": "1.1", "epoch": 1, "owner": "w1"}
      let p2 = %*{"schemaVersion": "1.1", "epoch": 2, "owner": "w2"}
      check(st.saveJsonIfAbsent("leases/k1.json", p1).ok)
      let dup = st.saveJsonIfAbsent("leases/k1.json", p2)
      check(not dup.ok and dup.error.get().kind == sekAlreadyExists)
      check(st.loadJson("leases/k1.json", "1.1").payload["owner"].getStr() == "w1")

      # compareAndSwapJson: missing, conflict, and success
      let casMissing = st.compareAndSwapJson("leases/missing.json", p1, p2)
      check(not casMissing.ok and casMissing.error.get().kind == sekNotFound)
      let casBad = st.compareAndSwapJson("leases/k1.json", p2, p2)
      check(not casBad.ok and casBad.error.get().kind == sekConflict)
      check(st.compareAndSwapJson("leases/k1.json", p1, p2).ok)
      check(st.loadJson("leases/k1.json", "1.1").payload["epoch"].getInt() == 2)

      # deleteKeyIfMatch: conflict vs match
      let delBad = st.deleteKeyIfMatch("leases/k1.json", p1)
      check(not delBad.ok and delBad.error.get().kind == sekConflict)
      check(st.exists("leases/k1.json"))
      check(st.deleteKeyIfMatch("leases/k1.json", p2).ok)
      check(not st.exists("leases/k1.json"))

      when compileOption("threads"):
        type
          RaceArg = object
            rootDir: string
            tid: int
            won: bool
        proc raceWorker(arg: ptr RaceArg) {.thread.} =
          let s = newFileStore(arg[].rootDir, prettyJson = false)
          let r = s.saveJsonIfAbsent("race/item.json", %*{"schemaVersion": "1.1", "winner": arg[].tid})
          arg[].won = r.ok
        var rArgs: array[8, RaceArg]
        var rThreads: array[8, Thread[ptr RaceArg]]
        for i in 0 .. 7:
          rArgs[i] = RaceArg(rootDir: tmpRoot / "store", tid: i, won: false)
        for i in 0 .. 7:
          createThread(rThreads[i], raceWorker, addr rArgs[i])
        joinThreads(rThreads)
        var winCount = 0
        for i in 0 .. 7:
          if rArgs[i].won: inc winCount
        check(winCount == 1)

        type
          CasArg = object
            rootDir: string
            tid: int
            expected: string
            won: bool
        proc casWorker(arg: ptr CasArg) {.thread.} =
          let s = newFileStore(arg[].rootDir, prettyJson = false)
          let r = s.compareAndSwapJson("race/cas.json", parseJson(arg[].expected),
            %*{"schemaVersion": "1.1", "epoch": 2, "winner": arg[].tid})
          arg[].won = r.ok
        let initCas = %*{"schemaVersion": "1.1", "epoch": 1}
        check(st.saveJsonIfAbsent("race/cas.json", initCas).ok)
        var cArgs: array[6, CasArg]
        var cThreads: array[6, Thread[ptr CasArg]]
        for i in 0 .. 5:
          cArgs[i] = CasArg(rootDir: tmpRoot / "store", tid: i, expected: $initCas, won: false)
        for i in 0 .. 5:
          createThread(cThreads[i], casWorker, addr cArgs[i])
        joinThreads(cThreads)
        var casWins = 0
        for i in 0 .. 5:
          if cArgs[i].won: inc casWins
        check(casWins == 1)

      let keysRes = st.listKeys()
      check(keysRes.ok)
      for k in keysRes.keys:
        check(not k.endsWith(".nimgraph_lock"))
    finally:
      removeDir(tmpRoot)
