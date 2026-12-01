# Contrat d'interopérabilité inter-processus (consommateur externe)

Document normatif destiné aux consommateurs hors dépôt (axe nimFactory). Il décrit les artefacts persistés produits par nimgraph en schéma `"1.0"` / `"1.1"` et les règles de lecture fermées. Il ne remplace pas `docs/SPEC.md` ni `docs/SPEC2.md` ; en cas de divergence constatée, le dépôt fait foi et l'écart DOIT être consigné dans `docs/SPEC-ISSUES.md`.

Références : `C2`, `C4`, `C6`, `C-VER-1`, `SI-10`, `SI-12`, `SI-19`, `SI-22`, `I2`, `R9`, `R12`.

## 1. Politique de versionnement (semver de schéma)

| Version | Statut | Producteur courant | Lecteur `"1.0"` | Lecteur `"1.1"` |
| --- | --- | --- | --- | --- |
| `"1.0"` | Supportée (lecture) | Artefacts v1 archivés | Accepte | Accepte (valeurs Phase 2 vides / défauts) |
| `"1.1"` | Courante (`CurrentSchemaVersion`) | Tout nouvel artefact persisté | **Rejette** explicitement (`ekVersion`) | Accepte |
| autre (`"1.2"`, absente, non-string) | Inconnue | Interdite | **Rejette** | **Rejette** |

Règles gelées (`C-VER-1`, `SI-10`) :

1. Aucun décodage au mieux d'une `schemaVersion` inconnue (`I2`, `R9`).
2. En `"1.1"`, seules les extensions d'énumération autorisées sont `ErrorKind.ekStale = "stale"` et `NodeCategory.ncHuman = "human"`. Toute autre valeur d'énumération inconnue est rejetée.
3. `RunStatus.rsWaiting = "waiting"` est un état d'exécution persisté `"1.1"` (`SI-19`) : un lecteur `"1.0"` DOIT rejeter `status == "waiting"` sur `Checkpoint` et `TraceFile`.
4. Les clés JSON sérialisées sont triées canoniquement (`R12`) ; un consommateur NE DOIT PAS dépendre de l'ordre d'apparition des clés à l'écriture.

## 2. Store fichiers et clés de bail (`C2`, `C2.8`)

Racine : répertoire passé à `--store-dir` (CLI) / `Store.rootDir`.

Clé canonique d'un bail (chemin relatif injectif sous la racine) :

```text
leases/<runId_enc>/<nodeId_enc>/<branch_enc>/attempt_<N>.json
```

Encodage de segment (`encodeSeg`) :

- caractère dans `[A-Za-z0-9-]` : recopié tel quel ;
- autre caractère : `_` suivi de l'octet en hexadécimal majuscule sur 2 chiffres ;
- chaîne vide : littéral `_empty` (distinct de la branche littérale `"_empty"`, encodée `_5Fempty`).

Exemple : activation `(runId=interop-run, nodeId=step-a, branch=main, attempt=0)` →

```text
leases/interop-run/step-a/main/attempt_0.json
```

Avec underscores (`runId=interop_run`) le segment devient `interop_5Frun` car `_` est encodé.

### Objet `Lease` (JSON, `schemaVersion` obligatoire)

Champs requis :

| Champ | Type | Sémantique |
| --- | --- | --- |
| `schemaVersion` | string | `"1.1"` pour les baux produits aujourd'hui |
| `activationId` | object | `{runId, nodeId, branch, attempt}` (clés triées) |
| `epoch` | int | monotone, `>= 1` |
| `acquiredAtMs` | int | horloge injectée |
| `expiresAtMs` | int | expiration via `Clock` (`C2.4`) |
| `released` | bool | libération à publication / expiration |

Un consommateur externe lit le fichier ; l'acquisition concurrente reste côté noyau via écritures conditionnelles atomiques (`saveJsonIfAbsent` / `compareAndSwapJson`, `SI-11`). Deux baux valides non expirés sur la même activation sont impossibles par construction (`C2.8`).

