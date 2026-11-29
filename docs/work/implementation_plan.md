# Plan de continuation Phase 2 — `nimgraph` (`M9`–`M10` et qualification finale)

## Description de l'objectif et contexte

Ce plan poursuit l'exécution approuvée de la Phase 2 de [SPEC2.md](file:///home/nimblue/nimblue/nimgraph/docs/SPEC2.md) (jalons `M7` à `M10`, clauses `C1` à `C12`, critères `AC1` à `AC12`, `C-VER-1`) sur `/home/nimblue/nimblue/nimgraph`, **strictement hors-ligne** (aucun appel API LLM en direct, aucun `git push`, aucune exposition de `.keys`), tout en intégrant et en auditant les modifications non commitées apportées lors de l'intervention de Sonnet.

### État vérifié au point de reprise

- **Jalons déjà validés avant l'intervention de Sonnet** :
  - `M-Sync-Audit` (`R1`, `R2`, `C3`, `C-VER-1`) : synchronisation de [SPEC2.md](file:///home/nimblue/nimblue/nimgraph/docs/SPEC2.md), [AGENTS.md](file:///home/nimblue/nimblue/nimgraph/AGENTS.md), [SPEC.md](file:///home/nimblue/nimblue/nimgraph/docs/SPEC.md), [SPEC-ISSUES.md](file:///home/nimblue/nimblue/nimgraph/docs/SPEC-ISSUES.md) (`SI-1`–`SI-16`), ajout de [LICENSE](file:///home/nimblue/nimblue/nimgraph/LICENSE) (MIT), CI hors-ligne et [check_rules.py](file:///home/nimblue/nimblue/nimgraph/tests/ci/check_rules.py).
  - `M7` (`C1`, `C2`, `C-VER-1` `"1.1"`) et `E2E_Track` (156 tests E2E Phase 2 sous `tests/e2e/cases/phase2_*.py` et 88 fixtures JSON).
  - `M8` (`C4`, `C5`, `C6`) : reprise multi-run, comptabilité micro-USD `AccountingSink` et flux NDJSON `EventSink`.
  - `M9` (`C7`, `C8`) : correction des 5 défauts de `challenger_m9_r1` présente dans l'arbre (`C7` 10/10 E2E, `C8` 9/10 E2E).
- **Modifications issues de l'intervention de Sonnet à intégrer et auditer** :
  - `C9` (`ncHuman`) : création de [human.nim](file:///home/nimblue/nimblue/nimgraph/src/core/human.nim), ajout de `ncHuman = "human"` et `RunStatus.rsWaiting = "waiting"` dans [types.nim](file:///home/nimblue/nimblue/nimgraph/src/core/types.nim), câblage dans [runtime.nim](file:///home/nimblue/nimblue/nimgraph/src/core/runtime.nim) et [m10_helpers.nim](file:///home/nimblue/nimblue/nimgraph/src/cli/m10_helpers.nim).
  - `C10` (`EdgeCondition` fermée) : création de [condition.nim](file:///home/nimblue/nimblue/nimgraph/src/core/condition.nim), [condition_val.nim](file:///home/nimblue/nimblue/nimgraph/src/core/condition_val.nim), [cond_route.nim](file:///home/nimblue/nimblue/nimgraph/src/roles/cond_route.nim), mise à jour de [graph.nim](file:///home/nimblue/nimblue/nimgraph/src/core/graph.nim) et [runner.nim](file:///home/nimblue/nimblue/nimgraph/src/cli/runner.nim).
  - `C11.4` : suppression de `tests/test_cli.nim` remplacé par [cli_test_support.nim](file:///home/nimblue/nimblue/nimgraph/tests/cli_test_support.nim) et 9 suites `tests/test_cli_*.nim` (`<= 20 Ko`).
  - `C12` partiel : création de [nimagent_ports.nim](file:///home/nimblue/nimblue/nimgraph/src/adapters/nimagent_ports.nim), [nimagent_llm_client.nim](file:///home/nimblue/nimblue/nimgraph/src/adapters/nimagent_llm_client.nim), [nimagent_tool_provider.nim](file:///home/nimblue/nimblue/nimgraph/src/adapters/nimagent_tool_provider.nim), [test_nimagent_adapters.nim](file:///home/nimblue/nimblue/nimgraph/tests/test_nimagent_adapters.nim), et consignation dans `SI-18` de [SPEC-ISSUES.md](file:///home/nimblue/nimblue/nimgraph/docs/SPEC-ISSUES.md).
- **Mesures actuelles constatées avant clôture (`explorer_audit_resume`)** :
  - `nimble build` : `0` (`0` avertissement).
  - Suite E2E v1 (`tests/e2e/run_e2e.py`) : `122/122` passés.
  - Suites Nim post-core individuelles : `17/17` passées (y compris `test_nimagent_adapters.nim`), mais `test_core_standalone.nim` échoue sur `T2` (`ord(high(NodeCategory)) == 6` au lieu de `7`).
  - `check_rules.py` et `--self-test` : échec sur [graph.nim](file:///home/nimblue/nimblue/nimgraph/src/core/graph.nim) (`20 641` octets > `20 480` octets).
  - Suite E2E Phase 2 : `119/156` passés (`37` échecs répartis entre `C-VER-1`, `C2`, `C3`, `C4`, `C5`, `C8`, `C11`, `C12`, `T3`, `T4`).

```mermaid
flowchart LR
    A["Audit post-Sonnet (explorer_audit_resume)"] --> B["Correctifs Noyau, C2, C4, C-VER-1"]
    B --> C["Découpages C11 & câblage CLI C12"]
    C --> D["Clôture M9/M10 (Review, Challenge, Audit)"]
    D --> E["Qualification Finale 278/278 E2E & Tier 5"]
```

---

## Décisions à tracer et vigilance normative

> [!IMPORTANT]
> **Coordination Teamwork active** : le coordinateur `Teamwork` (`4aec4e4a-7f0e-44ca-bb2f-f9284147b2f0`, via `orchestrator_3`) travaille déjà sur l'espace de travail partagé. Aucun second `teamwork` concurrent ne sera lancé et aucune modification concurrente ne sera faite hors de cette chaîne ; le sous-agent `self` en erreur HTTP 429 (`a1a49094-473c-4fe9-861b-ac677b927561`) est arrêté.

> [!NOTE]
> - **`SI-19` (`RunStatus.rsWaiting`)** : documenter dans [SPEC-ISSUES.md](file:///home/nimblue/nimblue/nimgraph/docs/SPEC-ISSUES.md) l'ajout de `RunStatus.rsWaiting = "waiting"` introduit par Sonnet dans [types.nim](file:///home/nimblue/nimblue/nimgraph/src/core/types.nim#L75-L80) au titre de `C9.2` vis-à-vis de `SPEC2 §20`.
> - **Règle bloquante 4 (`I2` / `R9`)** : tout artefact persisté (`human_input`, checkpoint, bail, trace, NDJSON) doit conserver `schemaVersion` et rejeter toute version inconnue ; les écarts de format entre [phase2_t3_t4_scenarios.py](file:///home/nimblue/nimblue/nimgraph/tests/e2e/cases/phase2_t3_t4_scenarios.py) et `m10_helpers.nim` seront réconciliés sans affaiblir `I2`.

---

## Changements proposés (pilotés via `Teamwork` / `orchestrator_3`)

### Noyau (`src/core`), documentation et tests autonomes

#### [MODIFY] [SPEC-ISSUES.md](file:///home/nimblue/nimblue/nimgraph/docs/SPEC-ISSUES.md)
- Consigner `SI-19` pour `RunStatus.rsWaiting = "waiting"` (`C9.2`), ainsi que toute précision issue de la réconciliation finale `C5`/`C8`/`C12`.

#### [MODIFY] [test_core_standalone.nim](file:///home/nimblue/nimblue/nimgraph/tests/test_core_standalone.nim)
- Mettre à jour l'assertion `T2` (`ord(high(NodeCategory)) == 7` pour `ncHuman`, `C-VER-1.2`, `SI-10`).
- Ajouter `condition.nim`, `condition_val.nim`, `human.nim` et le futur module extrait de `graph.nim` dans `coreFiles` du test statique `T1`.

#### [NEW] `src/core/graph_edges.nim` (ou équivalent `<= 20 Ko`) & [MODIFY] [graph.nim](file:///home/nimblue/nimblue/nimgraph/src/core/graph.nim)
- Extraire la sérialisation/désérialisation des arêtes (`edgeDefToJson`/`edgeDefFromJson`) afin que [graph.nim](file:///home/nimblue/nimblue/nimgraph/src/core/graph.nim) repasse sous `20 480` octets (`C11.3`), tout en ré-exportant les symboles publics depuis `graph.nim`.

#### [MODIFY] [validate.nim](file:///home/nimblue/nimblue/nimgraph/src/core/validate.nim) & [graph.nim](file:///home/nimblue/nimblue/nimgraph/src/core/graph.nim)
- Rejeter explicitement `NodeCategory.ncHuman` lorsque `schemaVersion == "1.0"` (`C-VER-1.2`, `T2-P2-VER-02`).

#### [MODIFY] [runtime.nim](file:///home/nimblue/nimblue/nimgraph/src/core/runtime.nim) & [resume.nim](file:///home/nimblue/nimblue/nimgraph/src/core/resume.nim)
- Exclure `ncStart` et `ncEnd` de l'acquisition de bail Store (`C2.1` : uniquement avant un effet externe ; corrige `T1-P2-C2-04`).
- Autoriser les checkpoints `"1.0"` avec `channelStates: {}` (sans clé `"router"`) lors de la reprise (`SI-12`, `AC4.3`, `T4-P2-06`), tout en maintenant l'exigence pour `"1.1"`.
- Conserver l'annotation `# C11.3` en tête des fichiers hérités `> 20 480` octets dans `src/core/` ([runtime.nim](file:///home/nimblue/nimblue/nimgraph/src/core/runtime.nim), [types.nim](file:///home/nimblue/nimblue/nimgraph/src/core/types.nim)).

---

### Couche Rôles et Fabriques (`src/roles`)

#### [NEW] `src/roles/factory_*.nim` (`llm`, `tool`, `router`, `merge`, `subgraph`, commun) & [MODIFY] [factories.nim](file:///home/nimblue/nimblue/nimgraph/src/roles/factories.nim)
- Découper [factories.nim](file:///home/nimblue/nimblue/nimgraph/src/roles/factories.nim) (`58 614` octets) par catégorie de nœud (`C11.2`), chaque sous-module faisant `<= 20 480` octets, et réduire `factories.nim` à une façade/registre mince (`<= 20 480` octets).
- Unifier l'estimateur de coût CLI avec `makeRoleEstimateMicroUsd` (`accounting_bridge.nim`) en incluant `tools` et prompt rendu.

#### [NEW] `tests/test_factory_*.nim` (`<= 20 480` octets chacun)
- Créer les suites dédiées par fabrique exigées par `C11.2` et vérifier leur exécution via `nimble test`.

---

### CLI (`src/cli`) et adaptateurs `nimagent` (`src/adapters`)

#### [NEW] Sous-modules `src/cli/` (`<= 20 480` octets) & [MODIFY] [runner.nim](file:///home/nimblue/nimblue/nimgraph/src/cli/runner.nim) & [control.nim](file:///home/nimblue/nimblue/nimgraph/src/cli/control.nim)
- Découper [runner.nim](file:///home/nimblue/nimblue/nimgraph/src/cli/runner.nim) (`78 012` octets) selon `C11.1` (normalisation, exécution, rejeu, inspection) sans aucune duplication de logique d'exécution hors de `src/core` et `src/channels` (`AC11.2`).
- Ajouter `# C11.3` en tête de [control.nim](file:///home/nimblue/nimblue/nimgraph/src/cli/control.nim) ou le ramener sous `20 480` octets.
- Câbler dans `src/cli/` (`control.nim` / `m10_helpers.nim` / `runner.nim`) :
  - le rejet de `ncHuman` en schéma `"1.0"` lors du chargement/normalisation (`T2-P2-VER-02`) ;
  - une `Clock` murale (`epochTime() * 1000` + `--clock-offset-ms` / `--clock-advance-ms`) dès que `--store-dir` ou un décalage d'horloge est fourni, tout en gardant `defaultClock()` en mock pur (`C2.4`, `T1-P2-C2-03`, `T2-P2-C2-02,03`) ;
  - les formes paramétrées de `--inject-fault` (`post_send_timeout:<nodeId>`, `slow_provider:<ms>`, `stale_publish:epoch=<N>`) pour `T3`/`T4` ;
  - sous `when defined(nimgraphNimagent):`, les options CLI `--adapter nimagent` (ou `--nimagent-adapter`) et `--host-confirm` reliées à `src/adapters/` et `AccountingSink` (`C12.1`–`C12.6`, `SI-18`).

```nim
# Exemple de contrat CLI C12.6 (build standard inchangé sans -d:nimgraphNimagent)
when defined(nimgraphNimagent):
  import ../adapters/[nimagent_ports, nimagent_llm_client, nimagent_tool_provider]
```

---

### Hygiène CI (`tests/ci`), en-têtes `C11.3` et intégration E2E (`tests/e2e`)

#### [MODIFY] [check_rules.py](file:///home/nimblue/nimblue/nimgraph/tests/ci/check_rules.py) et en-têtes `# C11.3` des fichiers hérités `> 20 480` octets
- Ajouter un commentaire `# C11.3 justification: ...` dans les 10 premières lignes des fichiers hérités conservés au-dessus de `20 480` octets (`src/core/{runtime,types}.nim`, `src/motifs/motifs.nim`, `src/llm/{openai_compat,replay,gemini}.nim`, `src/tools/{web,doc,sql,dev}_tools.nim`, `tests/test_{roles,llm,core_standalone,tier5_hardening}.nim`).
- Vérifier dans [check_rules.py](file:///home/nimblue/nimblue/nimgraph/tests/ci/check_rules.py) que tout fichier `LEGACY_OVERSIZED` `.nim` porte cette justification explicite (`T2-P2-C11-02`).

#### [MODIFY] [run_e2e.py](file:///home/nimblue/nimblue/nimgraph/tests/e2e/run_e2e.py) & réconciliation `Final_Milestone` (`T2-P2-C5-05`, `T2-P2-C8-03`, `T3`, `T4`)
- Réconcilier les calibrages budgétaires/fixtures (`T2-P2-C5-05`, `T2-P2-C8-03`, `T3-P2-03,04,10,11,16`, `T4-P2-03`) sans contournement ni affaiblissement des règles normatives.
- Raccorder `tests/e2e/cases/phase2_*.py` dans `tests/e2e/run_e2e.py` (`--tier all`) pour réunir les `122` tests v1 et `156` tests Phase 2 (`278` tests au total).

---

## Plan de vérification hors-ligne

Une fois le jalon final (`Final_Milestone`) rendu par `Teamwork`, chaque commande ci-dessous sera réexécutée indépendamment et vérifiée sans aucun avertissement Nim ni secret exposé :

```bash
python3 -B tests/ci/check_rules.py && python3 -B tests/ci/check_rules.py --self-test
NIMBLE_DIR=/tmp/nimble_tmp_24 nimble build -y
nim c -f -r --threads:on --path:src/core --nimcache:/tmp/nc_core_on -o:/tmp/t_core_on tests/test_core_standalone.nim
nim c -f -r --threads:off --path:src/core --nimcache:/tmp/nc_core_off -o:/tmp/t_core_off tests/test_core_standalone.nim
NIMBLE_DIR=/tmp/nimble_tmp_24 nimble test
nim c -f -r -d:nimgraphNimagent --path:src --nimcache:/tmp/nc_adp -o:/tmp/t_adp tests/test_nimagent_adapters.nim
python3 -B tests/e2e/run_e2e.py --bin bin/orch --secondary-bin bin/nimgraph --tier all
python3 -B tests/e2e/run_phase2_e2e.py --bin bin/orch --secondary-bin bin/nimgraph --tier all
```
