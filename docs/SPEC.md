# Spécification normative — `nimgraph` v1

Ce document est l'unique source de vérité normative pour le dépôt `nimgraph` (voir `AGENTS.md`). Tout module, test ou révision doit référencer les identifiants de clauses (`D`, `I`, `R`, `T`, `V`, `P`, `Q`, `M` et sections numérotées) définis ci-dessous. Pour la Phase 2 (`M7`–`M10`), ce document est complété par `docs/SPEC2.md` et les ratifications consignées dans `docs/SPEC-ISSUES.md`.

---

## 1. Périmètre, objectifs et réconciliation v1 (`SPEC 1`)

`nimgraph` est un cadre d'exécution de graphes multi-nœuds agentiques écrit en Nim (>= 2.4.0, sans dépendance Nimble externe) et doté d'une interface en ligne de commande (CLI) non interactive à rendu coloré multi-interlocuteurs.

La version 1 couvre :
- un noyau autonome (`src/core/`) exécutant des graphes dirigés à trois plans (Contrôle, Données, Info) ;
- l'exécution concurrente par super-étapes de branches indépendantes avec barrière de validation atomique et déterministe ;
- cinq sémantiques de canaux (`src/channels/`) ;
- la persistance stricte versionnée (`src/store/`) ;
- des fournisseurs LLM (`src/llm/`) avec modes mock, rejeu, Gemini `v1beta`, OpenAI-compatible et garde budgétaire stricte sous 10 EUR ;
- des catalogues d'outils étendus (`src/tools/`) : outils d'équipe de développement, recherche web avec garde SSRF, outils documentaires et vérifications SQLite3 en lecture seule ;
- des rôles déclaratifs JSON (`src/roles/`) et huit motifs composables (`src/motifs/`) ;
- une surface de contrôle déclarative (`ControlSpec`, `ControlPolicy`) et un rendu CLI ANSI juxtaposé côte à côte (`src/cli/`).

Exclusions explicites de la version 1 :
- mémoire longue durée persistante inter-sessions hors artefacts explicites (`State`, `Checkpoint`, `TraceFile`) ;
- interface graphique (GUI) ou TUI plein écran interactive (`ncurses`, serveur HTTP persistant, watcher de fichiers) ;
- distribution multi-processus ou multi-hôtes.

Les divergences entre le rectificatif architectural initial d'un SDK antérieur (non conservé dans le dépôt), `AGENTS.md` et les exigences `nimgraph` sont consignées intégralement dans `docs/SPEC-ISSUES.md` (`SI-1` à `SI-16`).

---

## 2. Principes directeurs (`D1`–`D7`)

- **D1 — Séparation stricte des trois plans** : Toute communication passe par les trois plans (Contrôle, Données, Info). Aucun appel direct entre nœuds n'est permis.
- **D2 — Mutation d'état exclusivement par `Delta`** : Le `State` est immuable hors de `core/delta.nim`. Toute écriture passe par `applyDelta` / `applyDeltas`, avec champs internes non exportés.
- **D3 — Déterminisme et reproductibilité** : À graine (`Rng`), horloge (`Clock`), réponses fournisseurs et topologie identiques, l'exécution produit le même état final et une trace rejouable bit à bit (`trace.json`).
- **D4 — Isolation du noyau et inversion de dépendance** : `core` ne dépend d'aucun adaptateur concret (`llm`, `tools`, `store`, `roles`, `motifs`, `channels`, `cli`).
- **D5 — Typage fort des identifiants** : `NodeId`, `EdgeId`, `SlotId`, `RunId`, `ChannelId` et `InterlocutorId` sont des types `distinct string` incompatibles entre eux.
- **D6 — Échec fermé (fail-closed)** : Toute violation de contrat, version inconnue, saturation de canal ou erreur non routée produit un événement d'erreur explicite (`mkError` / `RuntimeError`) et emprunte un chemin d'erreur déclaré ; en l'absence de chemin d'erreur déclaré, l'exécution échoue immédiatement (`rsFailed`). Interdiction d'ignorer ou de corriger silencieusement une anomalie.
- **D7 — Zéro héritage de classes** : Aucun `of RootObj`, `of CatchableError` ou `of Exception` dans tout le dépôt. Le polymorphisme repose exclusivement sur des enregistrements de closures (`proc` fields) et des objets variants.

---

## 3. Invariants architecturaux (`I1`–`I10`)

