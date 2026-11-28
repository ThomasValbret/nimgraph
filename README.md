# RECTIFICATIF ARCHITECTURAL PRIORITAIRE — NimAgent SDK, contrôle déclaratif et génération de CLI

## 1. Corriger le cadrage du mandat

Le précédent mandat parlait de développer un « terminal de programmation natif ».

Cette formulation est incorrecte.

**NimAgent est un SDK généraliste de construction d'agents compilés. La CLI est une modalité de contrôle optionnelle, dont l'interface doit être dérivée des capacités et options incorporées dans l'agent lors de sa construction.**

Nous ne développons pas un terminal destiné spécialement au code.

Nous développons les mécanismes permettant à un développeur de construire un agent Nim et de décider quelles parties de celui-ci seront pilotables par arguments, CLI interactive, API embarquée ou autres canaux.

Un agent de programmation comparable à pi servira de consommateur de référence pour tester ces mécanismes. Ce n'est pas le produit architectural à développer.

Cette correction prévaut sur toute instruction précédente qui conduirait à créer une CLI spécialisée pour la programmation.

## 2. Métaprogrammation et déclarations de contrôle

Étudie la meilleure manière d'exploiter les capacités de Nim : macros, pragmas, templates, types statiques, génériques et compilation conditionnelle.

Le but est que le constructeur de l'agent puisse **déclarer quelles capacités deviennent accessibles par chaque modalité de contrôle**, sans écrire lui-même le parseur, l'aide ou le dispatch des commandes correspondantes.

Les annotations, métadonnées ou déclarations de construction doivent pouvoir préciser :

- l'identifiant public d'une option ou commande ;
- son type ;
- sa description ;
- sa valeur initiale ;
- ses contraintes et valeurs autorisées ;
- sa visibilité selon les modes de contrôle ;
- sa mutabilité ;
- ses conditions d'autorisation ;
- son mécanisme de lecture ou de modification ;
- son éventuelle persistance ;
- ses dépendances envers d'autres capacités.

Une annotation ne confère pas automatiquement une permission. Elle déclare une surface de contrôle qui demeure subordonnée à la politique de l'hôte.

Ne force pas une syntaxe de macro particulière avant d'avoir examiné les possibilités réelles de Nim et les APIs existantes.

## 3. Génération des interfaces depuis une seule déclaration

Le SDK doit posséder une source d'autorité unique pour les contrôles incorporés dans l'agent.

À partir de cette déclaration, il doit pouvoir produire les adaptations nécessaires aux canaux sélectionnés.

Pour un agent intégrant la CLI, cela concerne notamment :

- le parseur des arguments admis ;
- les commandes interactives autorisées ;
- l'aide `--help` ;
- les descriptions et valeurs proposées ;
- la validation des entrées ;
- le routage vers les opérations du SDK ;
- les refus de modification.

**Ne construis pas une CLI générique appelant arbitrairement l'ensemble de l'API NimAgent.**

Une fonction interne du SDK n'est pas automatiquement une commande utilisateur.

Un module peut proposer des contrôles exportables, mais le constructeur reste libre de ne pas les exposer.

La CLI ne peut pas importer ou attacher silencieusement une capacité absente de la construction.

Exemples de résultats attendus :

- Un agent minimal embarquant un fournisseur et une commande `run` expose seulement ses contrôles autorisés.
- Un agent documentaire avec rôles sélectionnables expose les contrôles de rôle, si l'hôte les autorise.
- Un agent doté du module Git peut exposer des commandes Git locales.
- Un agent sans module Git ne présente aucun contrôle Git.
- Un agent sans CLI ne compile pas inutilement l'adaptateur terminal.

Le nom du binaire n'a aucune importance architecturale.

`nimcoder --help` doit fonctionner parce que l'exécutable `nimcoder` a incorporé le contrôle CLI, pas parce que le SDK possède une fonction spéciale pour NimCoder.

## 4. Statique, fixe et dynamique

Le constructeur doit pouvoir choisir le mode d'incorporation des composants.

**Statique à la compilation :** capacité, adaptateur ou valeur explicitement spécialisée et non remplaçable. La compilation peut en tirer parti pour réduire le code nécessaire.

**Fixe après construction :** composant présent dans le programme, éventuellement initialisé au démarrage, mais non modifiable par les canaux utilisateur.

**Dynamique borné :** paramètre modifiable dans les limites fixées par le constructeur.

**Attachement hôte :** composant, outil ou callback fourni explicitement par l'application selon un contrat public.

Ces distinctions s'appliquent, lorsque pertinent, aux fournisseurs, modèles, outils, permissions, hooks, skills, rôles, instructions, contexte, mémoire et modes d'exécution.

Une valeur modifiable ne doit pas imposer que toutes les autres valeurs du même composant soient modifiables.

Inversement, la compilation d'un adaptateur ne doit pas rendre son contrôle obligatoire.

Conserve et étends `ControlPolicy` plutôt que développer un système concurrent.

## 5. Interfaces de contrôle optionnelles

La CLI du SDK doit rester indépendante du métier de l'agent.

Les fonctions de base peuvent comprendre l'aide, les arguments, la session, l'historique, le streaming, la saisie interactive et les confirmations.

Les capacités propres à un métier proviennent exclusivement des modules incorporés.

Ainsi :

- Git local relève d'un module Git optionnel.
- Le shell relève d'un module de processus optionnel.
- Les rôles relèvent du module de rôles.
- Les pratiques dynamiques relèvent d'un module de contexte ou de skills.
- La navigation dans le workspace relève des modules de fichiers.
- Les commandes propres à une application peuvent être déclarées par son constructeur.

Ne code pas leurs commandes directement dans une CLI spécialisée de programmation.

