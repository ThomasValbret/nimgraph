# Plan de terminaison — tâches restantes d'`orchestrator_3`

## Contexte (source : `sentinel/handoff.md`, `orchestrator_3/BRIEFING.md`, `GATE_STATUS.md`, handoff `challenger_r3_v2`, `worker_residual_c/DISPATCH.md`)
Itérations 1–3 validées (`reviewer_r3_v2` APPROVE 278/278 sur `bin/orch` et `bin/nimgraph`, `auditor_r3_v2` CLEAN). Reste le résidu de `challenger_r3_v2`, partiellement édité par `worker_residual_c` (interrompu par le 429), non compilé ni testé.

## Tâches (strictement celles de `worker_residual_c`, aucune autre)
1. **Residual Bug C** (`src/roles/llm_factory.nim` l.174, 192) : vérifier que l'édition existante calcule `isUnknownEffect = (errKind == lekTimeout) or portMarkedUnknown[]` et l'utilise pour `meta.status == "unknown"`, `verdict` et `NodeOutcome.unknownEffects` (C4.1, C4.3, C5.2, J03).
2. **Cas Low `rootRunId == ""`** (`src/cli/nimagent_cli.nim` `lookupNodeAdapterMeta`) : vérifier la recherche par suffixes de segments `'/'` du plus long au plus court puis `"/" & nid`.
3. **Taille** : `tests/test_nimagent_adapters.nim` = 20 874 o > 20 480 o (C11.3). Compacter de ≥ 394 o sans supprimer ni affaiblir de test (au besoin, déplacer les nouveaux tests de régression dans un petit fichier `tests/test_nimagent_regress.nim` ≤ 20 Ko, ajouté au `nimble test`).
4. Vérifier que les tests de régression de `tests/test_factory_llm.nim` et `tests/test_nimagent_adapters.nim` couvrent Bug C (statuts `unknown` hors timeout) et le fallback `rootRunId` vide.

Je ne lis que les fichiers cités ci-dessus (diffs ciblés), pas le reste du code.

## Vérification hors-ligne (aucun appel live, aucun `git push`)
```bash
python3 -B tests/ci/check_rules.py && python3 -B tests/ci/check_rules.py --self-test
NIMBLE_DIR=/tmp/nimble_tmp_24 nimble build -y
nim c -f -r --threads:on  --path:src/core tests/test_core_standalone.nim
nim c -f -r --threads:off --path:src/core tests/test_core_standalone.nim
nim c -f -r -d:nimgraphNimagent --path:src tests/test_nimagent_adapters.nim
NIMBLE_DIR=/tmp/nimble_tmp_24 nimble test
python3 -B tests/e2e/run_e2e.py --bin bin/orch --tier all            # attendu 278/278
python3 -B tests/e2e/run_e2e.py --bin bin/nimgraph --tier all        # attendu 278/278
```
Puis nettoyage des binaires de test / `__pycache__`, `walkthrough.md`, `<!-- GOAL_COMPLETE -->`.

> [!NOTE]
> Le quota de Teamwork est épuisé (~146 h) : je fais ce travail moi-même, sans relancer d'orchestrateur. L'audit de victoire indépendant (`teamwork_victory_auditor`) ne pourra pas être exécuté ; je le signalerai.