## 3. Checkpoint (`C4`, `SI-12`, `AC4.3`)

### 3.1 Champs communs (`"1.0"` et `"1.1"`)

`schemaVersion`, `runId`, `graphId`, `step` (`>= 0`), `status` (`pending`\|`running`\|`completed`\|`failed`\|`waiting`), `state` (objet versionné), `readyNodes` (tableau de strings).

Optionnels utiles : `completedNodes`, `graphHash`, `nextSeq`, `channelStates`, `meta`.

### 3.2 Extensions obligatoires en `"1.1"`

Tableaux requis (éventuellement vides) : `activations`, `inTransitEnvelopes`, `completedAttempts`, `unknownEffects`.

- `activations[]` : `{activationId, epoch, state, lease?, stagedOutcome?}` avec `state ∈ {pending,running,completed,unknown,failed}`.
- `unknownEffects[]` : effets externes d'issue inconnue (`J03`) — `{activationId, epoch, effectKind, status, reason}` ; le noyau expose le statut, le consommateur décide (pas de relance automatique).

### 3.3 Matrice de compatibilité (`SI-12`)

| Artefact lu | Lecteur `"1.0"` | Lecteur `"1.1"` |
| --- | --- | --- |
| Checkpoint `"1.0"` | Accepte ; champs Phase 2 absents ou tableaux vides uniquement | Accepte ; champs Phase 2 traités comme vides |
| Checkpoint `"1.1"` | **Rejette** (`ekVersion`) | Accepte |
| Checkpoint `"1.0"` + `status=waiting` | **Rejette** (`SI-19`) | N/A (producteur `"1.0"` ne DOIT PAS écrire `waiting`) |
| Checkpoint `"1.1"` + `status=waiting` | **Rejette** (version) | Accepte (`C9` / `AC9.1`) |
| Version hors `{"1.0","1.1"}` | **Rejette** | **Rejette** |

Un Checkpoint `"1.0"` NE DOIT PAS contenir de sous-artefact `"1.1"` ni de tableaux Phase 2 non vides (`activations`, `inTransitEnvelopes`, `completedAttempts`, `unknownEffects`).

## 4. Flux d'événements NDJSON (`C6`, `AC6.2`, `AC6.3`)

Fichier produit par `--events` / `--events-out` : une ligne JSON par événement, `schemaVersion == "1.1"` stricte à la lecture du flux (le codec noyau refuse toute autre version).

Champs communs d'une ligne :

| Champ | Type | Notes |
| --- | --- | --- |
| `schemaVersion` | string | `"1.1"` |
| `eventType` | string | somme fermée ci-dessous |
| `seq` | int | monotone strictement croissant dans le flux |
| `timestampMs` | int | horloge injectée |
| `runId` | string | non vide |
| `step` | int | `>= 0` |
| `nodeId` | string | optionnel |
| `status` | string | optionnel |
| `payload` | object | optionnel ; canonique |

`eventType` fermés : `run_start`, `run_end`, `step_start`, `step_end`, `activation_start`, `activation_end`, `delta_applied`, `conflict_resolved`, `envelope_sent`, `envelope_delivered`, `barrier_decision`, `llm_call`, `tool_call`, `accounting_reserve`, `accounting_settle`, `accounting_unknown`, `accounting_release_before_send`, `checkpoint`, `info`, `error`.

Saturation (`AC6.3`) : le puits borné attend jusqu'à `maxWaitMs` (via `Clock`) puis échoue fermé (`errEventSinkSaturated`) — **jamais** de jet silencieux. Un consommateur externe qui lit un fichier déjà écrit n'implémente pas la saturation ; il DOIT toutefois traiter un flux tronqué / JSON invalide comme échec fermé.