- **I1 — Enregistrements de closures et types valeurs** : Les interfaces (`Rng`, `Clock`, `EventSink`, `Executor`, `NodeRunner`, `ChannelRouter`, `LlmClient`, `ToolProvider`, `Store`) sont des `object` à champs `proc {.gcsafe.}`.
- **I2 — Versionnement strict `schemaVersion`** : Tout artefact JSON persisté (`GraphDef`, `RoleSpec`, `TraceFile`, `Checkpoint`, `State`, `Envelope` portant un champ version, `Snapshot`) exige `schemaVersion == "1.0"` (`CurrentSchemaVersion`). Toute version absente, non textuelle ou différente échoue en mode fermé (`ekVersion`).
- **I3 — Noyau compilable seul** : `src/core/` compile et passe sa suite autonome via `nim c -r --path:src/core tests/test_core_standalone.nim` (avec `--threads:on` et `--threads:off`) sans aucun import hors `std` pur et `./*`.
- **I4 — Zéro closure sérialisée** : Aucune closure n'est sérialisée dans un graphe, un checkpoint ou une trace. Les nœuds exécutables référencent un `factoryId: string` résolu via un registre à l'exécution.
- **I5 — Extensibilité bornée via `meta`** : Aucun champ utilitaire ad hoc n'est ajouté aux structures gelées du noyau ; les métadonnées libres vivent dans `meta: JsonNode`.
- **I6 — Énumérations fermées en 1.x** : `NodeCategory`, `MessageKind` et `ChannelSemantics` sont fermées en version 1.x.
- **I7 — Injection des effets externes** : Aléa (`Rng`), horloge (`Clock`), diffusion d'événements (`EventSink`), exécuteur (`Executor`), client LLM (`LlmClient`) et outils (`ToolProvider`) sont injectés. `core`, `channels`, `roles`, `motifs` n'importent jamais `os`, `times`, `random`, `httpclient`, `envvars` ni `std/threadpool`.
- **I8 — Prompts et rôles externes en JSON** : Les prompts système et définitions de rôles résident dans des fichiers JSON (`roles/*.json`), jamais en dur dans le code.
- **I9 — Étanchéité des frontières d'erreur** : Aucune exception Nim ne traverse la frontière d'un `ToolProvider.run`, d'un `NodeRunner.run` ou du runtime.
- **I10 — Trois plans non fongibles** : Le plan Contrôle pilote l'activation, le plan Données véhicule l'état structuré, le plan Info est strictement observateur.

---

## 4. Modèle de données, identifiants et état

### 4.1 Identifiants (`src/core/ids.nim`)
- `NodeId* = distinct string`
- `EdgeId* = distinct string`
- `SlotId* = distinct string`
- `RunId* = distinct string`
- `ChannelId* = distinct string`
- `InterlocutorId* = distinct string`

Chaque identifiant expose `$`, `==`, `<`, `cmp`, `hash`, `isEmpty` et `toJson`.

### 4.2 Énumérations fermées et auxiliaires (`src/core/types.nim`)
- `CurrentSchemaVersion* = "1.0"`
- `NodeCategory* = enum` (`I6`) : `ncStart = "start"`, `ncEnd = "end"`, `ncLlm = "llm"`, `ncTool = "tool"`, `ncRouter = "router"`, `ncMerge = "merge"`, `ncSubgraph = "subgraph"`.
- `MessageKind* = enum` (`I6`) : `mkControl = "control"`, `mkData = "data"`, `mkInfo = "info"`, `mkError = "error"`.
- `ChannelSemantics* = enum` (`I6`) : `csDirect = "direct"`, `csBroadcast = "broadcast"`, `csQueue = "queue"`, `csLatest = "latest"`, `csBarrier = "barrier"`.
- `ConflictPolicy* = enum` : `cpFailClosed = "fail_closed"`, `cpNodeIdOrder = "node_id_order"`.
- `DeltaOp* = enum` : `doSet = "set"`, `doDelete = "delete"`, `doMergeObject = "merge_object"`, `doAppend = "append"`.
- `SlotType* = enum` : `stAny = "any"`, `stString = "string"`, `stInt = "int"`, `stFloat = "float"`, `stBool = "bool"`, `stJsonObject = "object"`, `stJsonArray = "array"`.
- `ErrorKind* = enum` : `ekValidation`, `ekVersion`, `ekContract`, `ekChannel`, `ekNode`, `ekBudget`, `ekTimeout`, `ekUnknown`.
- `RunStatus* = enum` : `rsPending`, `rsRunning`, `rsCompleted`, `rsFailed`.

