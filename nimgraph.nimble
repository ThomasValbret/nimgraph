import std/[algorithm, strutils]

version       = "0.2.2"
author        = "ThomasValbret"
description   = "Modular multi-node agentic graph framework and colored multi-interlocutor CLI"
license       = "MIT"
srcDir        = "src"
binDir        = "bin"
namedBin      = {"cli/orch": "orch", "cli/nimgraph": "nimgraph"}.toTable

requires "nim >= 2.4.0"

task test, "Run offline unit and integration tests":
  var files = listFiles("tests")
  sort(files)
  for f in files:
    let parts = f.split('/')
    let name = parts[^1]
    if name.startsWith("test_") and name.endsWith(".nim"):
      if name == "test_core_standalone.nim":
        exec "nim c -r --path:src/core " & f
      else:
        exec "nim c -r --path:src " & f
