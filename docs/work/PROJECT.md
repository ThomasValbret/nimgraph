# Project: nimgraph (v1 Audit & Phase 2 Implementation)

## Architecture
- **Dependency layering (blocking, `R1`, `R2`, `I3`)**:
  - `src/core/` (`ids`, `types`, `state`, `delta`, `graph`, `validate`, `trace`, `checkpoint`, `runtime`, plus Phase 2 `payload`, `accounting`, `condition`, `builder`) depends ONLY on `std/*` and `./*`. Must compile and pass `tests/test_core_standalone.nim` with both `--threads:on` and `--threads:off`.
  - `src/channels/` and `src/roles/` depend on `core` (and `roles/loader.nim` delegates file I/O to `store`).
  - `src/motifs/` depends on `roles`, `channels`, `core`.
  - `src/llm/`, `src/tools/`, `src/store/` are independent of `core` (no import of `core`).
  - `src/adapters/` (or optional `nimagent` adapters under `src/adapters/` or `src/llm/`/`src/tools/` without adding `core` or `.nimble` dependencies) remain strictly optional (`C12.6`).
  - `src/cli/` (`orch`, `nimgraph`, `cli`, `control`, `renderer`, `runner` + split sub-modules) acts as thin host/CLI wiring with zero duplicated execution logic (`AC11.2`).
- **Core isolation ports**: External effects (`Rng`, `Clock`, `Executor`, `EventSink`, `LlmClient`, `ToolProvider`, plus Phase 2 `LeaseStore` / `HumanInputPort` / `AccountingSink`) are defined as closure records (`{.gcsafe.}`) and injected into `core` via `RunConfig` / `NodeContext`.
- **Three non-fungible planes (`D1`, `I10`)**: `mkControl` (routing/activation), `Slot`/`Delta`/`mkData` (data mutations only via `core/delta.nim`), `mkInfo` (observation only, never routed on edges/channels).

## Code Layout
```text
LICENSE                               # MIT license (C3.2)
AGENTS.md                             # Merged v1 + Phase 2 normative rules
.github/workflows/ci.yml              # Offline CI workflow (C3.3, C3.5)
docs/
  SPEC.md                             # v1 spec (cleaned of ORIGINAL_REQUEST.md refs)
  SPEC2.md                            # Phase 2 spec (copied from /home/nimblue/nimgraph/docs/SPEC2.md)
  SPEC-ISSUES.md                      # Issue log, SI-5 ratification, C-VER-1 & contract extensions
src/
  core/                               # Standalone kernel (I3): ids, types, state, delta, graph, validate, trace, checkpoint, runtime + Phase 2 payload, accounting, condition, builder
  channels/                           # ChannelRouter (csDirect, csBroadcast, csQueue, csLatest, csBarrier + bounded wait)
  store/                              # Atomic JSON Store + saveJsonIfAbsent (C2.7) + human input store
  llm/                                # LlmClient (mock, replay, gemini, openai_compat, keys, budget -> AccountingSink consumer)
  tools/                              # ToolProvider + dev/web/doc/sql tools
  roles/                              # RoleSpec loader + split node factories (C11)
  motifs/                             # 8 composable motifs with PayloadContracts (C1)
  cli/                                # Thin CLI + split config/parser/runner modules (C11)
  adapters/                           # Optional nimagent adapters (C12, zero core/nimble impact)
tests/
  test_*.nim                          # Unit/integration suites (incl. split test_cli_* suites)
  e2e/                                # Requirement-driven opaque-box 4-tier Python E2E suite
examples/                             # Unmodified 8 SPEC examples + demo graphs
```

