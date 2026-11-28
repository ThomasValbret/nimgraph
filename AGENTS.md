# AGENTS.md

Instructions pour tout agent codeur intervenant sur ce dépôt. Ce fichier est normatif. La spécification complète (contrats de types, règles, roadmap) est dans `docs/SPEC.md` : lis-la avant tout travail. Les identifiants de clause (`D`, `R`, `T`, `V`, `I`, `M`, `Q`, `P`, sections numérotées) cités ci-dessous désignent des clauses de `docs/SPEC.md` ; référence-les par leur identifiant dans les commits, tests et messages, sans les paraphraser.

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
docs/SPEC.md   # spécification, unique source de vérité
```

Sens des dépendances, bloquant (SPEC R1, R2) : `motifs -> roles/channels -> core`. Les modules `llm`, `tools`, `store` ne dépendent pas de `core`. `core` compile seul.

## Commandes

- Build : `nimble build`
- Tests complets : `nimble test`
- Compilation du noyau seul (contrat I3, à vérifier avant tout commit touchant `core`) : `nim c -r --path:src/core tests/test_core_standalone.nim`
- Exécution d'un graphe : `orch run graph.json roles/` (mode live) ou `orch replay trace.json` (mode rejeu, SPEC R28)

Toute commande de ce dépôt est non interactive et sans interface graphique. N'introduis jamais de TUI, de watcher de fichiers ou de serveur.

## Règles bloquantes

Ces règles échouent la revue d'un changement, sans discussion :

1. Zéro héritage de classes, dans tout le dépôt (D7, I1). Interfaces = enregistrements de closures ou objets variants.
2. Toute écriture de l'état passe par un delta ; jamais de mutation directe du `State` hors de `core/delta.nim` (D2).
3. Aucun appel direct entre nœuds ; communication uniquement par les trois plans (D1, I10).
4. `schemaVersion` sur tout artefact persisté ; version inconnue = rejet explicite, jamais de décodage au mieux (I2, R9).
5. Échec fermé : toute violation de contrat produit un événement d'erreur et emprunte un chemin d'erreur déclaré (D6). Interdit : ignorer, corriger silencieusement, tenter une récupération improvisée.
6. Aléa, horloge, réseau : uniquement via injection (`Rng`, `Clock`, `LlmClient`, `ToolProvider`) ; jamais d'import direct dans `core`, `channels`, `roles`, `motifs` (I7, R2).
7. Énumérations fermées : aucun ajout de cas à `MessageKind`, `NodeCategory` ou `ChannelSemantics` dans une 1.x (I6, R33). Une extension nécessaire = proposition de révision de spéc (voir plus bas).
8. Les prompts et rôles vivent dans des fichiers JSON, pas dans le code (I8, R32).
9. Aucune itération sur `HashSet`/`Table` non ordonnée dans une sortie sérialisée (R12).
10. `core` ne doit jamais dépendre de `llm`, `tools`, `store`, `roles`, `motifs` (R2).

## Méthode de travail

- Une tâche = un module + sa suite de tests. Ne modifie jamais deux modules non liés dans le même changement.
- Avant d'écrire le code : identifie les clauses que ta tâche met en œuvre (ex. M4.2 implémente R7 à R10, testées par T7). Cite-les dans le commit : `M4.2: admission des enveloppes (R7-R10, T7)`.
- Les contrats de la spécification sont gelés pendant un jalon (SPEC 13). Ne change jamais un type, un nom de champ ou une sémantique pour faciliter ton implémentation : si le contrat te bloque, c'est un signal de révision de spéc, pas une licence de contournement (R34).
- Écris les tests de la clause avant l'implémentation quand la clause cite une propriété T.
- Ne supprime jamais un test rouge sans l'expliquer par une clause ; un test rouge inexpliqué est un défaut, pas un obstacle.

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
4. Les questions ouvertes Q1 à Q4 (SPEC 14) sont des points de décision déjà identifiés : n'arbitre pas Q1 toi-même, elle bloque M4 en attendant une décision du propriétaire du dépôt.

## Périmètre des jalons

- Ne travaille que sur ton jalon assigné. Les jalons sont séquentiels (M0 -&gt; M1 -&gt; M2 -&gt; M3/M4 -&gt; M5) sauf parallélisation explicite (SPEC 13).
- M3 démarre dès que `core/types.nim` est figé à M2.1 ; n'attends pas la fin de M2.
- Les huit motifs (SPEC 10) ne sont réalisables que par composition des constructions des sections 5 à 9 ; tout contournement noyau est refusé (R34).
- La version 1 exclut explicitement : exécution parallèle, mémoire longue durée, interface graphique, distribution multi-processus (SPEC 1). Toute sollicitation de ces sujets est hors périmètre : ne pose pas de fondations anticipées pour eux.

## Anti-configurations fréquentes

- Ne crée pas de classe `Agent`, `Role`, `BaseNode` ou similaire. Un rôle est un `RoleSpec`, une donnée (R31).
- Ne stocke pas d'état entre deux exécutions d'un nœud via une variable globale ou un champ de closure ; toute mémoire inter-tours passe par des slots déclarés (R31).
- N'ajoute pas de champ pratique aux types du noyau ; les champs libres vont dans `meta` (I5).
- Ne mets pas de logique de décision dans un message `mkInfo` ni de consommation de `mkInfo` (SPEC 5.4).
- Ne lève jamais d'exception depuis un `Tool.run` ou au-delà de la frontière du runtime (R21, R29).
- Ne référence jamais une closure dans un artefact sérialisé ; passe par le registre de fabriques (I4).
