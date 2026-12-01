# Journal des versions

Le versionnage du paquet (`nimgraph.nimble`) suit le semver du produit. Le versionnage des artefacts persistés (`schemaVersion`) suit `C-VER-1` / `SI-10` : `"1.0"` (v1) et `"1.1"` (Phase 2) ; toute autre version est rejetée (`I2`, `R9`).

Pin consommateur (nimFactory) : étiquette annotée recommandée **`v0.2.2`** (ratification `SI-38`, 2026-12-01). Historique conservé : **`v0.2.0`** sur le SHA CI-vert `1f64a89` (après correctif `SI-24` / T1-P2-C11-02) ; **`v0.2.1`** sur `9350f85` (`SI-25`–`SI-33`). Les poussées purement documentaires / bump `nimgraph.nimble` ne relancent plus la suite complète (`SI-23`) ; pour `v0.2.2` le propriétaire exige une CI verte explicite (`workflow_dispatch`) avant le tag.

## [0.2.2] — 2026-12-01

Lot orthogonal post-clôture SI-20 : profil live, échéance humaine, débat vif, qualification hors-ligne (`SI-34`–`SI-37`). Ratifié `SI-38`.

### Profil live CLI (`SI-34`)

- `--profile offline|live` (défaut `offline`) ; closures Clock/Rng live dans `src/adapters/live_ports.nim` (hors `src/core`).
- Profil `live` exige `--max-budget-eur` explicite (`ekBudget`) ; re-exécutions non reproductibles, rejeux exacts.

### Échéance de porte humaine (`SI-35`, extension C9)

- `NodeDef.config` : `deadlineMs`, `onTimeout` (`default`|`fail`), `defaultPayload` validé à la construction ; mesure via `Clock` injectée ; entrée tardive → `ekStale` ; aucun bump de `schemaVersion` ni nouvel enum.

### Motif débat vif (`SI-36`)

- `buildLiveDebateMotif*` + `speech.emit` (admit/truncate/suppress) ; tribune `SI-33` ; siège humain optionnel `SI-35` ; rôles `intent_announcer` / `speech_orator` / `interceptor` ; exemple `examples/live_debate_demo.json`.

### Qualification (`SI-37`)

- Note hors-ligne ancrée sur `7f2f0fd` : 59 suites / 212 OK ; e2e 280/280 ; exemples 12/12 ; rejeu et `consumer_conformance` OK.

## [0.2.1] — 2026-11-30 — tag `v0.2.1`

Surface post-`v0.2.0` : découpages C11.3 restants + variante débat à arbitrage (`W5.3` / `SI-33`). Aucun identifiant exporté ni format sérialisé modifié hors la nouvelle fabrique de motif et le rôle `moderator_selector`.

### Découpages internes (`SI-25`–`SI-32`, C11.3)

- Soldes `LEGACY_OVERSIZED` : `web`, `doc`, `motifs`, `sql`, `dev`, `openai_compat`, `gemini`, `replay` (`363d010`…`7fea1b5`).
- `LEGACY_OVERSIZED = set()` ; zéro `src/**/*.nim` > 20 480 o. Façades inchangées pour les consommateurs.

### Motif débat à arbitrage (`W5.3`, `SI-33`, `C1`)

- Fabrique `buildDebateArbitrationMotif*` (`src/motifs/motifs_debate_arb.nim`) ; rôle `roles/moderator_selector.json` (`"1.1"` + `outputContract` somme fermée `continuer:<siège>|cloturer`).
- Tribune `floor.log` = `csQueue` nommé (capacité 64) + accumulation `floor_log` via `ncMerge` concat ; passe typée ; duel optionnel (`includeDuel`).
- Commits `3b5fcda`, `4f8f532` (catalogue rôles) ; CI 12/12 verte sur `4f8f532`.
- SPEC 10 documente la variante ; `MotifKind` reste à huit valeurs (`C-VER-1`).

### Hygiène et reprise

- Ratifications SPEC2/AGENTS (`f69c72b`) ; axes W1–W5 dans `SI-20`.
- Qualification hors-ligne T5 verte sur `9350f85` (56 suites / 204 OK ; e2e 280/280) ; clôture `SI-20`.
- Tag `v0.2.1` : créé sur `9350f85` après ratification propriétaire (`SI-38`, 2026-12-01).

## [0.2.0] — 2026-11-30 — tag `v0.2.0`

Surface Phase 2 complète (`docs/SPEC2.md` `C1`–`C12`, `AC1`–`AC12`) + reprise post-M10 (W0–W2) + contrat d'interopérabilité hors-processus.