## Feature Inventory
Every Step 0 Survey feature assigned to a milestone (none unassigned):
| # | Feature | Description | Milestone | Source |
|---|---------|-------------|-----------|--------|
| F01 | Doc Sync (`SPEC2.md`, `AGENTS.md`) | Copy `docs/SPEC2.md`, merge `/home/nimblue/nimgraph/AGENTS.md` onto `AGENTS.md` preserving all 96 v1 normative lines + cross-reference notes | M1 (`M_Sync_Audit`) | `SPEC2.md` C3, R1 |
| F02 | `SPEC.md` & `SPEC-ISSUES.md` Ratifications | Remove `ORIGINAL_REQUEST.md` refs (`C3.1`), ratify `SI-5`/`Q1` (`C3.4`), record `C-VER-1.1`/`C-VER-1.2` (`SI-10`), `C2.7` (`SI-11`), `C4` (`SI-12`), `SI-13`..`SI-16` (`RoleSpec.outputContract`, `EventSink`, `AccountingSink` EUR/micro-USD, `PLAN.md`, `C11.3`) | M1 (`M_Sync_Audit`) | `SPEC2.md` §5, §8, R1 |
| F03 | Repo Hygiene (`LICENSE` + Offline CI) | Add root MIT `LICENSE` (`C3.2`) and `.github/workflows/ci.yml` (`C3.3`, `C3.5`, `AC3.3` negative blocking-rule test) | M1 (`M_Sync_Audit`) | `SPEC2.md` §8, R1 |
| F04 | v1 Audit & Conformance Fixes | Reconcile `orch replay` delta verification (`R28`), align `AGENTS.md` `--roles` & `Q1` docs, fix `return <expr>` -> `result =` style in touched modules, verify 0 warnings & `T1`–`T12` | M1 (`M_Sync_Audit`) | `ORIGINAL_REQUEST.md` R2 |
| F05 | Semantic Payload Contracts (`C1`) | `src/core/payload.nim`, `PayloadConstraintKind`, `PayloadContract` on `EdgeDef`/`NodeDef`/`RoleSpec`, runtime enforcement + all 8 motifs updated | M2 (`M7`) | `SPEC2.md` §6 |
| F06 | Atomic Activation Lease & Epoch (`C2`, `C-VER-1`) | `ActivationId`, `Lease`, `epoch`, `Store.saveJsonIfAbsent` (`C2.7`), `LeaseStore` port, `ErrorKind.ekStale = "stale"`, `CurrentSchemaVersion = "1.1"`, `"1.0"` backward read | M2 (`M7`) | `SPEC2.md` §5, §7 |
| F07 | Multi-Run Checkpoint `"1.1"` & Resume (`C4`) | Checkpoint `"1.1"` (in-flight activations, envelopes, completed LLM attempts, J03 unknown-outcome external effects), idempotent resume, `"1.0"` read compatibility | M3 (`M8`) | `SPEC2.md` §9 |
| F08 | Injectable `AccountingSink` (`C5`) | `AttemptId`, `AccountingScope`, micro-USD `reserve`/`settle`/`markUnknown`/`releaseBeforeSend`, `BudgetTracker` refactored as consumer | M3 (`M8`) | `SPEC2.md` §10 |
| F09 | Versioned NDJSON `EventSink` (`C6`) | Persistent versioned NDJSON event stream, full lifecycle/accounting/error/LLM/tool/barrier events, saturation backpressure/fail-closed, timeline reconstruction | M3 (`M8`) | `SPEC2.md` §11 |
| F10 | Join Policies & Bounded `csQueue` (`C7`) | `JoinPolicy` (`all_required`, `quorum`, `first_success`), cancellation receipts, late-arrival rejection, bounded `csQueue` wait via `Clock` | M4 (`M9`) | `SPEC2.md` §12 |
| F11 | Programmatic `GraphDef` API & Subgraphs (`C8`) | Public builder API (`AC8.1` byte-identical canonical JSON), `ncSubgraph` slot namespacing, nested `AccountingScope`, embedded checkpoint, boundary checks | M4 (`M9`) | `SPEC2.md` §13 |
| F12 | Human Gate `ncHuman` (`C9`) | `NodeCategory.ncHuman = "human"`, persisted waiting status via Store port + `"1.1"` checkpoint, resume contract check, host confirmation callback | M5 (`M10`) | `SPEC2.md` §5, §14 |
| F13 | Closed Edge Condition Grammar (`C10`) | Typed `EdgeCondition` AST, pure evaluation, canonical JSON, `"1.0"` string translator keeping all 8 `examples/spec/*.json` & `"1.0"` traces working | M5 (`M10`) | `SPEC2.md` §15 |
| F14 | Oversized Module Split (`C11`) | Split `src/cli/runner.nim`, `src/roles/factories.nim`, `tests/test_cli.nim`, plus resolve/justify >20 KB files; zero duplicated CLI execution logic | M5 (`M10`) | `SPEC2.md` §16 |
| F15 | Optional `nimagent` Adapters (`C12`) | `nimagentLlmClient` & `nimagentToolProvider` preserving `core/execution.nim` gate, host confirmation, `AccountingSink`, typed `mkError`, zero core/nimble impact | M5 (`M10`) | `SPEC2.md` §17 |
| F16 | Phase 2 E2E Test Suite (`Tiers 1–4`) | Requirement-driven opaque-box E2E tests extending `tests/e2e/` for all Phase 2 features (`C1`–`C12`), `TEST_INFRA.md`, `TEST_READY.md` | M6 (`E2E_Track`) | `SPEC2.md`, Project Pattern |
| F17 | Final E2E Pass & Tier 5 Hardening | Run 100% E2E Tiers 1–4 against compiled binaries, run Tier 5 adversarial coverage hardening, run whole-project Forensic Audit | M7 (`Final_Milestone`) | Project Pattern |

