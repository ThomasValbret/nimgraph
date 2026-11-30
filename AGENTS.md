# AGENTS.md

Instructions pour tout agent codeur intervenant sur ce dépôt. Ce fichier est normatif. La spécification complète (contrats de types, règles, roadmap) est dans `docs/SPEC.md` : lis-la avant tout travail. Les identifiants de clause (`D`, `R`, `T`, `V`, `I`, `M`, `Q`, `P`, sections numérotées) cités ci-dessous désignent des clauses de `docs/SPEC.md` ; référence-les par leur identifiant dans les commits, tests et messages, sans les paraphraser. Pour la Phase 2 (`M7`–`M10`), `docs/SPEC2.md` complète `docs/SPEC.md` (`C1`–`C12`, `AC1`–`AC12`, `C-VER-1`), et toute divergence ou ratification est consignée dans `docs/SPEC-ISSUES.md` (`SI-1` et suivantes).

## Langue et style

- Code, identifiants, messages de commit : anglais.
- Documentation, commentaires, noms de clauses : français, aligné sur `docs/SPEC.md`.
- Commentaires de code : uniquement pour la justification d'un choix non évident ou le renvoi à une clause (ex. `# R15 : arête tool`). Aucun commentaire qui répète le code.
- Nim : deux espaces d'indentation, `result` implicite interdit (assignation explicite), `proc` exportées avec `*` et doc-comment d'une ligne, `error:` jamais capturé à l'aveugle.

## Carte du projet

```text
src/core/      # noyau : ids, state, delta, graph, validate, runtime, trace, checkpoint, types
src/channels/  # mise en œuvre des sémantiques de canal (SPEC 5.6)
src/roles/     # RoleSpec et fabrique de nœuds LLM (SPEC 8.4)
src/llm/       # LlmClient live et replay (SPEC 8.3)
src/tools/     # ToolProvider (SPEC 8.3)
src/store/     # Store fichiers (SPEC 8.3)
src/motifs/    # fabriques de sous-graphes (SPEC 9, 10)
tests/         # une suite par module, une par clause T
docs/SPEC.md        # spécification, unique source de vérité
docs/SPEC2.md       # spécification Phase 2 (M7-M10, C1-C12)
docs/SPEC-ISSUES.md # arbitrages, ratifications et divergences (SI-1..)
```

Sens des dépendances, bloquant (SPEC R1, R2) : `motifs -> roles/channels -> core`. Les modules `llm`, `tools`, `store` ne dépendent pas de `core`. `core` compile seul. En Phase 2 (`docs/SPEC2.md`), les adaptateurs optionnels (`C12`) restent hors de `core` et sans dépendance Nimble nouvelle (`C12.6`), et tout nouveau module respecte la limite `<= 20 Ko` (`C11.3`).

## Commandes

- Build : `nimble build`
- Tests complets : `nimble test`
- Compilation du noyau seul (contrat I3, à vérifier avant tout commit touchant `core`) : `nim c -r --path:src/core tests/test_core_standalone.nim`
- Exécution d'un graphe : `orch run <graph.json> --roles <dir>` (mode live/mock) ou `orch replay <trace.json>` (mode rejeu, SPEC R28)

Le code produit sous `src/` est exclusivement Nim. Python n'est autorisé que sous `tests/` (suites CI / e2e / consommateur naïf). La CI offline complète (`.github/workflows/ci.yml`) ne doit être attendue ou exigée qu'après un changement de code, de tests ou de workflow d'importance majeure ; les poussées purement documentaires ou de métadonnées paquet sont ignorées par la CI (`SI-23`, `paths-ignore`).

Toute commande de ce dépôt est non interactive et sans interface graphique. N'introduis jamais de TUI, de watcher de fichiers ou de serveur.

## Règles bloquantes

Ces règles échouent la revue d'un changement, sans discussion :

1. Zéro héritage de classes, dans tout le dépôt (D7, I1). Interfaces = enregistrements de closures ou objets variants.
2. Toute écriture de l'état passe par un delta ; jamais de mutation directe du `State` hors de `core/delta.nim` (D2).
3. Aucun appel direct entre nœuds ; communication uniquement par les trois plans (D1, I10).
4. `schemaVersion` sur tout artefact persisté ; version inconnue = rejet explicite, jamais de décodage au mieux (I2, R9). (En M1, `CurrentSchemaVersion* == "1.0"` ; passage à `"1.1"` en M7.3/`C2` selon `C-VER-1.2` et `SI-10`, avec compatibilité ascendante documentée dans `SI-12`.)
5. Échec fermé : toute violation de contrat produit un événement d'erreur et emprunte un chemin d'erreur déclaré (D6). Interdit : ignorer, corriger silencieusement, tenter une récupération improvisée.
6. Aléa, horloge, réseau : uniquement via injection (`Rng`, `Clock`, `LlmClient`, `ToolProvider`) ; jamais d'import direct dans `core`, `channels`, `roles`, `motifs` (I7, R2).
7. Énumérations fermées : aucun ajout de cas à `MessageKind`, `NodeCategory` ou `ChannelSemantics` dans une 1.x (I6, R33). Une extension nécessaire = proposition de révision de spéc (voir plus bas). (Ratifié pour la Phase 2 via `C-VER-1.1` / `C-VER-1.2` et `SI-10` : seules additions fermées autorisées en `"1.1"` : `ErrorKind.ekStale = "stale"` (`C2`) et `NodeCategory.ncHuman = "human"` (`C9`) ; `MessageKind` et `ChannelSemantics` restent strictement fermées en 1.x.)
8. Les prompts et rôles vivent dans des fichiers JSON, pas dans le code (I8, R32).
9. Aucune itération sur `HashSet`/`Table` non ordonnée dans une sortie sérialisée (R12).
10. `core` ne doit jamais dépendre de `llm`, `tools`, `store`, `roles`, `motifs` (R2).

## Méthode de travail