Si plusieurs modules déclarent des commandes, la construction doit résoudre explicitement les conflits de noms ou refuser la configuration ambiguë.

## 6. Git et workspace : mécanismes génériques du SDK

Les exigences précédentes restent applicables, mais leur destination est précisée.

La gestion Git locale doit être un module public optionnel, utilisable aussi bien par un codeur que par un agent de maintenance ou d'automatisation.

La gestion des workspaces doit également être générique.

Le constructeur doit pouvoir autoriser :

- un périmètre initial limité ;
- plusieurs racines ;
- un périmètre extensible avec autorisation humaine ;
- un périmètre sans restriction supplémentaire du SDK, soumis aux droits du processus local.

Une extension du périmètre ne peut pas provenir de la simple création d'un répertoire.

`mkdir` est une opération sur le système de fichiers ; accorder un nouveau périmètre de travail est une décision d'autorité distincte.

Les autorisations peuvent être obtenues par un canal de contrôle disponible, puis appliquées aux outils concernés.

Ces mécanismes doivent fonctionner sans CLI si l'agent est piloté par une autre interface.

## 7. Rôles, bonnes pratiques et contexte dynamique

Les rôles et contributeurs de contexte de la PR #40 constituent les fondations à réutiliser.

Les bonnes pratiques doivent pouvoir être fournies par des modules ou catalogues optionnels et sélectionnées selon la tâche, les outils, le langage et le contexte courant.

Le développeur décide quelles pratiques sont fixes, facultatives, activables ou éditables.

L'utilisateur peut modifier les éléments autorisés sans acquérir de nouvelles permissions.

La sélection dynamique ne doit pas imposer un nouveau système d'orchestration ni un appel LLM supplémentaire pour chaque changement de tâche.

Le cache doit être pris en compte dans la construction du contexte : séparer les instructions stables, les préférences modifiables et les informations volatiles, préserver les révisions, éviter les reconstructions inutiles et exploiter le cache du fournisseur uniquement lorsqu'il est disponible.

La politique de contexte ne doit pas être liée à la présence du terminal.

## 8. Contrats et compatibilité

Examine les interfaces actuelles :

- `ControlPolicy` ;
- `cli/agentcli` ;
- `roles` ;
- `context/contributors` ;
- `context/project_guidance` ;
- `tools/registry` ;
- `shell` ;
- `worktools`.

Évite de dupliquer leurs fonctionnalités.

La métaprogrammation doit simplifier la construction des agents, pas conduire à un second runtime ou à une couche d'abstraction inutilement complexe.

Les constructeurs manuels doivent rester utilisables.

La déclaration de contrôle peut être facultative ou progressive : un développeur doit pouvoir construire un agent simple sans devoir maîtriser toute une DSL.

Si une solution fondée sur des macros offre un avantage réel, démontre-le par un exemple Nim compilable, un contrat public stable et une mesure de ce qu'elle évite de coder manuellement.

## 9. Qualification par plusieurs agents compilés

Utilise au moins trois constructions indépendantes :

**Agent minimal :** peu de contrôles, sans Git, sans shell, sans rôle dynamique, éventuellement sans CLI.

**Agent documentaire :** rôles sélectionnables et contexte évolutif, avec contrôle CLI autorisé mais sans outils de programmation.

**Agent codeur local :** shell, Git, workspace et bonnes pratiques dynamiques, selon les permissions choisies à la construction.

Vérifie que chaque exécutable expose exactement sa propre surface de contrôle.

Les commandes indisponibles doivent être absentes de l'aide et refusées si elles sont demandées directement.

Vérifie les paramètres fixes, les paramètres dynamiques, les refus de permissions, les confirmations, la reprise et la conservation des budgets.

Le codeur de type pi reste uniquement une recette d'intégration particulièrement exigeante.

**La réussite ne se mesure pas au nombre de fonctionnalités ajoutées à NimCoder, mais au fait qu'un autre développeur puisse construire un agent radicalement différent avec les mêmes modules, sans recopier leur infrastructure.**

## 10. Ordre des travaux

Commence par une courte étude du contrat déclaratif et des possibilités de métaprogrammation de Nim.

Implémente ensuite la plus petite verticalité réellement utilisable : déclaration d'un contrôle, génération de l'aide et du parseur correspondant, validation, application par le canal sélectionné, puis qualification sur deux exécutables différents.

Raccorde progressivement les modules Git, workspace, rôles et bonnes pratiques à cette architecture.

Ne bloque pas les fonctionnalités locales déjà disponibles sur une réécriture générale de la CLI.

Ne multiplie pas les tests ni les abstractions sans preuve d'un avantage concret.

La nouvelle architecture doit conserver les contrats du runtime : journal, session, autorisations, reprise, budgets et contrôle des effets.

## 11. Livrable attendu

Produis :

1. Un contrat public de déclaration des capacités contrôlables.
2. Une réalisation Nim utilisant la métaprogrammation lorsque cela apporte un avantage vérifié.
3. Une CLI optionnelle dérivée de ce contrat.
4. Une démonstration de paramètres fixes et modifiables.
5. Un raccordement initial aux modules déjà présents.
6. Des consommateurs compilés indépendants.
7. Des tests ciblés et un reçu de qualification.
8. Une justification des choix statiques et dynamiques.

Conserve les travaux Git local, workspace extensible et bonnes pratiques contextuelles dans le plan, en les réalisant comme des modules du SDK, jamais comme des privilèges d'une application de programmation.

**Objectif final : NimAgent doit permettre de fabriquer un agent natif dont la surface de contrôle découle automatiquement des capacités et politiques définies par son constructeur. La CLI est une projection de cet agent, pas une application autonome.**