## Milestones
| # | Name | Scope | Dependencies | Status |
|---|------|-------|-------------|--------|
| 1 | `M_Sync_Audit` | F01–F04 (R1 doc sync/ratifications/LICENSE/CI + R2 v1 audit fixes) | none | DONE (Iteration 1: 122/122 E2E, CLEAN audit) |
| 2 | `M7` | F05–F06 (`C1` PayloadContract + `C2`/`C-VER-1` ActivationId/Lease/epoch/ekStale/`"1.1"`) | M1 | DONE (Iteration 2: 122/122 E2E, 15/15 nimble test, CLEAN audit) |
| 3 | `M8` | F07–F09 (`C4` Checkpoint 1.1 + `C5` AccountingSink + `C6` NDJSON EventSink) | M2 | DONE (Iteration 4: 21 suites / 140 tests, CLEAN audit, Option a on T2-P2-C5-05) |
| 4 | `M9` | F10–F11 (`C7` JoinPolicy/bounded csQueue + `C8` Builder API/ncSubgraph) | M3 | IN_PROGRESS |
| 5 | `M10` | F12–F15 (`C9` ncHuman + `C10` EdgeCondition + `C11` Module Split + `C12` nimagent Adapters) | M4 | PLANNED |
| 6 | `E2E_Track` | F16 (Requirement-driven opaque-box E2E suite for Phase 2 + `TEST_READY.md`) | M1 (runs in parallel with M7–M10) | DONE (Iteration 3: 156 Phase 2 tests, CLEAN audit, TEST_READY.md published) |
| 7 | `Final_Milestone` | F17 (100% E2E Tiers 1–4 pass + Tier 5 adversarial hardening + whole-project audit) | M5, M6 | PLANNED |

## Interface Contracts
- **Schema Versioning (`C-VER-1`)**:
  - `M1` keeps `CurrentSchemaVersion* = "1.0"` until `M2 (M7.3)` delivers `ekStale` (`C2`) and bumps `CurrentSchemaVersion* = "1.1"`.
  - `"1.1"` readers accept `"1.0"` graphs, roles, checkpoints, edge conditions, and traces (with explicit defaults/translators documented in `SPEC-ISSUES.md`), and reject unknown versions (`!= "1.0"` and `!= "1.1"`).
  - `"1.0"` consumers explicitly reject `"1.1"` artifacts (`ekVersion`).
- **Core Isolation Ports (`src/core/types.nim` & new `src/core/*.nim`)**:
  - `LeaseStore* = object`: closure port (`acquire`, `release`, `read`) injected via `RunConfig`; implemented in `src/store/store.nim` via atomic `saveJsonIfAbsent` (`C2.7`).
  - `HumanInputPort* = object`: closure port (`pollInput`, `markWaiting`) injected via `RunConfig` for `ncHuman` (`C9`).
  - `AccountingSink* = object`: closure port (`reserve`, `settle`, `markUnknown`, `releaseBeforeSend` returning `Option[RuntimeError]`) using `AttemptId` (`ActivationId`), `AccountingScope`, `int64` micro-USD (`C5`).
  - `EventSink* = object`: extended or paired stream port emitting versioned `StreamEvent` / `InfoEvent` with bounded wait / fail-closed `Option[RuntimeError]` on saturation (`C6`).
- **Closed Enums in 1.1 (`C-VER-1.2`, `C1`, `C7`, `C10`)**:
  - `ErrorKind`: adds `ekStale = "stale"` only.
  - `NodeCategory`: adds `ncHuman = "human"` only.
  - `MessageKind`, `ChannelSemantics`: unchanged in 1.x.
  - `PayloadConstraintKind*`: `pckType, pckRequired, pckOptional, pckEnum, pckMin, pckMax, pckItems`.
  - `JoinPolicy*`: `jpAllRequired = "all_required"`, `jpQuorum = "quorum"`, `jpFirstSuccess = "first_success"`.
  - `EdgeCondition*`: closed typed AST (`ecAlways`, `ecSlotPresent`, `ecCompare`, `ecAnd`, `ecOr`).