- Une tâche = un module + sa suite de tests. Ne modifie jamais deux modules non liés dans le même changement.
- Avant d'écrire le code : identifie les clauses que ta tâche met en œuvre (ex. M4.2 implémente R7 à R10, testées par T7). Cite-les dans le commit : `M4.2: admission des enveloppes (R7-R10, T7)`.
- Les contrats de la spécification sont gelés pendant un jalon (SPEC 13). Ne change jamais un type, un nom de champ ou une sémantique pour faciliter ton implémentation : si le contrat te bloque, c'est un signal de révision de spéc, pas une licence de contournement (R34).
- Écris les tests de la clause avant l'implémentation quand la clause cite une propriété T.
- Ne supprime jamais un test rouge sans l'expliquer par une clause ; un test rouge inexpliqué est un défaut, pas un obstacle.
- Flux Git : par défaut, ouvrir une PR vers `main`. Les commits directs sur `main` sont autorisés uniquement lorsque le propriétaire du dépôt l'autorise explicitement pour la tâche assignée (hygiène documentaire, soldes `SI-21`, correctifs CI) ; sans cette autorisation, ne pas pousser sur `main` (`SI-20`).

## Définition du terminé pour une tâche

Une tâche n'est terminée que si les huit points suivants sont vrais :

1. Le module compile sans avertissement Nim.
2. La suite de tests du module passe ; les propriétés T visées par la tâche sont couvertes.
3. `core` compile seul si le noyau a été touché (commande ci-dessus).
4. Aucune des dix règles bloquantes n'est violée ; vérifie-les explicitement, une par une.
5. Aucun artefact persisté introduit sans `schemaVersion`.
6. Toute divergence constatée avec la spéc est documentée : soit corrigée, soit signalée comme révision de spéc.
7. Aucune fonctionnalité au-delà du périmètre de la tâche, même triviale, même utile. Le périmètre est la tâche, rien d'autre.
8. Aucun test contourné, skippé ou affaibli pour passer.

## Signalement d'une divergence avec la spéc

Si une clause est incomplète, contradictoire ou impossible à implémenter :

1. Ne l'implémente pas de tête.
2. Complète `docs/SPEC-ISSUES.md` : entrée au format `SI-<n> : clause concernée : description factuelle : proposition`.
3. Implémente le reste de la tâche ; bloque uniquement la partie touchée.
4. Les questions ouvertes Q1 à Q4 (SPEC 14) ont été arbitrées pour la v1 et consignées dans `docs/SPEC-ISSUES.md` (`SI-5` à `SI-8`, avec ratification explicite de `Q1` / `SI-5` au titre de `C3.4`) ; les gels Phase 2 `C-VER-1` / `C9` / `rsWaiting` sont ratifiés (`SI-10`, `SI-19`) ; toute nouvelle question ouverte reste bloquante jusqu'à décision explicite du propriétaire du dépôt.

## Périmètre des jalons

- Ne travaille que sur ton jalon assigné. Les jalons sont séquentiels (M0 -&gt; M1 -&gt; M2 -&gt; M3/M4 -&gt; M5) sauf parallélisation explicite (SPEC 13). Pour la Phase 2 (`docs/SPEC2.md` §19), la suite séquentielle/parallèle se poursuit de `M7 -> M8 -> M9 -> M10` selon le graphe de dépendances `C1`–`C12`.
- M3 démarre dès que `core/types.nim` est figé à M2.1 ; n'attends pas la fin de M2.
- Les huit motifs (SPEC 10) ne sont réalisables que par composition des constructions des sections 5 à 9 ; tout contournement noyau est refusé (R34).
- La version 1 exclut explicitement : exécution parallèle, mémoire longue durée, interface graphique, distribution multi-processus (SPEC 1). Toute sollicitation de ces sujets est hors périmètre : ne pose pas de fondations anticipées pour eux. (Voir `SI-2` pour l'arbitrage v1 autorisant l'exécution concurrente par super-étape via `Executor` injecté sur `State` cloné, et `docs/SPEC2.md` §18 `A3` : mémoire longue durée inter-sessions, interface graphique et distribution multi-processus restent explicitement exclues en Phase 2.)

## Anti-configurations fréquentes

- Ne crée pas de classe `Agent`, `Role`, `BaseNode` ou similaire. Un rôle est un `RoleSpec`, une donnée (R31).
- Ne stocke pas d'état entre deux exécutions d'un nœud via une variable globale ou un champ de closure ; toute mémoire inter-tours passe par des slots déclarés (R31).
- N'ajoute pas de champ pratique aux types du noyau ; les champs libres vont dans `meta` (I5).
- Ne mets pas de logique de décision dans un message `mkInfo` ni de consommation de `mkInfo` (SPEC 5.4).
- Ne lève jamais d'exception depuis un `Tool.run` ou au-delà de la frontière du runtime (R21, R29).
- Ne référence jamais une closure dans un artefact sérialisé ; passe par le registre de fabriques (I4).

---

<!-- Phase 2 normative addition appended verbatim from /home/nimblue/nimgraph/AGENTS.md (equivalent to docs/SPEC2.md) -->

# SPEC 2 — Phase 2 de nimgraph : contrats sémantiques, exécution sûre et extensions nimFactory

Document normatif destiné aux agents codeurs. Il complète `docs/SPEC.md` (v1) sans le remplacer, selon le processus de `docs/SPEC-ISSUES.md` : une clause SPEC 2 qui contredit une clause SPEC 1 est consignée au format `SI-<n>`. Le vocabulaire normatif est celui de SPEC 1 : DOIT, NE DOIT PAS, DEVRAIT. Les identifiants de clause SPEC 2 sont de la forme `C<n>` et `C<n>.<m>` pour leurs sous-règles ; les critères d'acceptation sont `AC<n>.<m>`. Toute modification d'une clause gelée pendant un jalon suit SPEC 1 (R34 équivalent).

Le document est conçu pour vivre dans le dépôt sous `docs/SPEC2.md`, à côté de `docs/SPEC.md` et `docs/SPEC-ISSUES.md`.

## 1. Objet, statut et sources

Objet : cadrer la phase 2 du développement de nimgraph, ordonnée par nécessité : d'abord ce qui corrige des défauts constatés ou verrouille des fondations dont tout dépend, ensuite ce qui étend.

Sources, toutes vérifiées le 28 novembre 2026 :