Rejet d'une version inconnue : toute ligne avec `schemaVersion` ≠ `"1.1"` (y compris `"1.0"` et `"1.2"`) DOIT être refusée explicitement.

## 5. TraceFile et GraphDef

### 5.1 TraceFile (rejeu déterministe, `R28`)

Champs : `schemaVersion`, `runId`, `graphId`, `status`, `initialState`, `finalState`, `records`, `infoEvents`, `error`, `graphHash`, `meta`.

- Lecteur `"1.1"` : accepte TraceFile `"1.0"` et `"1.1"` (traces archivées `examples/spec/results/traces/` restent rejouables, SPEC2 §20).
- Lecteur `"1.0"` : rejette `"1.1"`, `status=waiting`, et `ErrorKind` `"stale"`.

### 5.2 GraphDef

- `"1.0"` : catégories sans `human` ; conditions d'arête éventuellement chaînes legacy (traducteur `C10.3` à la charge).
- `"1.1"` : peut déclarer `ncHuman`, `payloadContract`, conditions typées, politiques de jointure ; un consommateur `"1.0"` rejette ces artefacts.

## 6. Conformance consommateur naïf

Le script `tests/ci/consumer_conformance.py` (stdlib Python uniquement, **aucun import** de code nimgraph) vérifie :

1. lecture d'un bail sous la clé Store documentée ;
2. acceptation Checkpoint `"1.0"` et `"1.1"` par un lecteur `"1.1"` ;
3. rejet Checkpoint `"1.1"` / `waiting` par un lecteur `"1.0"` (`SI-12`, `SI-19`) ;
4. lecture NDJSON `"1.1"` et rejet fermé d'une version inconnue ;
5. optionnellement, les artefacts d'un run `orch … --mode mock` (`--store-dir`, `--checkpoint`, `--events-out`).

Ce script est exécuté en CI (job `interop-consumer`).

## 7. Fournisseurs par rôle : liaison injectée par l'hôte

La CLI peut exposer `--mode routed --llm-bindings <bindings.json>` lorsque la `ControlPolicy` de l'hôte autorise les fournisseurs réels. Cette liaison est distincte du `GraphDef` : elle ne crée pas de catégorie de nœud ni de fournisseur supplémentaire dans les énumérations fermées. Un budget explicite, strictement positif et inférieur à 10 EUR est requis.

Le document d'hôte `schemaVersion: "1.0"` contient un tableau `routes`, avec une entrée par rôle LLM : `roleId`, `model`, `provider` (`gemini` ou `openai_compat`), `baseUrl`, `keyEnv` et éventuellement `allowUnauthenticated`. `keyEnv` désigne une variable d'environnement au nom préfixé `NIMGRAPH_PROVIDER_` ; la valeur secrète ne figure ni dans le document ni dans le graphe. Les variables de cet espace sont ajoutées au caviardage. `allowUnauthenticated` n'est accepté que pour un endpoint OpenAI compatible local. Une URL est HTTPS, sauf HTTP sur l'interface locale. Les clés et champs inconnus sont refusés.

Avant le lancement, chaque nœud LLM, y compris dans un sous-graphe inline, doit posséder un rôle explicite dont le modèle correspond exactement à une route. Une route manquante, un modèle différent ou un sous-graphe non inspectable interrompt le lancement avant les appels. Les clients partagent l'autorité comptable de l'exécution ; aucun repli vers un autre fournisseur ni nouvelle tentative réseau implicite n'est appliqué par le routeur.

Le budget fourni au moteur s'appuie sur son estimation tarifaire et ne garantit pas la facture du fournisseur. Les tarifs de repli des modèles inconnus et l'estimation des entrées doivent être qualifiés avant de considérer ce plafond comme une garantie de dépense externe. Les fonctions spécifiques à un fournisseur et les APIs OpenAI compatibles sont soumises à leurs propres limites ; notamment la compatibilité Claude doit être qualifiée pour chaque usage.
