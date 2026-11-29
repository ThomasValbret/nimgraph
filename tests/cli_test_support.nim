## Aides partagées des suites tests/test_cli_*.nim (C11.4).
import std/os
import cli/renderer

proc makeTempWs*(tag: string): string =
  ## Crée un répertoire temporaire vierge propre au processus de test et le retourne.
  let base = getTempDir() / ("nimgraph_test_cli_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base

proc stripAnsiStr*(s: string): string =
  ## Retire les séquences ANSI d'une chaîne rendue.
  result = stripAnsi(s)