- Le dépôt `ThomasValbret/nimgraph`, branche `main`, dernier commit `436d079` (mise à niveau Nim &gt;= 2.4.0).
- `docs/SPEC.md` v1 du dépôt (reconstruit, cf. SI-1) et `docs/SPEC-ISSUES.md` (SI-1 à SI-9).
- La revue statique du 28 novembre 2026 : conformité (zéro héritage, noyau autonome, échec fermé, sérialisation canonique) et dettes (contrats sémantiques absents, conditions d'arête en chaîne, snapshot complet par nœud, porte humaine absente, masses de code, hygiène de dépôt).
- Les demandes d'extension de nimFactory, consommateur de première partie de nimgraph, avec le défaut réel constaté (PR #5 : deux commandes concurrentes sur la même étape atteignaient toutes deux le fournisseur) et sa règle J03 (un effet externe d'issue inconnue est présenté à la politique du consommateur, jamais converti ni relancé automatiquement).

Statut : les clauses de ce document sont normatives et prêtes à implémentation. Les gels `C-VER-1` (section 5) et `C9` sont ratifiés : `SI-10` (`C-VER-1.1`/`C-VER-1.2`, `C9.1`), `SI-5` (`C3.4`/`Q1`), `SI-19` (`rsWaiting`) ; toute nouvelle question ouverte reste bloquante jusqu'à décision explicite du propriétaire (`docs/SPEC-ISSUES.md`).

## 2. Constat : capacités acquises (base de départ)

État vérifié du code au 28 novembre 2026, dont la phase 2 part :

- Noyau autonome : `src/core` (ids, state, delta, graph, validate, runtime, trace, checkpoint, types) sans dépendance vers llm, tools, store, roles, motifs ; zéro héritage vérifié sur les modules scannés ; erreurs en valeurs (`RuntimeError`), pas en exceptions.
- État typé : `SlotDecl` (id, slotType, required, defaultValue, conflictPolicy par slot), version d'état, mutation uniquement dans `core/delta.nim`, application par lot atomique triée par `(NodeId, seqInNode)` avec `ConflictPolicy` (`cpFailClosed` défaut, `cpNodeIdOrder` explicite).
- Graphe déclaratif sérialisable : `GraphDef`, `NodeDef` (catégories fermées : ncStart, ncEnd, ncLlm, ncTool, ncRouter, ncMerge, ncSubgraph), `EdgeDef`, `ChannelDef` (sémantiques fermées : csDirect, csBroadcast, csQueue, csLatest, csBarrier ; capacité bornée, défaut 64, SI-6).
- Admission des enveloppes à gardes successives (identité, canal déclaré, kind autorisé, `schemaVersion`, charge non nulle, arête correspondante) ; mkInfo interdit sur les canaux, plan observateur séparé.
- Exécution : super-étapes avec barrière de commit déterministe, `Executor` séquentiel par défaut et concurrent via `std/[locks]` et `Thread` (jamais `threadpool`), horloge et RNG injectés, `NodeContext.stateSnapshot` (clone) par nœud.
- Fournisseurs : mock, replay, Gemini, OpenAI-compat ; `BudgetTracker` EUR plafonné (R36) ; outils dev, web, doc, sql (SQLite en lecture seule via dynlib).
- Qualification : suite e2e Python offline, 4 tiers, 122 tests, contre le binaire compilé ; exécutions live Gemini archivées avec traces rejouables (`examples/spec/results/`).
- Environnement : Nim &gt;= 2.4.0, aucune dépendance Nimble externe.

## 3. Constat : dettes à traiter

Documentaires (revue du 28 novembre 2026) :

- D1. La demande initiale, citée par SI-1 à SI-8 et SPEC 13 comme fondement des arbitrages, n'est pas publiée dans le dépôt ; ses références ont été retirées et les arbitrages sont consignés dans `docs/SPEC-ISSUES.md` (SI-1 à SI-8, C3.1, AC3.2).
- D2. Aucune CI (pas de `.github/workflows`) ; les résultats de suite déclarés ne sont pas reproductibles depuis le dépôt.
- D3. Aucun fichier `LICENSE` alors que `nimgraph.nimble` déclare MIT.
- D4. SI-5 a arbitré Q1 (politique de conflit et sélection de rôle) sans ratification explicite du propriétaire.
- D5. Masses concentrées : `src/cli/runner.nim` (\~66 Ko, inclut du parsing de conditions), `src/roles/factories.nim` (\~64 Ko), `src/motifs/motifs.nim` (\~35 Ko), la suite CLI monolithique (\~71 Ko, découpée en `tests/test_cli_*.nim` par C11.4).

Fonctionnelles (revue du 28 novembre 2026) :

- D6. Contrats sémantiques de charge utile absents : `MessageKind` est fermé à quatre valeurs (control, data, info, error) et aucune validation sémantique de charge n'a été constatée à l'admission ni dans les fabriques ; la sortie d'un LLM entre comme JSON libre, seule la version de schéma est contrôlée.
- D7. Conditions d'arête en chaîne de caractères (`EdgeDef.condition : string`), grammaire non fermée à ce jour.
- D8. Snapshot complet de l'état par nœud et par pas : coût proportionnel à la taille de l'état à chaque exécution de nœud.
- D9. Porte humaine absente : aucune catégorie de nœud pour une entrée externe ; pas d'arrêt sur validation humaine par conception.
- D10. Attribution d'activation non atomique (constat nimFactory PR #5) : rien n'empêche deux exécutions concurrentes de la même activation d'atteindre le fournisseur.

## 4. Priorisation et chaîne de dépendances

Ordre de nécessité déduit des capacités et dettes ci-dessus :

Nécessaire en premier (P0) :

1. C3, CI et hygiène documentaire : sans elle, chaque clause suivante produit des affirmations invérifiables. Aucune dépendance, parallélisable avec tout.
2. C1, contrats de charge utile sémantique : le point D6 ; tous les motifs sémantiques (vote, agrégation, débat, vérification) repos dessus, et aucun autre chantier ne peut la fournir. Aucune dépendance.
3. C2, attribution atomique d'activation : le point D10, défaut réel observé (PR #5), doublon d'effet externe, donc perte d'argent et d'idempotence. Aucune dépendance sur C1/C3.

