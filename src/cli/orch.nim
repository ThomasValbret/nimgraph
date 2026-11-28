## Point d'entrée du binaire CLI `orch` (SPEC P1-P6).
import ./cli

proc orchMain*() =
  ## Point d'entrée CLI non interactif pour `orch` et `nimgraph` (SPEC P5).
  quit(cliMain())

when isMainModule:
  orchMain()