### 4.3 `State` et `Delta` (`src/core/delta.nim`, `src/core/state.nim`)
- `State` est défini dans `src/core/delta.nim` avec champs privés (`declared`, `slots`, `version`) et réexporté en lecture seule par `src/core/state.nim` (`D2`).
- `applyDelta(state, delta)` valide : (1) existence de `slotId` dans `declared`, (2) compatibilité `SlotType` et `DeltaOp`, (3) interdiction de `doDelete` si `SlotDecl.required == true`, puis clone et canonicalise le JSON avant stockage et incrémente `version`.
- `applyDeltas(state, deltas, policy)` trie une copie des deltas par `(sourceNode, seqInNode)`. La politique effective pour un slot est `SlotDecl.conflictPolicy` si renseignée (`some`), sinon `policy` (`graph.conflictPolicy`). Sous `cpFailClosed`, toute écriture d'un même `SlotId` par au moins deux `sourceNode` distincts dans le même lot échoue en mode fermé sans modifier `state`. Sous `cpNodeIdOrder`, les écritures sont appliquées séquentiellement dans l'ordre trié `(sourceNode, seqInNode)`. L'application est atomique : si un delta échoue, `state` reste inchangé.

---

## 5. Trois plans, enveloppes et canaux (`SPEC 5.4`, `SPEC 5.6`)

### 5.1 Plan Contrôle (`mkControl`, `mkError`)
Active les nœuds cibles et transporte les signaux de routage (`ncRouter`), d'erreur (`mkError`) et de terminaison (`ncEnd`).

### 5.2 Plan Données (`Slot`, `Delta`, `mkData`)
Les données persistantes intra-exécution résident dans les `Slot`s de `State` (mutés par `Delta`) ; les données transitoires entre nœuds voyagent dans `Envelope` (`mkData`) sur des arêtes déclarées.

### 5.3 Routage et arêtes (`EdgeDef`)
Une arête relie `fromNode` à `toNode` via `channelId` pour un `kind` donné (`mkControl`, `mkData` ou `mkError`).

### 5.4 Plan Info (`mkInfo`, `SPEC 5.4`)
- `mkInfo` est réservé exclusivement à l'observabilité (`InfoEvent` émis via `EventSink` ou collecté dans `NodeOutcome.info`).
- Aucune arête (`EdgeDef`) ni aucun canal (`ChannelDef.allowedKinds`) ne peut transporter `mkInfo`.
- Aucun nœud ne consomme `mkInfo` ni ne prend de décision de routage à partir d'un `InfoEvent`.