Utile en second (P1), chacune dépend des P0 :

4. C4, reprise multi-run : dépend de C2 (les activations, baux et epochs doivent être persistés pour être capturés).
5. C5, comptabilité injectable : dépend de C2 (l'identité de tentative `attemptId` est celle de l'activation).
6. C6, export d'événements versionné : dépend de C-VER-1 (erreurs typées nouvelles) et de C2 (verdicts d'activation) ; enregistre les usages de C5.
7. C7, politiques de jointure : dépend de C6 (reçus d'annulation et refus explicites sont des événements) et de l'horloge injectée existante.

Secondaires (P2), extensions de confort et intégrations :

8. C8, composition programmatique : dépend de C7 (politique d'échec de sous-graphe), C5 (portée budgétaire imbriquée), C4 (checkpoint de sous-graphe).
9. C9, porte humaine : dépend de C-VER-1 (nouvelle catégorie de nœud) et du motif d'hôte injecté partagé avec C12.
10. C10, grammaire fermée des conditions : indépendante techniquement, à traiter avant que la grammaire implicite actuelle ne se fige en usage.
11. C11, découpage des modules : hygiène, à faire avant que les masses ne rendent les modules inintervenables.
12. C12, adaptateurs nimagent : consomme C2, C5, C6 et le rappel de confirmation de C9 ; dernier de la chaîne.

## 5. C-VER-1 : versionnage des sommes fermées (RATIFIÉ, SI-10)

SPEC 1 ferme les énumérations par version majeure et interdit l'ajout de cas en 1.x. La phase 2 exige deux ajouts de cas : une catégorie de nœud (C9) et un genre d'erreur (C2). Proposition :

- C-VER-1.1. SPEC 2 autorise l'extension fermée de `ErrorKind` par `ekStale = "stale"` (C2) et de `NodeCategory` par `ncHuman = "human"` (C9). Aucun autre ajout de cas en 1.x.
- C-VER-1.2. `CurrentSchemaVersion` passe de `"1.0"` à `"1.1"` dès la première clause livrée qui produit un de ces cas. Tout artefact persisté porte `"1.1"`. Un consommateur 1.0 rejette explicitement tout artefact `"1.1"` ; un consommateur 1.1 rejette toute valeur d'énumération inconnue. Aucun décodage au mieux (SPEC 1 I2/R9).
- C-VER-1.3. Alternative sans rupture (non retenue) : conserver `"1.0"` et coder ces erreurs comme `ekContract` avec code typé distinct (`"errStaleEpoch"`, `"errLeaseRefused"`). Le filtrage fermé est alors impossible. **Refusée** au profit de `C-VER-1.1`/`C-VER-1.2` (`SI-10`).
- C-VER-1.4. Les ratifications et refus de `C-VER-1` / `C9` sont consignés dans `docs/SPEC-ISSUES.md` (`SI-10`, `SI-19`) ; aucune sous-clause de ce document ne reste en attente de ratification.

## 6. C1 : contrats de charge utile sémantique (P0)

Exigence :

- C1.1. Chaque arête et chaque `NodeDef` de sortie DOIT pouvoir déclarer un `payloadContract` : un schéma fermé de la charge utile admise ou produite, en sous-ensemble JSON Schema (types, clés obligatoires, clés optionnelles, énumérations de chaînes, bornes numériques, imbrication d'objets et de tableaux). Le sous-ensemble retenu DOIT être documenté comme somme fermée de contraintes ; toute contrainte hors sous-ensemble est refusée au chargement du graphe (échec fermé).
- C1.2. L'admission (routeur de canaux) valide la charge d'une enveloppe contre le contrat de l'arête correspondante ; violation : rejet fermé avec erreur typée (`ekContract`, code `"errPayloadContract"`), chemin d'erreur déclaré (D6 SPEC 1). Un refus pour contrat violé NE DOIT PAS détruire l'enveloppe : elle est tracée dans l'événement d'erreur.
- C1.3. Les nœuds consommateurs (ncMerge, agrégateurs, ncRouter) valident leurs entrées contre le contrat déclaré sur les arêtes entrantes avant tout traitement ; une entrée non conforme emprunte le chemin d'erreur du nœud.
- C1.4. `RoleSpec` gagne un champ `outputContract` obligatoire en 1.1 : la fabrique de rôle DOIT produire une enveloppe conforme ou échouer fermement ; aucune sortie LLM ne circule sans validation.
- C1.5. Le point d'extension ne rouvre aucune énumération : les contrats vivent sur `EdgeDef` et `NodeDef` (nouveau champ optionnel `payloadContract`), les formes sémantiques sont des schémas, pas des cas d'énumération (C-VER-1 inchangé).
- C1.6. Les huit motifs de SPEC 1 section 10 DOIVENT être mis à jour pour déclarer leurs contrats (tâche, brouillon, critique, vote, appel d'outil, résultat d'outil, décision) sans introduire de nouvelle sémantique de canal.

Conséquences techniques :

```nim
# nouveau module src/core/payload.nim (noyau, sans dépendance externe)
type
  PayloadConstraintKind* = enum
    pckType, pckRequired, pckOptional, pckEnum, pckMin, pckMax, pckItems
  # somme fermée ; le chargeur de graphe rejette toute contrainte inconnue

  PayloadContract* = object
    root*: PayloadNode          # arbre de contraintes, clés triées (canonique, R12 SPEC 1)
    meta*: JsonNode

  EdgeDef* = object   # extension, autres champs inchangés
    # ...
    payloadContract*: Option[PayloadContract]
```

- `validatePayload*(c: PayloadContract, payload: JsonNode): Option[RuntimeError]` : pure, sans I/O, testable par propriété.
- Sérialisation canonique des contrats ; le même contrat construit par code et chargé depuis JSON produit des sérialisations identiques (prérequis de C8).

Critères d'acceptation :

- AC1.1. Pour chaque motif de SPEC 1 section 10, un run en mode replay avec une charge conforme passe, et la même exécution avec chaque type de violation de contrat (type, clé manquante, valeur hors énumération, borne) produit l'erreur typée et emprunte le chemin d'erreur, sans perte de l'enveloppe dans la trace.
- AC1.2. Un rôle LLM dont la sortie viole son `outputContract` ne circule jamais : événement d'erreur, aucune enveloppe admise.
- AC1.3. Propriété : `validatePayload` est déterministe et pure ; le rejeu d'un run avec contrats produit une trace identique (T5 SPEC 1 inchangé).
- AC1.4. Un graphe déclarant une contrainte hors sous-ensemble est refusé au chargement, avant toute exécution.

## 7. C2 : attribution atomique d'activation (bail et epoch) (P0)

Origine : défaut réel de nimFactory, PR #5 : deux commandes concurrentes sur la même étape atteignaient toutes deux le fournisseur.

Exigence :

- C2.1. Avant tout effet externe (appel LLM, appel d'outil à effet, publication), l'exécution DOIT acquérir un bail sur l'activation `(RunId, NodeId, branche, tentative)`, persisté dans le Store.
- C2.2. Une activation déjà possédée par un bail valide (non expiré) DOIT être refusée avant tout effet externe ; le refus produit une erreur typée (chemin d'erreur, jamais d'attente implicite).
- C2.3. Une reprise installe un nouvel epoch (monotone) ; un résultat portant un epoch périmé est refusé et produit un événement d'erreur typé : `ekStale` selon C-VER-1, sinon code typé sur `ekContract`.
- C2.4. Le bail expire via la `Clock` injectée (I7 SPEC 1) ; l'expiration est une transition d'état, pas une levée d'exception ; l'expiration durant une exécution en cours NE DOIT PAS interrompre l'effet externe en cours, mais son résultat sera refusé à la publication s'il porte un epoch périmé.
- C2.5. La libération du bail est écrite à la publication du résultat ou à l'expiration, jamais avant ; un crash sans libération retombe sur l'expiration.
- C2.6. Aucune double logique : le bail est acquis dans le noyau, avant l'appel du `NodeRunner` ; les nœuds et fournisseurs n'ont pas connaissance du bail.

Conséquences techniques :

```nim
# extension src/core/types.nim
type
  ActivationId* = object
    runId*: RunId
    nodeId*: NodeId
    branch*: string      # identifiant de branche d'exécution (barrière / parallèle)
    attempt*: Natural    # tentative

  Lease* = object
    activationId*: ActivationId
    epoch*: int64        # monotone par activation
    acquiredAtMs*: int64
    expiresAtMs*: int64  # via Clock injectée (I7)
```

- C2.7. Le bail étant persisté, l'atomicité de l'acquisition exige une écriture conditionnelle atomique dans le contrat du Store. Si le Store actuel n'expose que des lectures et écritures non conditionnelles, son contrat DOIT être étendu d'une primitive unique d'écriture conditionnelle (par exemple écriture si absent, retournant un booléen, sous verrou du Store pour le mode fichier) ; cette extension est une modification de contrat consignée dans `docs/SPEC-ISSUES.md` avant implémentation. Toute implémentation du bail qui s'appuie sur une séquence lecture puis écriture non atomique est refusée en revue : elle reproduit PR #5.
- C2.8. La clé de persistance, la sérialisation du bail et le format des epochs sont canoniques et versionnés (I2 SPEC 1) ; deux baux valides sur la même activation sont impossible par construction.

Critères d'acceptation :

- AC2.1. Deux exécutions concurrentes sur le même run et la même activation : exactement une atteint le fournisseur, l'autre est refusée avec l'erreur typée.
- AC2.2. Un résultat tardif portant un ancien epoch est rejeté sans effet sur l'état et sans appel fournisseur supplémentaire ; l'événement d'erreur typé est tracé.
- AC2.3. L'expiration est testée à horloge simulée (Clock injectée) : bail expiré réacquis par la reprise, epoch incrémenté, ancien résultat refusé.
- AC2.4. Le rejeu d'un run avec reprise par bail produit une trace identique à l'exécution continue, sous condition D5 SPEC 1.

## 8. C3 : CI et hygiène documentaire (P0)

Exigence :

- C3.1. La demande initiale n'étant pas publiée, toutes ses références dans SPEC et SPEC-ISSUES sont retirées et remplacées par le compte rendu des arbitrages dans `docs/SPEC-ISSUES.md` (SI-1 à SI-8). Toute référence vers un document introuvable est un défaut (AC3.2).
- C3.2. Un fichier `LICENSE` (MIT, cohérent avec `nimgraph.nimble`) est ajouté à la racine.
- C3.3. Une CI GitHub Actions couvre, à chaque poussée et à chaque demande de fusion sur `main` : compilation des binaires sur Nim 2.4, `nimble test` (y compris la cible de compilation du noyau seul), la suite e2e Python offline (4 tiers) contre le binaire compilé, et un test de rejeu déterministe (une trace archivée rejouée produit une trace identique). La CI ne lit aucune clé (les tests live restent hors CI).
- C3.4. L'arbitrage SI-5 (Q1) est ratifié explicitement par le propriétaire du dépôt, ou rejugé ; l'issue est consignée dans `docs/SPEC-ISSUES.md`.
- C3.5. Les messages de fusion respectent la convention existante : citation des clauses par identifiant.

Critères d'acceptation :

- AC3.1. Depuis un clone frais, un agent sans connaissance externe au dépôt peut reproduire : build, suite complète, e2e, rejeu, sans accès à une machine locale particulière.
- AC3.2. Aucune référence cassée : chaque document cité par SPEC, SPEC 2, AGENTS.md et SPEC-ISSUES est présent dans le dépôt.
- AC3.3. La CI échoue sur un commit qui viole délibérément une règle bloquante de AGENTS.md (test de la CI elle-même).

## 9. C4 : reprise multi-run complète (P1)

Exigence :

- C4.1. Le checkpoint capture, au-delà des Slots : les activations prêtes et en cours (avec bail et epoch, C2), les enveloppes en transit (files, journaux, barrières), l'identité des tentatives LLM déjà abouties, et le statut des effets externes d'issue inconnue.
- C4.2. Une activation déjà validée n'est pas redemandée par défaut à la reprise ; la reprise reprend à la première activation non aboutie.
- C4.3. Un effet externe d'issue inconnue reste inconnu : il n'est ni converti en succès, ni relancé automatiquement ; il est présenté à la politique du consommateur, qui décide. nimFactory applique ici sa règle J03 ; le noyau fournit le statut, il ne décide pas.
- C4.4. Les interruptions sont testées à chacun des points de fragilité : avant et après barrière de super-étape, avant et après commit de checkpoint, avant et après publication de résultat.
- C4.5. Idempotence par activation (C2) : la reprise d'un run interrompu à n'importe quel point produit le résultat final identique à l'exécution continue et aucun double appel fournisseur.

Conséquences techniques : le format de checkpoint est étendu et versionné selon C-VER-1 (champs nouveaux, `"1.1"`) ; un checkpoint 1.1 est refusé par un consommateur 1.0 (rejet explicite).

Critères d'acceptation :

- AC4.1. Pour chaque point d'interruption listé en C4.4, injecté artificiellement en test : la reprise produit le résultat final identique à l'exécution continue et la trace des appels fournisseurs ne contient aucun doublon par activation.
- AC4.2. Un effet externe d'issue inconnue à la reprise est exposé comme statut inconnu au consommateur (événement typé), sans relance automatique ni conversion.
- AC4.3. Un checkpoint 1.0 reste lisible par le noyau 1.1 (compatibilité ascendante des lectures, échec fermé seulement sur les formats inconnus) ; un checkpoint 1.1 est refusé explicitement par un consommateur 1.0.

## 10. C5 : comptabilité injectable (P1)

Exigence :

- C5.1. Une interface `AccountingSink` remplace l'autorité budgétaire actuelle. Elle expose : `reserve(attemptId, portée, estimation)`, `settle(attemptId, usage réel)`, `markUnknown(attemptId)`, `releaseBeforeSend(attemptId)`.
- C5.2. Montants en micro-USD entiers ; écritures idempotentes par `attemptId` ; l'absence d'écriture est distincte de zéro (un usage non encore réglé n'est pas un usage nul).
- C5.3. Le `BudgetTracker` EUR actuel (R36) devient un consommateur de cette interface, pas une seconde autorité ; il ne reste aucune écriture budgétaire hors de l'interface.
- C5.4. `reserve` précède l'appel fournisseur ; `settle` le suit avec l'usage rapporté ; `markUnknown` est écrit quand l'issue de la tentative est inconnue (timeout après émission, C4) ; `releaseBeforeSend` annule une réservation quand l'exécution est refusée avant émission (bail refusé, C2.2).
- C5.5. Les retries de transport sont comptés par tentative, ou explicitement désactivés par configuration ; jamais implicites.

Conséquences techniques :

```nim
type
  AttemptId* = ActivationId          # la tentative est l'activation (C2)
  AccountingScope* = object
    runId*: RunId
    subgraphId*: Option[string]      # portée imbriquée, cf. C8
  AccountingSink* = object
    reserve*: proc (id: AttemptId, scope: AccountingScope, estimateMicroUsd: int64): Option[RuntimeError] {.gcsafe.}
    settle*: proc (id: AttemptId, scope: AccountingScope, actualMicroUsd: int64, usage: JsonNode): Option[RuntimeError] {.gcsafe.}
    markUnknown*: proc (id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.}
    releaseBeforeSend*: proc (id: AttemptId, scope: AccountingScope): Option[RuntimeError] {.gcsafe.}
```

Critères d'acceptation :

- AC5.1. Des réservations concurrentes proches du plafond sont atomiques : la somme des réservations admises ne dépasse jamais le plafond, sans verrou global côté noyau.
- AC5.2. Un timeout après émission laisse la tentative en inconnu (`markUnknown`), pas en zéro, ni en usage réel deviné.
- AC5.3. Les retries de transport sont comptés ou désactivés selon configuration ; l'état par défaut est documenté.
- AC5.4. La cohérence avec le registre de nimFactory est vérifiable sur un même run : les deux comptabilités exposent le même total par tentative.

## 11. C6 : export d'événements versionné (P1)

Exigence :

- C6.1. Un `EventSink` persistant au format NDJSON enregistre : débuts et fins d'activation avec verdict, transitions d'étapes, erreurs typées (y compris `ekStale`, C2), appels LLM (liaison, usage rapporté, état), appels d'outils (nom, verdict, durée), décisions de barrière et conflits tranchés.
- C6.2. Le schéma du flux est versionné au sens I2 SPEC 1 ; un consommateur rejette fermement une version inconnue ; aucune perte à saturation : attente bornée ou échec fermé, jamais de jet silencieux (D6 SPEC 1).
- C6.3. Le flux inclut les écritures comptables (réserves, règlements, inconnus) comme événements ; l'`AccountingSink` et l'`EventSink` ne font pas doublon : le premier est l'autorité, le second l'observation.
- C6.4. La timeline complète d'un run se reconstruit depuis le seul flux ; le rejeu s'appuie sur la même trace (la trace existante du noyau reste la source du rejeu déterministe ; le flux d'événements en est une projection persistée et complète, sans en être une seconde source de vérité pour le rejeu).

Critères d'acceptation :

- AC6.1. La timeline d'un run complet (avec au moins un appel LLM, un appel d'outil, une décision de barrière et une erreur typée) se reconstruit intégralement depuis le seul NDJSON.
- AC6.2. Un consommateur recevant un schéma inconnu rejette le flux explicitement.
- AC6.3. À saturation simulée du puits : attente bornée ou échec fermé ; aucun événement perdu silencieusement ; la trace du noyau et le flux restent cohérents (aucun événement absent du flux présent dans la trace du noyau).

## 12. C7 : politiques de jointure explicites (P1)

Exigence :

- C7.1. Une clause fermée de politique de jointure sur les nœuds de fusion : `all_required` (défaut), `quorum(n)`, `first_success`. Une seule politique par nœud, déclarée dans `NodeDef.config`.
- C7.2. Comportement défini sur échec de branche : `all_required` échoue si une branche requise échoue (chemin d'erreur) ; `quorum(n)` continue dès que n branches requises ont abouti, et échoue si le nombre de branches aboutissantes ne peut plus atteindre n ; `first_success` termine dès la première branche aboutie.
- C7.3. Arrivée tardive après terminaison : refus explicite, pas de perte ; l'enveloppe tardive est rejetée avec événement typé et tracée.
- C7.4. `first_success` annule les branches restantes ; une branche annulée produit un reçu d'annulation (événement typé, C6) ; l'annulation ne coupe jamais un effet externe en cours (C2.4) : son résultat sera refusé à la publication.
- C7.5. Pour `csQueue`, une politique de pression attendre borné (délai via `Clock` injectée) s'ajoute en complément de l'échec fermé actuel à saturation ; le dépassement du délai produit l'échec fermé existant.

Conséquences techniques :

```nim
type
  JoinPolicy* = enum
    jpAllRequired = "all_required"
    jpQuorum = "quorum"          # paramètre n dans NodeDef.config
    jpFirstSuccess = "first_success"
```

- La politique est une somme fermée ; aucun ajout de cas en 1.x (C-VER-1 inchangé).
- `csQueue` gagne un champ de configuration optionnel de délai d'attente borné, sérialisé canoniquement.

Critères d'acceptation :

- AC7.1. Diamant à quatre branches avec `first_success` : la fusion n'attend pas la barrière après la première réussite ; les branches restantes sont annulées avec reçus.
- AC7.2. Une branche lente annulée produit un reçu d'annulation ; son résultat tardif, s'il arrive, est refusé explicitement avec événement typé.
- AC7.3. Saturation de `csQueue` avec attente bornée : aucun interblocage ; dépassement de délai aboutit à l'échec fermé.
- AC7.4. `quorum(n)` : l'échec précoce de branches rendant n inatteignable échoue sans attendre les branches restantes.

## 13. C8 : composition programmatique et sous-graphes (P2)

Exigence :

- C8.1. Une API Nim publique de construction de `GraphDef` en code : ajout de slots, canaux, nœuds, arêtes, contrats (C1), validation, sérialisation canonique.
- C8.2. Le même graphe construit par code et chargé depuis JSON produit des sérialisations identiques triées ; l'égalité est vérifiable en test.
- C8.3. Sous-graphes : `SlotId` préfixés par espace de noms du sous-graphe ; portée budgétaire imbriquée (un sous-graphe consomme le budget du parent via la `AccountingScope`, C5) ; le checkpoint du sous-graphe est inclus dans celui du parent (C4).
- C8.4. Un sous-graphe en échec applique sa politique sans corrompre l'état du parent : les fuites de slots entre espaces de noms sont interdites par validation (un nœud du parent ne lit pas un slot du sous-graphe sans déclaration explicite de frontière).

Critères d'acceptation :

- AC8.1. Le même graphe construit par code et chargé depuis JSON produit des sérialisations identiques triées (test d'égalité octet par octet).
- AC8.2. Un sous-graphe en échec applique sa politique sans corrompre l'état du parent (test avec les deux politiques `jpAllRequired` et `jpFirstSuccess`).
- AC8.3. Un sous-graphe consommant du budget dépasse le plafond du parent uniquement si le parent l'autorise par configuration ; sinon échec fermé typé.

## 14. C9 : porte humaine (P2) (RATIFIÉ, SI-10 / SI-19)

Exigence (rétablit l'intention de SPEC 1 v0, absente du v1 livré, point D9) :

- C9.1. La catégorie `ncHuman` est ajoutée selon C-VER-1.2 (`SI-10` : ajout de cas d'énumération ratifié).
- C9.2. Le nœud humain attend une entrée externe identifiée par `(RunId, NodeId)` via le Store ; en son absence, le run se termine avec un statut d'attente persisté et un checkpoint (C4) ; la reprise avec entrée présente continue normalement.
- C9.3. L'entrée humaine est validée contre le `payloadContract` de l'arête sortante (C1) ; une entrée non conforme est refusée fermement, sans quitter l'attente.
- C9.4. Le rappel de confirmation humaine est remonté à un hôte injecté (même motif d'injection que le rappel de C12.3) ; le noyau ne sait pas ce qu'est un humain, il sait seulement attendre une entrée validée.

Critères d'acceptation :

- AC9.1. Un run atteignant un nœud humain sans entrée se termine en attente, avec checkpoint ; la reprise avec entrée conforme produit le résultat final identique à un run continu avec l'entrée fournie immédiatement.
- AC9.2. Une entrée non conforme est refusée fermement ; le run reste en attente ; aucun effet externe n'a lieu.

## 15. C10 : grammaire fermée des conditions d'arête (P2)

Exigence :

- C10.1. Les conditions d'arête ne sont plus des chaînes libres : `EdgeDef.condition` devient une valeur typée d'une grammaire fermée (somme de conditions : présence de slot, comparaison typée, conjonction bornée, disjonction bornée), sérialisée canoniquement.
- C10.2. Le chargeur de graphe rejette toute condition hors grammaire avant exécution ; l'évaluation est pure (sans I/O, sans aléa, sans horloge), comme les routes SPEC 1.
- C10.3. La chaîne libre actuelle reste lisible en entrée uniquement via un traducteur explicite et documenté (les graphes 1.0 existants se chargent sans changement de fichier) ; toute nouvelle écriture utilise la forme typée. Un graphe écrit en forme typée est refusé par un consommateur 1.0 (C-VER-1.2).

Critères d'acceptation :

- AC10.1. Toute condition hors grammaire est refusée au chargement, avant exécution.
- AC10.2. L'évaluation des conditions est pure et déterministe ; le rejeu d'un run n'est pas modifié par C10.
- AC10.3. Les huit exemples de `examples/spec/` chargent sans modification de fichier après migration du chargeur.

## 16. C11 : découpage des modules surdimensionnés (P2)

Exigence :

- C11.1. `src/cli/runner.nim` est découpé : le parsing de configuration et de conditions quitte le module d'exécution CLI ; la CLI reste un consommateur mince du noyau ; aucune logique d'exécution de graphe n'est dupliquée hors `src/core` et `src/channels`.
- C11.2. `src/roles/factories.nim` est découpé par catégorie de nœud (fabrique LLM, fabrique d'agrégation, fabrique de fusion, fabrique de routeur) ; chaque fabrique garde une suite de tests dédiée.
- C11.3. Critère de masse : tout module au-delà de 20 Ko fait l'objet d'une justification écrite en tête de fichier ou d'un plan de découpage ; les nouvelles clauses (C1 à C12) ne s'ajoutent pas aux modules surdimensionnés existants.
- C11.4. La suite CLI monolithique (\~71 Ko) est découpée par fonctionnalité testée ; chaque suite reste jouable isolément via la cible existante.

Critères d'acceptation :

- AC11.1. Après découpage : `nimble test` complet et suite e2e inchangés en résultat ; aucune regression de couverture (mêmes clauses T couvertes).
- AC11.2. Aucune duplication de logique d'exécution : une recherche textuelle des motifs d'exécution dans `src/cli` ne retrouve que des appels au noyau.

## 17. C12 : adaptateurs de première partie nimagent (P2)

Exigence :

- C12.1. Deux modules optionnels hors noyau : `nimagentLlmClient` (un agent nimagent derrière un nœud ncLlm) et `nimagentToolProvider` (un ToolRegistry nimagent derrière un ToolProvider).
- C12.2. La chaîne de sécurité de nimagent reste intérieure : jamais de `registry.callTool` nu ; la porte reste dans `core/execution.nim` de nimagent ; l'adaptateur NE DOIT PAS exposer de chemin contournant cette porte.
- C12.3. Le rappel de confirmation humaine est remonté à un hôte injecté (même motif que C9.4) ; l'adaptateur n'implémente pas de politique de confirmation.
- C12.4. Les usages alimentent l'`AccountingSink` (C5) via les mécanismes standard du noyau ; aucune comptabilité parallèle.
- C12.5. Les refus structurés de nimagent deviennent des arêtes d'erreur typées (mkError avec code typé), jamais du texte muet ni une exception (I9 SPEC 1).
- C12.6. Les dépendances de compilation sont optionnelles : le noyau et les autres modules compilent sans les adaptateurs ; l'ajout des adaptateurs n'introduit aucune dépendance Nimble externe.

Critères d'acceptation :

- AC12.1. Un `toolLoop` (SPEC 1 section 10.5) exécuté via un agent nimagent déclenche la confirmation côté hôte injecté ; la confirmation refusée produit le refus typé attendu, sans exception.
- AC12.2. Un refus de mandat produit l'événement d'erreur typé attendu et le chemin d'erreur déclaré.
- AC12.3. Le coût du run est identique dans les deux comptabilités (AccountingSink du noyau et registre nimfactory) sur un même run (déjà AC5.4 ; test étendu avec l'adaptateur actif).

## 18. Arriéré différé (explicitement hors périmètre de la phase 2 initiale)

Consigné pour ne pas être oublié, ni réalisé :

- A1. Coût du snapshot complet par nœud (D8) : différé tant qu'aucun run réel ne dépasse des tailles d'état gênantes ; déclencheur documenté : des mesures de temps de clone observées en profilage continu. Le remède prévu (snapshot par slot ou copy-on-write) ne modifie aucun contrat public ; il est donc sûrement différable.
- A2. Recherches linéaires de nœuds et canaux (`findNode`, `findChannel`) : différé ; idem, invisible dans les contrats.
- A3. Mémoire longue durée, distribution multi-processus, interface graphique : exclus comme en SPEC 1 ; l'ajout de la porte humaine (C9) et du flux d'événements (C6) n'ouvre aucun de ces fronts.

## 19. Jalons de la phase 2

La numérotation continue celle de SPEC 1 (M0 à M6 terminés). Mêmes règles de travail : une tâche = un module + sa suite de tests, clauses gelées pendant le jalon, divergences consignées dans `docs/SPEC-ISSUES.md`, citations par identifiant de clause dans les commits.

- M7 (P0), parallélisable en trois chantiers indépendants :
  - M7.1 : C3 (hygiène documentaire, LICENSE, CI, ratifications SI-5 et C-VER-1). La CI est livrée en premier chantier pour couvrir les deux autres.
  - M7.2 : C1 (contrats de charge utile, module `core/payload.nim`, mise à jour des huit motifs).
  - M7.3 : C2 (bail et epoch, extension du Store, erreurs typées selon C-VER-1).
  - Critère de sortie de M7 : AC1.1 à AC1.4, AC2.1 à AC2.4, AC3.1 à AC3.3 tous verts en CI ; les trois chantiers peuvent être menés par trois agents distincts sans interface commune au-delà des clauses gelées.
- M8 (P1), séquentiel en interne :
  - M8.1 : C4 (reprise multi-run ; dépend de M7.3).
  - M8.2 : C5 (comptabilité injectable ; dépend de M7.3).
  - M8.3 : C6 (EventSink NDJSON ; dépend de M8.2 pour les événements comptables et de C-VER-1).
- M9 (P1/P2) :
  - M9.1 : C7 (politiques de jointure, attente bornée csQueue ; dépend de M8.3 pour les reçus).
  - M9.2 : C8 (composition programmatique et sous-graphes ; dépend de M9.1, M8.2, M8.1).
- M10 (P2), parallélisable :
  - M10.1 : C9 (porte humaine ; `C-VER-1` / `SI-10` ratifiés).
  - M10.2 : C10 (grammaire fermée des conditions).
  - M10.3 : C11 (découpage des modules).
  - M10.4 : C12 (adaptateurs nimagent ; dépend de M7.3, M8.2, M8.3 et du motif d'hôte de M10.1).
  - Critère de sortie de M10 : les huit motifs de SPEC 1 section 10 rejouables en mode replay sans changement de résultat ; suite e2e étendue aux nouvelles clauses ; AC12.1 à AC12.3 verts.

## 20. Non-buts de la phase 2

- Aucune nouvelle sémantique de canal ni aucun nouveau protocole au-delà des compositions existantes.
- Aucun rajustement des énumérations au-delà des deux cas autorisés par C-VER-1 (`ekStale`, `ncHuman`), et uniquement après ratification.
- Aucune modification des traces existantes au-delà de l'extension versionnée : les traces 1.0 restent rejouables par un noyau 1.1.
- Aucune dépendance Nimble externe nouvelle ; les adaptateurs nimagent sont optionnels à la compilation.
