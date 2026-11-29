## Aides partagées des suites tests/test_tier5_hardening_*.nim (C11.3, C11.4).
import std/os

proc makeTier5TempDir*(tag: string): string =
  ## Crée un répertoire temporaire vierge pour les tests de durcissement Tier 5.
  let base = getTempDir() / ("nimgraph_tier5_" & tag & "_" & $getCurrentProcessId())
  if dirExists(base):
    removeDir(base)
  createDir(base)
  result = base
