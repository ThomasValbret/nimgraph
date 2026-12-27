<img src="https://raw.githubusercontent.com/ThomasValbret/ThomasValbret/4230ac3aebfb220a2c186a7b709fa870a9024b19/images/nimgraph.webp" width="100%" alt="Un réseau de nœuds en laiton">

# `nimgraph`

[Architecture](#architecture-et-règles-de-dépendance) · [Compilation et tests](#compilation-et-tests)

**Version `0.2.2`** — pin recommandé via l'étiquette annotée [`v0.2.2`](https://github.com/ThomasValbret/nimgraph/releases/tag/v0.2.2) (historique [`v0.2.0`](https://github.com/ThomasValbret/nimgraph/releases/tag/v0.2.0) ; voir [CHANGELOG.md](CHANGELOG.md)).

Cadre modulaire d'exécution de graphes multi-nœuds agentiques en Nim (>= 2.4.0, sans dépendance Nimble externe) doté d'une interface CLI non interactive (`orch` / `nimgraph`) à rendu ANSI coloré multi-interlocuteurs juxtaposé. Le code produit est exclusivement Nim ; Python n'intervient que dans les suites de tests / CI.

La spécification normative fait autorité dans [docs/SPEC.md](docs/SPEC.md) (v1) et [docs/SPEC2.md](docs/SPEC2.md) (Phase 2, `C1`–`C12`) ; règles d'ingénierie dans [AGENTS.md](AGENTS.md) ; contrat d'interopérabilité hors-processus dans [docs/INTEROP.md](docs/INTEROP.md).

---

## Architecture et règles de dépendance

```text
           src/cli/ (orch / nimgraph : ControlSpec, rendu juxtaposé ANSI, exécution)
           /   |   \     \
          v    v    v     v
   src/motifs/  src/llm/  src/tools/  src/store/
      |    \       (indépendants de src/core/)
      v     v
src/roles/  src/channels/
      \     /
       v   v
     src/core/   (noyau autonome : ids, state, delta, graph, validate, runtime, trace, checkpoint)
```

Principes structurants (`D1`–`D7`, `I1`–`I10`, `R1`–`R2`) :

- **Zéro héritage de classes (`D7`, `I1`)** : aucune classe `of RootObj` / `of Exception` ; interfaces par enregistrements de closures et objets variants.
- **Séparation des trois plans (`D1`, `I10`, `SPEC 5.4`)** : Contrôle (`mkControl` / `mkError`), Données (`Slot`s + `Delta` + `mkData`) et Info (`mkInfo` strictement observateur).
- **Mutation d'état par `Delta` (`D2`, `R35`)** : le `State` n'est muté que dans `src/core/delta.nim` à la barrière de super-étape triée par `(NodeId, seqInNode)`.
- **Persistance stricte (`I2`, `R9`, `R12`, `C-VER-1`, `SI-10`)** : tout artefact JSON porte `schemaVersion` ∈ `{"1.0","1.1"}` (`CurrentSchemaVersion = "1.1"`) ; version inconnue = rejet explicite ; sérialisation canonique triée.
- **Échec fermé (`D6`, `I9`, `R21`, `R29`)** : aucune exception Nim ne franchit `ToolProvider.run`, `NodeRunner.run` ou le runtime ; toute erreur emprunte une arête `mkError` déclarée ou échoue immédiatement.

---

## Compilation et tests

```bash
# Compiler les binaires bin/orch et bin/nimgraph
nimble build

# Exécuter l'ensemble des suites hors-ligne (tests/test_*.nim)
nimble test

# Vérifier l'autonomie stricte du noyau (I3)
nim c -r --path:src/core tests/test_core_standalone.nim

# Qualifier la suite E2E boîte noire (122 tests hors-ligne)
python3 tests/e2e/run_e2e.py --bin bin/orch --tier all
```

---

## Utilisation de la CLI (`orch` / `nimgraph`)

La surface de contrôle (`src/cli/control.nim`) repose sur une déclaration unique `ControlSpec` gouvernée par `ControlPolicy` (`P1`–`P6`). Les deux binaires `bin/orch` et `bin/nimgraph` partagent le même point d'entrée.

### Sous-commandes

| Commande | Arguments & options principales | Rôle |
|---|---|---|
| `run` | `<graph.json> [--roles <dir>] [--mode mock\|replay\|gemini] [--layout juxtaposed\|stream] [--width <N>] [--no-color] [--max-budget-eur <F>] [--trace <out.json>] [--checkpoint <out.json>] [--prompt <text>] [--concurrency <N>]` | Valide et exécute un graphe |
| `replay` | `<trace.json> [--layout juxtaposed\|stream] [--width <N>] [--no-color]` | Rejoue hors-ligne le rendu d'une trace persistée (`R28`) |
| `validate` | `<graph.json> [--roles <dir>]` | Vérifie `schemaVersion`, `V1`–`V8`, cycles bornés et rôles |
| `inspect` | `<artifact.json>` | Résume un `GraphDef`, `TraceFile` ou `Checkpoint` |
| `nodes` | *(aucun)* | Liste les `NodeCategory` fermées (dont `human` en `"1.1"`, `C9`/`SI-10`) et les 17 outils canoniques |
| `motifs` | *(aucun)* | Liste les 8 motifs composables |
| `demo` | `[--motif panel\|debate\|devteam] [--mode mock\|gemini] [--layout juxtaposed\|stream] [--width <N>] [--no-color] [--prompt <text>]` | Exécute une démonstration multi-interlocuteurs intégrée |
| `help` | `[subcommand]` | Affiche l'aide générée depuis `ControlSpec` |

Codes de sortie (`P5`) : `0` succès, `1` erreur de validation/exécution/fichier/budget/schéma, `2` erreur d'usage CLI ou de politique `ControlPolicy`.

---

## Rendu coloré juxtaposé multi-interlocuteurs (`P6`, `R3`, `R38`)

Le moteur `src/cli/renderer.nim` assigne une couleur ANSI unique par `InterlocutorId` (en privilégiant la couleur déclarée dans `RoleSpec.color`, avec repli sur palette étendue) :

- **`--layout juxtaposed`** (défaut lorsque `interlocutors >= 2` et `--width >= 40`) : affiche des colonnes côte à côte séparées par `|`, avec en-têtes colorés, séparateur `---+---` et découpe UTF-8 / runes consciente des largeurs CJK/emoji et des séquences `\e[...m`.
- **`--layout stream`** (ou repli automatique si `--width < 40` ou interlocuteur unique) : flux chronologique `[interlocutor] message`.
- **`--no-color`** ou variable `NO_COLOR` non vide : supprime toute séquence `\e[...m`.

```bash
./bin/orch demo --motif panel --mode mock --layout juxtaposed --width 100
./bin/orch demo --motif debate --mode mock --layout stream --no-color
```

---

## Les 8 motifs composables (`SPEC 10`)

Construits par composition pure dans [src/motifs/motifs.nim](src/motifs/motifs.nim) :

1. `sequential` : chaîne linéaire `start -> ... -> end` sur `csDirect`
2. `router` : aiguillage conditionnel déclaratif via `ncRouter`
3. `fanOutFanIn` : diffusion `csBroadcast` vers N branches concurrentes + barrière `csBarrier` + `ncMerge`
4. `critiqueLoop` : boucle bornée producteur ↔ critique avec `ncRouter`
5. `toolLoop` : boucle bornée modèle (`ncLlm`) ↔ outil (`ncTool`, arête `R15`)
6. `supervisor` : délégation du modérateur aux spécialistes et synthèse
7. `concurrentPanel` : panel parallèle multi-interlocuteurs juxtaposé
8. `debate` : débat multi-tours avec barrière `csBarrier` réinitialisée et consensus du modérateur

---

## Les 17 outils canoniques (`SPEC 8.3`)

- **Équipe dev (8)** : `dev_file_read`, `dev_file_write`, `dev_file_list`, `dev_text_search`, `dev_git_status`, `dev_git_diff`, `dev_git_log`, `dev_shell` (confinés au workspace)
- **Recherche web (2)** : `web_search`, `web_fetch` (fixtures hors-ligne par défaut + garde SSRF)
- **Documentation (4)** : `doc_index`, `doc_search`, `doc_extract`, `doc_check`
- **Vérifications SQLite3 (3)** : `sql_query`, `sql_schema`, `sql_check` (liaison dynamique `libsqlite3.so.0`, garde lecture seule + `PRAGMA integrity_check`)

---

## Rôles JSON et graphes d'exemples

Les rôles déclaratifs résident dans `roles/` (ex. [roles/architect.json](roles/architect.json), [roles/developer.json](roles/developer.json), [roles/reviewer.json](roles/reviewer.json), [roles/researcher.json](roles/researcher.json), [roles/sql_auditor.json](roles/sql_auditor.json), [roles/moderator.json](roles/moderator.json)).

Trois graphes d'exemples exécutables hors-ligne sont fournis dans `examples/` :

- [examples/dev_team_panel.json](examples/dev_team_panel.json) : panel concurrent (`architect`, `developer`, `reviewer`) suivi de la synthèse du `moderator`.
- [examples/doc_sql_audit.json](examples/doc_sql_audit.json) : exécution parallèle de `doc_index`, `doc_check` et `sql_check` (`:memory:`) réunis sur barrière `csBarrier`.
- [examples/debate_demo.json](examples/debate_demo.json) : débat borné en deux tours avec consensus final.

```bash
./bin/orch validate examples/dev_team_panel.json --roles roles
./bin/orch run examples/dev_team_panel.json --roles roles --mode mock --layout juxtaposed --width 100
./bin/orch run examples/doc_sql_audit.json --roles roles --mode mock --layout juxtaposed --width 100
./bin/orch run examples/debate_demo.json --roles roles --mode mock --layout juxtaposed --width 100
```

---

## Mode Gemini borné et hygiène des secrets (`R36`, `R37`)

- Les tests unitaires, d'intégration et E2E s'exécutent 100 % hors-ligne via `--mode mock` ou `--mode replay`.
- `--mode gemini` lit la clé API uniquement depuis `--keys <path>`, `NIMGRAPH_KEYS`, `.keys` dans le workspace courant ou `GEMINI_API_KEY`, et échoue en mode fermé (`exit 1`) si aucune clé n'est disponible.
- `BudgetTracker` impose un plafond strict `< 10.0 EUR` (`--max-budget-eur`) sur tout appel LLM.
- `.keys`, `*.keys` et `.env*` sont ignorés par Git (`.gitignore`) et caviardés (`[REDACTED]`) automatiquement sur `stdout`, `stderr`, sorties d'outils, traces et checkpoints. Voir [docs/SPEC-ISSUES.md](docs/SPEC-ISSUES.md) pour le journal de réconciliation de la spécification (`SI-1`–`SI-23`).

---

## Versionnement et pin consommateur

| Artefact | Valeur |
| --- | --- |
| Paquet (`nimgraph.nimble`) | `0.2.2` |
| Étiquette Git (pin nimFactory) | `v0.2.2` (recommandé) ; historique `v0.2.0` |
| `schemaVersion` courante | `"1.1"` (`C-VER-1`, `SI-10`) |
| Journal | [CHANGELOG.md](CHANGELOG.md) |
| Interop hors-processus | [docs/INTEROP.md](docs/INTEROP.md) (`SI-22`) |