### Schéma et énumérations (`C-VER-1`, `SI-10`, `SI-19`)

- `CurrentSchemaVersion = "1.1"` ; `SupportedSchemaVersions = {"1.0","1.1"}`.
- Extensions fermées uniquement : `ErrorKind.ekStale = "stale"` (`C2`), `NodeCategory.ncHuman = "human"` (`C9`).
- `RunStatus.rsWaiting = "waiting"` persisté en `"1.1"` ; rejeté par un lecteur `"1.0"` (`SI-19`).

### Phase 2 — clauses livrées (ancre `2f34e56`, M7–M10)

| Clause | Contenu |
| --- | --- |
| `C1` | Contrats de charge utile (`core/payload.nim`), admission et `RoleSpec.outputContract` (`SI-13`) |
| `C2` | Baux d'activation atomiques, epochs, `LeaseStore` / Store conditionnel (`SI-11`) |
| `C3` | LICENSE MIT, CI GitHub Actions, hygiène documentaire, ratification `SI-5` |
| `C4` | Checkpoint `"1.1"` multi-run, reprise, effets inconnus (`SI-12`) |
| `C5` | `AccountingSink` micro-USD ; `BudgetTracker` consommateur (`SI-15`) |
| `C6` | EventSink NDJSON `"1.1"`, saturation bornée (`SI-14`) |
| `C7` | Politiques de jointure, attente bornée `csQueue` (`SI-17`) |
| `C8` | Builder programmatique et sous-graphes |
| `C9` | Porte humaine `ncHuman`, statut `rsWaiting` |
| `C10` | Grammaire fermée des conditions d'arête |
| `C11` | Découpage modules / suites sous plafond 20 KiB (`SI-16`) |
| `C12` | Adaptateurs nimagent optionnels (`SI-18`) |

### Reprise W0–W1 (`SI-20`)

- **W0** (`072b371`, merge `6fbaefb`) : note d'état SI-20, audit CI/C11.3, ratifications propriétaire (`C3.4`, `C-VER-1`, `C9`, `SI-5`, `SI-10`, `SI-19`).
- **W1** : découpage `types` (`SI-21`), `joins`/`resume`/`events`/`control`, suites de tests <= 20 KiB, négatifs saturation/bail (`C2`/`C6`/`C7`), matrice `docs/AC_COVERAGE.md` + gate CI (PR #23, merge `e6d540f`), CI parallèle (build / unit / e2e tiers / replay).

### Interopérabilité W2 (`SI-22`, `cd4e1e1`)

- `docs/INTEROP.md` : clés de bail Store, matrice Checkpoint `SI-12`, NDJSON `"1.1"`, `rsWaiting`/`SI-19`, Trace/Graph, politique `C-VER-1`.
- Consommateur naïf `tests/ci/consumer_conformance.py` (stdlib Python **sous `tests/` uniquement**, hors code produit Nim) + job CI `interop-consumer`.

### Politique CI (`SI-23`)

- Suite offline complète réservée aux changements de code / tests / workflow ; documentation et bump `nimgraph.nimble` seuls n'enclenchent plus la CI (`paths-ignore`).

### Documentation produit

- Spécifications : `docs/SPEC.md`, `docs/SPEC2.md`, `docs/SPEC-ISSUES.md` (`SI-1`–`SI-33`).
- Couverture AC : `docs/AC_COVERAGE.md`.
- Interop : `docs/INTEROP.md`.

## [0.1.0] — Phase 1 (M0–M6)

Livraison v1 avant Phase 2 (`schemaVersion "1.0"`).

- Noyau autonome `src/core` (ids, state, delta, graph, validate, runtime, trace, checkpoint) ; zéro héritage (`D7`, `I1`) ; mutation uniquement par `Delta` (`D2`).
- Canaux fermés (`csDirect`, `csBroadcast`, `csQueue`, `csLatest`, `csBarrier`), admission d'enveloppes, échec fermé (`D6`).
- Rôles JSON (`I8`), motifs composables (SPEC 10), CLI `orch` / `nimgraph` non interactive (`SI-3`), rendu juxtaposé ANSI.
- Fournisseurs LLM mock/replay/Gemini/OpenAI-compat ; outils dev/web/doc/sql ; budget EUR (`R36`, `SI-8`).
- Exécution concurrente par super-étape via `Executor` injecté (`SI-2`) ; arbitrages Q1–Q4 dans `SI-5`–`SI-8`.
- SPEC reconstruite (`SI-1`) ; dépendances Nimble externes absentes (`SI-4`, `SI-9`).