### 5.5 Admission des enveloppes (`R7`–`R10`, `T7`)
Toute enveloppe admise par un canal satisfait :
- **R7 (Identité et origine)** : `env.id` non vide, `env.fromNode` non vide, `env.channelId` déclaré dans le graphe.
- **R8 (Plan et autorisation d'arête)** : `env.kind != mkInfo` (`SPEC 5.4`), `env.kind` autorisé par `ChannelDef.allowedKinds`, et au moins une arête déclarée correspond à `(env.fromNode, env.channelId, env.kind)` (ainsi que `env.toNode` si renseigné).
- **R9 (Intégrité et version de charge)** : `env.payload != nil` ; si `env.schemaVersion` est présent il vaut `"1.0"`, et si `env.payload` est un objet JSON contenant `"schemaVersion"`, celui-ci vaut `"1.0"`.
- **R10 (Capacité et sémantique de canal)** : respect des bornes de capacité et de cible propres à chaque `ChannelSemantics`.

### 5.6 Sémantiques de canal (`SPEC 5.6`)
- **`csDirect`** : livraison point à point vers un destinataire unique non ambigu (`env.toNode` ou unique arête sortante). Si `capacity > 0` et la file est pleine : rejet fermé (`ekChannel`).
- **`csBroadcast`** : duplique (clone JSON isolé) l'enveloppe vers chaque abonné sortant de `channelId` ; vérifie `capacity` par abonné si `capacity > 0`.
- **`csQueue`** : file FIFO bornée exigeant `capacity > 0` (défaut recommandé : 64). Tout dépassement échoue en mode fermé (`ekChannel`).
- **`csLatest`** : tampon de taille 1 conservant uniquement la dernière enveloppe reçue et la livrant une seule fois lors du drainage suivant.
- **`csBarrier`** : attend la réception d'une enveloppe de chaque producteur déclaré sur `channelId` avant de libérer le lot trié par `(fromNode, edgeId)`, puis réinitialise la barrière pour le cycle suivant. Un doublon d'un même producteur avant libération échoue en mode fermé (`ekChannel`).

---

## 6. Validation statique, persistance, trace et reprise (`V1`–`V8`)

La fonction `validateGraph` (`src/core/validate.nim`) vérifie :
- **V1** : `graph.schemaVersion == "1.0"` (`I2`, `R9`).
- **V2** : `nodes` non vide ; unicité et non-vacuité de `NodeId`, `EdgeId`, `SlotId`, `ChannelId`.
- **V3** : présence d'au moins un nœud `ncStart` (`entryNode` existant de catégorie `ncStart`) et d'au moins un nœud `ncEnd`.
- **V4** : toutes les arêtes référencent des nœuds et canaux existants ; aucune arête ni canal n'autorise `mkInfo` (`SPEC 5.4`).
- **V5** : tout `SlotId` dans `NodeDef.reads`, `NodeDef.writes` et `EdgeDef.slotId` est déclaré dans `GraphDef.slots`.
- **V6** : `maxSteps > 0` (les cycles sont autorisés sous borne `maxSteps` et signalés dans `ValidationResult.hasCycles`) ; les canaux `csQueue` ont `capacity > 0`.
- **V7** : les arêtes `mkError` (ou `isErrorEdge == true`) ciblent des nœuds valides non-`ncStart` ; si `strictErrorPaths == true` ou `node.meta{"requireErrorEdge"} == true`, le nœud possède une arête `mkError` sortante. Les nœuds `ncEnd` n'ont aucune arête sortante `mkControl`/`mkData` ; les nœuds `ncRouter` ont au moins une arête sortante.
- **V8** : tout nœud exécutable non `ncStart`/`ncEnd` possède un `factoryId` non vide (résolu à l'exécution dans le registre).

Sérialisation (`graph.nim`, `trace.nim`, `checkpoint.nim`, `state.nim`) : clés JSON triées récursivement (`R12`), collections triées par identifiant, zéro closure (`I4`), `schemaVersion == "1.0"` obligatoire (`I2`).

---

## 7. Exécution concurrente par barrière et rejeu

À chaque super-étape `step < graph.maxSteps` :
1. Les nœuds prêts sont triés par `NodeId` croissant.
2. Chaque nœud prêt reçoit un `NodeContext` isolé contenant un `stateSnapshot` profondément cloné (aucun partage de `JsonNode` entre threads sous `--mm:orc`), son `inbox` triée, et des wrappers `Rng`/`Clock`/`emitInfo` protégés par verrou (`std/locks`).
3. L'`Executor` injecté exécute le lot :
   - `sequentialExecutor` exécute séquentiellement ;
   - `concurrentExecutor` exécute via `Thread[T]` (`std/typedthreads`) et `std/locks` sous `when compileOption("threads"):` (avec repli séquentiel si `--threads:off`), sans jamais utiliser `std/threadpool`. Toute exception interne est capturée dans le worker en `RuntimeError` (`R29`).
4. À la barrière de fin de super-étape, les résultats `NodeOutcome` sont triés par `NodeId` croissant (`R12`) :
   - toute enveloppe sortante `mkInfo` est rejetée en mode fermé (`SPEC 5.4`) ;
   - les `InfoEvent` sont horodatés et émis dans l'ordre `(NodeId, index)` vers `EventSink` ;
   - les nœuds en erreur émettent `teError` et routent sur leur arête `mkError` si déclarée, sinon arrêtent le graphe (`rsFailed`, `D6`) ;
   - tous les `Delta` des nœuds sains sont appliqués atomiquement dans `core/delta.nim` selon la politique effective par slot (`SlotDecl.conflictPolicy` si présente, sinon `graph.conflictPolicy`) ;
   - les enveloppes sortantes valides sont admises et drainées via `ChannelRouter` pour former les prochains nœuds prêts.
5. Si `readyNodes.len > 0` lorsque `step == graph.maxSteps`, l'exécution échoue en mode fermé (`ekTimeout`).
6. **Rejeu (`replayTrace`, `R28`)** : vérifie `schemaVersion == "1.0"`, reconstruit l'état depuis `initialState`, réapplique chaque `Delta` enregistré via `core/delta.nim`, réémet les `InfoEvent` vers `EventSink` et vérifie l'égalité canonique avec `finalState`.

---

## 8. Fournisseurs externes et nœuds étendus (`SPEC 8.3`, `SPEC 8.4`)

### 8.1–8.2 Indépendance (`R1`, `R2`)
`src/llm/`, `src/tools/` et `src/store/` n'importent jamais `src/core/`. Les adaptateurs reliant ces fournisseurs à `NodeRunner` résident dans `src/roles/` et `src/cli/`.

### 8.3 Contrats des fournisseurs (`SPEC 8.3`)
- **`LlmClient`** : `lpMock`, `lpReplay`, `lpGemini` (API REST `v1beta` via TLS), `lpOpenAiCompat`. Chargeur `.keys` sécurisé hors dépôt. `BudgetTracker` strict plafonné à `< 10.0 EUR` pour les tests live.
- **`ToolProvider`** : `listTools()` et `run(name, args): ToolResult` (ne lève jamais d'exception, `R21`, `R29`).
  - Équipe dev : `dev_file_read`, `dev_file_write`, `dev_file_list`, `dev_text_search`, `dev_git_status`, `dev_git_diff`, `dev_git_log`, `dev_shell` (confinés au workspace).
  - Recherche web : `web_search`, `web_fetch` (mode fixture hors-ligne par défaut + garde SSRF bloquant IP privées/loopback/link-local en mode live).
  - Documentation : `doc_index`, `doc_search`, `doc_extract`, `doc_check`.
  - Vérifications SQL : `sql_query`, `sql_schema`, `sql_check` via liaison dynamique `std/dynlib` sur `libsqlite3.so.0` (mode lecture seule / `PRAGMA integrity_check`).
- **`Store`** : `saveJson` / `loadJson` avec contrôle `schemaVersion == "1.0"` et sérialisation canonique triée.

### 8.4 `RoleSpec` et fabriques sans état (`SPEC 8.4`, `R31`, `R32`)
`RoleSpec` est chargé depuis des fichiers JSON versionnés (`roles/*.json`). Les fabriques (`ncLlm`, `ncTool`, `ncRouter`, `ncMerge`, `ncSubgraph`) sont sans état inter-tours : toute mémoire persistante entre tours transite par les `Slot`s de `State` (`R31`).

---

## 9. Primitives de composition de sous-graphes (`SPEC 9`)

Un nœud `ncSubgraph` encapsule un `GraphDef` enfant autonome validé selon `V1`–`V8`. La liaison des slots d'entrée/sortie est déclarative (`reads`/`writes`), les erreurs non interceptées dans le sous-graphe remontent selon `D6` sur l'arête `mkError` du nœud `ncSubgraph` parent, sans aucun raccourci contournant les trois plans (`R34`).

---

## 10. Les huit motifs composables (`SPEC 10`)

Chaque motif est construit exclusivement par assemblage des constructions des sections 5 à 9 (`R34`) :
1. **`sequential`** : chaîne linéaire `start -> n1 -> ... -> nk -> end`.
2. **`router`** : aiguillage conditionnel via `ncRouter` vers une branche cible.
3. **`fanOutFanIn`** : diffusion `csBroadcast` vers N branches concurrentes suivie d'une barrière `csBarrier` + nœud `ncMerge`.
4. **`critiqueLoop`** : boucle producteur <-> critique bornée par `maxSteps` avec sortie conditionnelle par `ncRouter`.
5. **`toolLoop`** : boucle modèle (`ncLlm`) <-> exécuteur d'outils (`ncTool`, arête `R15`) jusqu'à réponse finale.
6. **`supervisor`** : superviseur `ncRouter`/`ncLlm` déléguant dynamiquement aux travailleurs spécialisés et consolidant sur `ncMerge`.
7. **`concurrentPanel`** : panel de plusieurs interlocuteurs (`InterlocutorId`) s'exécutant concurremment via `fanOutFanIn` et émettant des `InfoEvent` distincts pour l'affichage juxtaposé.
8. **`debate`** : tours structurés de débat multi-interlocuteurs (`fanOutFanIn` + modérateur/juge + boucle bornée `critiqueLoop`).

### Variante `debate` à arbitrage de locuteur (`W5.3`, `SI-33`, SPEC2 `C-VER-1`)

Composition additionnelle du motif `debate` (huitième motif inchangé ; `MotifKind` reste à huit valeurs, `R33`/`C-VER-1`) : fabrique `buildDebateArbitrationMotif*` dans `src/motifs/motifs_debate_arb.nim` (exportée par la façade `motifs`, hors `buildMotif`/`listMotifs`). Aucune nouvelle sémantique de canal ni aucun nouveau cas d'énumération.

- **Modérateur-sélecteur** (`ncLlm`, rôle `moderator_selector`, schéma `"1.1"`) : `outputContract` / `payloadContract` ferment `content` sur la somme encodée en énumération C1 `continuer:<siège> | cloturer` (sièges déclarés : `architect`, `reviewer`, `pass` ; optionnellement `duel_a`, `duel_b`). Coût documenté : `one_moderator_call_per_turn` (`GraphDef.meta`, `RoleSpec.outputContract.meta`).
- **Aiguillage** : `ncRouter` lit le slot `selection` et n'emprunte que des arêtes déclarées vers les sièges, la passe typée ou la clôture ; aucun participant hors sièges déclarés.
- **Tribune `floor.log`** (`SI-33`) : `ChannelDef` nommé `floor.log` en `csQueue` (capacité 64) — `csAppendLog` n'est pas dans la somme fermée `ChannelSemantics` (`I6`/`R33`) ; accumulation déterministe dans le slot `floor_log` via `ncMerge` (`mergeMode=concat`, `sourceSlots=[floor_log,last_act]`), un puits par siège pour réarmement `all_required`.
- **Passe typée** : slot `pass_token` (valeur `"pass"`), nœud `typed_pass` sans appel LLM, retour au modérateur via la tribune.
- **Duel optionnel** (`includeDuel=true`) : sièges et routes `duel_a` / `duel_b` ajoutés ; sans duel, une sélection `continuer:duel_*` échoue en mode fermé au routage (comportement voulu, `SI-33`).
- **Bornes** : `maxTurns` (porte `turn_gate`) et `maxSteps` ; pas d'interruption mid-génération.

### Variante `debate` vif à interruption déterministe (`SI-36`, `SI-33`, `SI-35`)

Composition additionnelle hors `MotifKind` (huit valeurs inchangées) : fabrique `buildLiveDebateMotif*` dans `src/motifs/motifs_live_debate.nim` (exportée par la façade `motifs`, hors `buildMotif`/`listMotifs`). Aucune nouvelle sémantique de canal ni aucun nouveau cas d'énumération ; interruption **jamais** mid-génération (invariant BSP).

- **Deux super-étapes de parole** : (1) nœud d'annonce d'intention (`intent_announce`, appel LLM minuscule) écrit le slot `intent`, commit à la barrière ; (2) nœud de parole (`speech`, génération complète unique) + sièges intercepteurs évaluant l'intention, concurrents dans la même étape.
- **Arbitre d'émission** (`speech.emit`, fabrique `FactorySpeechEmit`) : après barrière, lit `speech` et les slots d'interruption ; règle déclarée dans `NodeDef.config` — `admit` / `truncate` (coupe à la première frontière de phrase après K caractères, sans seconde génération) / `suppress` (au profit de l'intercepteur).
- **Tribune** : réutilise la composition `SI-33` (`floor.log` = `csQueue` nommé capacité 64 + accumulation `ncMerge` concat).
- **Siège humain optionnel** (`includeHumanSeat`) : fenêtre `deadlineMs` (`SI-35`) avec `defaultPayload` = token de passe typé ; placé seul après l'intention pour ne pas bloquer la parole concurrente.
- **Coût** (`GraphDef.meta` / `RoleSpec.outputContract.meta`) : `one_intent_call_plus_one_speech_call_per_turn`, `one_evaluation_per_interceptor_per_turn`.

---

## 11. Contrôle déclaratif, `ControlPolicy` et CLI (`P1`–`P6`)

Cette section intègre et adapte le cadrage déclaratif du contrôle (`ControlSpec`, `ControlPolicy`) défini pour `nimgraph` (cf. `SI-1` dans `docs/SPEC-ISSUES.md`) :
- **P1 — Source unique de vérité (`ControlSpec`)** : les sous-commandes et options autorisées (`run`, `replay`, `validate`, `inspect`, `nodes`, `motifs`, `demo`, `--help`) sont déclarées une seule fois dans un `ControlSpec` qui génère validation, aide `--help` et routage.
- **P2 — Modes d'incorporation (`ControlPolicy`)** : chaque capacité distingue les niveaux `cpStatic` (figé à la compilation), `cpFixed` (figé après construction), `cpBoundedDynamic` (paramètre modifiable dans des bornes explicites, ex. `--max-budget-eur <= 10.0`, `--width >= 20`) et `cpHostAttached` (fourni par l'hôte, ex. `LlmClient`, `ToolProvider`).
- **P3 — Moindre privilège** : une capacité non déclarée ou interdite par `ControlPolicy` est absente de la surface exposée et refusée en mode fermé (code de sortie `2`).
- **P4 — Confinement workspace et SQL** : l'extension du périmètre workspace ou l'activation de modes live requiert une politique explicite de l'hôte, indépendante de la présence d'une CLI.
- **P5 — CLI non interactive et scriptable** : `orch` et `nimgraph` sont strictement non interactifs (aucun TUI plein écran, serveur ou watcher) ; codes de sortie `0` (succès), `1` (erreur d'exécution/validation), `2` (erreur d'usage ou de politique).
- **P6 — Rendu multi-interlocuteurs coloré juxtaposé** : `--layout juxtaposed` (activé par défaut si >= 2 interlocuteurs et largeur >= 40) affiche des colonnes côte à côte séparées par `|` avec couleurs ANSI distinctes par `InterlocutorId` et repli propre UTF-8/ANSI ; `--no-color` supprime toute séquence `\e[...m` ; `--layout stream` affiche un flux chronologique coloré.

---

## 12. Table des règles (`R1`–`R38`) et propriétés de test (`T1`–`T12`)

### Règles normatives
- **R1** : Sens des dépendances `motifs -> roles/channels -> core`.
- **R2** : `llm`, `tools`, `store` indépendants de `core` ; zéro import direct d'aléa/horloge/réseau/env dans `core`, `channels`, `roles`, `motifs`.
- **R3–R6** : Typage distinct des IDs (`D5`), unicité des nœuds/arêtes/slots/canaux (`V2`).
- **R7–R10** : Admission des enveloppes (origine, plan/arête non-`mkInfo`, charge/version `"1.0"`, capacité/cible de canal).
- **R11** : Isolation des snapshots clonés par nœud.
- **R12** : Sérialisation JSON déterministe par tri des clés et collections (jamais d'itération non ordonnée sur `Table`/`HashSet`).
- **R13–R14** : Validation statique complète avant exécution (`V1`–`V8`).
- **R15** : Arête dédiée entre `ncLlm` et `ncTool` dans les boucles d'outils.
- **R16–R20** : Sémantiques exactes des cinq canaux (`csDirect`, `csBroadcast`, `csQueue`, `csLatest`, `csBarrier`).
- **R21** : Aucune exception non capturée depuis `ToolProvider.run`.
- **R22–R27** : Cycle borné par `maxSteps`, cohérence des checkpoints, isolation des sous-graphes.
- **R28** : Rejeu déterministe hors-ligne `orch replay trace.json`.
- **R29** : Aucune exception Nim ne franchit la frontière du runtime.
- **R30** : Toute mutation passe par `core/delta.nim` (`D2`).
- **R31** : `RoleSpec` pure donnée ; aucune mémoire inter-tours dans une globale ou closure.
- **R32** : Rôles et prompts externalisés en JSON.
- **R33** : Énums `NodeCategory`, `MessageKind`, `ChannelSemantics` fermées en 1.x.
- **R34** : Gel des contrats durant un jalon ; aucune contournement noyau pour les 8 motifs.
- **R35** : Exécution concurrente par barrière avec commit trié par `(NodeId, seqInNode)` et `ConflictPolicy`.
- **R36** : Garde budgétaire LLM strictement inférieure à 10 EUR pour les exécutions live.
- **R37** : Hygiène des secrets (`.keys`, `*.keys`, `.env*` toujours non suivis et jamais journalisés).
- **R38** : Rendu CLI ANSI juxtaposé et support `--no-color`.

### Propriétés de test (`T1`–`T12`)
- **T1** : Compilation autonome de `src/core/` (`I3`, `--threads:on` et `--threads:off`) et audit des imports interdits (`R2`).
- **T2** : Zéro héritage (`D7`, `I1`) et immutabilité de `State` hors `core/delta.nim` (`D2`) vérifiés à la compilation.
- **T3** : Déterminisme du commit de `Delta` et politiques `cpFailClosed` / `cpNodeIdOrder` (`R35`).
- **T4** : Rejet fermé de `schemaVersion` manquante ou inconnue sur tous les artefacts (`I2`, `R9`).
- **T5** : Sérialisation canonique déterministe (`R12`, `I4`).
- **T6** : Validation statique `V1`–`V8` et interdiction du routage `mkInfo` (`SPEC 5.4`).
- **T7** : Admission des enveloppes et cinq sémantiques de canal (`R7`–`R10`, `SPEC 5.6`).
- **T8** : Exécution concurrente réelle, équivalence avec l'exécution séquentielle, capture d'exception (`R29`), routage `mkError` (`D6`), checkpoint/reprise et rejeu (`R28`).
- **T9** : Persistance `Store` et fournisseurs `LlmClient` / `BudgetTracker < 10 EUR` (`M2`).
- **T10** : Catalogues d'outils `dev_*`, `web_*`, `doc_*`, `sql_*` sans exception (`M3`, `R21`).
- **T11** : Chargement JSON des rôles (`R31`, `R32`) et exécution des 8 motifs (`M4`, `SPEC 10`).
- **T12** : Surface `ControlSpec`/`ControlPolicy` et rendu CLI coloré juxtaposé (`M5`, `P1`–`P6`, `R38`).

---

## 13. Feuille de route et jalons (`SPEC 13`, `M0`–`M6`)

- **M0** : Cadrage initial.
- **M1** : Gel de la spécification (`docs/SPEC.md`, `docs/SPEC-ISSUES.md`), échafaudage (`nimgraph.nimble`, `config.nims`, `.gitignore`, stubs CLI), noyau autonome (`src/core/*`) et canaux (`src/channels/channels.nim`).
- **M2** : Persistance (`src/store/`) et clients LLM + budget (`src/llm/`).
- **M3** : Nœuds/outils étendus (`src/tools/` : dev, web, doc, SQL).
- **M4** : Rôles JSON (`src/roles/`, `roles/*.json`) et 8 motifs (`src/motifs/`).
- **M5** : CLI déclarative, rendu coloré juxtaposé (`src/cli/`), exemples et documentation.
- **M6** : Qualification E2E complète, durcissement, test smoke Gemini borné `< 10 EUR`, vérification hygiène Git et push.

Les contrats définis dans une section gelée ne sont jamais contournés durant le jalon (`R34`) ; toute divergence constatée est consignée dans `docs/SPEC-ISSUES.md`.

---

## 14. Questions ouvertes et arbitrages (`SPEC 14`, `Q1`–`Q4`)

Les quatre questions ouvertes sont arbitrées pour la v1 et consignées intégralement avec leur justification dans `docs/SPEC-ISSUES.md` (`SI-5` à `SI-8`, avec ratification explicite de `Q1` / `SI-5` au titre de `C3.4`) :
- **Q1 (Conflits de slots concurrents et sélection de rôle)** : résolu via `ConflictPolicy` (`cpFailClosed` par défaut ou `cpNodeIdOrder` explicite) à la barrière de super-étape triée par `(NodeId, seqInNode)`, et sélection de rôle statique/déclarative via `ncRouter`.
- **Q2 (Saturation des canaux)** : résolu par capacité bornée positive (`capacity > 0` pour `csQueue`, défaut 64) et échec fermé (`ekChannel`) à saturation, excepté `csLatest` qui écrase l'unique emplacement.
- **Q3 (Mémoire inter-tours et projection CLI)** : résolu par stockage exclusif de l'état inter-tours dans les `Slot`s (`R31`) et projection CLI exclusivement alimentée par `InfoEvent` (`mkInfo`, `SPEC 5.4`) étiquetés par `InterlocutorId`.
- **Q4 (Fournisseurs natifs vs `NimAgentLibrary` et budget)** : résolu par implémentation native Nim >= 2.4.0 sans héritage (`D7`, `I1`) et garde budgétaire stricte `< 10.0 EUR` sur les appels live via `.keys`.
