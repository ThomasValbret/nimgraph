# Test Infrastructure — `nimgraph` Phase 2 E2E Suite (`E2E_Track`)

## 1. Purpose & Scope

This document defines the requirement-driven, 100% offline, opaque-box 4-tier Python E2E test infrastructure for Phase 2 of `nimgraph` (`docs/SPEC2.md` §5–§17, `docs/SPEC-ISSUES.md` `SI-10`–`SI-16`, `PROJECT.md` `F16` / `E2E_Track`).

- **Authoritative sources**: `docs/SPEC2.md` (`C-VER-1`, `C1`–`C12`, `AC1.1`–`AC12.3`), `docs/SPEC-ISSUES.md` (`SI-5`, `SI-10`–`SI-16`), `docs/SPEC.md` (`D1`–`D7`, `I1`–`I10`, `P1`–`P6`, `R1`–`R38`), `AGENTS.md`, and `PROJECT.md`.
- **Preserved v1 baseline**: `tests/e2e/run_e2e.py`, `tests/e2e/harness.py`, `tests/e2e/stub_orch.py`, `tests/e2e/cases/tier1_features.py`..`tier4_scenarios.py` (122 tests), and `tests/e2e/fixtures/{graphs,roles,roles_invalid,traces,web}/` remain **100% untouched**.
- **CI & rule constraints (`tests/ci/check_rules.py`, `C11.3`)**:
  - Every new `.py` file under `tests/e2e/` MUST be strictly **`<= 20480` bytes** (no exemption comments).
  - Pure Python 3 stdlib only; zero external pip packages.
  - Zero occurrences of forbidden legacy origin-doc filenames anywhere in `tests/e2e/**/*.py` or fixtures.
  - Strictly offline: every subprocess uses a fresh `tempfile.TemporaryDirectory`, strips API key env vars (`SENSITIVE_ENV_VARS`), sets `NIMGRAPH_WEB_FIXTURES`, never runs `orch`/`nimgraph` with `cwd == REPO_ROOT` or `REPO_ROOT/docs`, and never reads `.keys`.

---

## 2. Phase 2 Feature Mapping (`13` Feature Areas, `AC1`–`AC12`)

| # | Clause | Feature Area | Acceptance Criteria | Observable CLI / Offline Verification Surface |
|---|---|---|---|---|
| 1 | `C-VER-1` | Closed Enums & Schema Versioning (`1.0` <-> `1.1`) | `C-VER-1.1`–`C-VER-1.4`, `SI-10`, `SI-12` | `orch validate/inspect/run/replay/nodes` (`--json`); `CurrentSchemaVersion == "1.1"`; `ekStale` & `ncHuman` only additions; `"1.1"` reads `"1.0"`, rejects unknown; `"1.0"` rejects `"1.1"` (`ekVersion`). |
| 2 | `C1` | Semantic Payload Contracts (`PayloadContract`, `outputContract`) | `AC1.1`–`AC1.4`, `SI-13` | `EdgeDef`/`NodeDef.payloadContract`, `RoleSpec.outputContract` (mandatory in `"1.1"`, optional in `"1.0"`); closed `PayloadConstraintKind`; 8 motifs; `ekContract`/`errPayloadContract`; deterministic replay. |
| 3 | `C2` | Atomic Activation Lease & Epoch | `AC2.1`–`AC2.4`, `SI-11` | Shared Store atomic `saveJsonIfAbsent`; concurrent `orch run` collision refusal (`errLeaseRefused`); TTL expiry & monotonic `epoch`; late result rejected `ekStale` (`errStaleEpoch`). |
| 4 | `C3` | CI & Repository Hygiene | `AC3.1`–`AC3.3`, `SI-5` | `LICENSE` (MIT), `.github/workflows/ci.yml`, `check_rules.py` & `--self-test`, `nimble build` (0 warnings), standalone core (`--threads:on/off`), `examples/` deterministic replay. |
| 5 | `C4` | Multi-Run Checkpoint `"1.1"` & Idempotent Resume | `AC4.1`–`AC4.3`, `SI-12` | `"1.1"` checkpoint (`activations`, `inTransitEnvelopes`, `completedAttempts`, `unknownEffects`); resume at all 6 `C4.4` fragility points; J03 unknown-outcome exposure without retry; `"1.0"` forward-read. |
| 6 | `C5` | Injectable `AccountingSink` (micro-USD) & `BudgetTracker` | `AC5.1`–`AC5.4`, `SI-15` | Integer micro-USD `reserve`/`settle`/`markUnknown`/`releaseBeforeSend` per `AttemptId` & `AccountingScope`; atomic ceiling enforcement; `--max-budget-eur` (< 10.0 EUR); transport retry accounting. |
| 7 | `C6` | Versioned NDJSON `EventSink` Export | `AC6.1`–`AC6.3`, `SI-14` | Versioned `.ndjson` event stream (`schemaVersion: "1.1"`, monotonic seq); full causal timeline reconstruction; parity with `TraceFile`; unknown-version & saturation fail-closed behavior. |
| 8 | `C7` | Explicit `JoinPolicy` & Bounded `csQueue` Wait | `AC7.1`–`AC7.4` | Closed `JoinPolicy` (`all_required`, `quorum`, `first_success`); cancellation receipts; late-arrival typed rejection; `quorum(n)` early fail; `csQueue` bounded wait timeout (`ekChannel`). |
| 9 | `C8` | Programmatic `GraphDef` Builder API & Subgraph Isolation | `AC8.1`–`AC8.3` | `src/core/builder.nim` byte-identical canonical JSON (`AC8.1`); `ncSubgraph` namespaced slots, boundary checks, nested `AccountingScope`, embedded checkpoint, `all_required`/`first_success` failure isolation. |
| 10 | `C9` | Human Gate (`ncHuman`) & Host Confirmation | `AC9.1`–`AC9.2`, `SI-10` | `NodeCategory.ncHuman = "human"`; pause in `"waiting"` status + `"1.1"` checkpoint; resume validation against outgoing `payloadContract`; host confirmation callback; zero downstream effects on invalid input. |
| 11 | `C10` | Closed Edge Condition Grammar (`EdgeCondition`) | `AC10.1`–`AC10.3` | Typed `EdgeCondition` AST (`ecAlways`, `ecSlotPresent`, `ecCompare`, `ecAnd`, `ecOr`); pure evaluation; load-time rejection of out-of-grammar strings; `"1.0"` translator running all 8 `examples/spec/*.json` & traces unmodified. |
| 12 | `C11` | Oversized Module Split & `<= 20 KB` Rule | `AC11.1`–`AC11.2`, `SI-16` | Split `runner.nim`, `factories.nim`, `test_cli.nim`; all new/split files `<= 20 KB` or justified; zero duplicated execution logic in `src/cli/`; `orch`/`nimgraph` parity & split `nimble test` targets. |
| 13 | `C12` | Optional `nimagent` First-Party Adapters | `AC12.1`–`AC12.3` | Standard `nimble build` without adapters (`C12.6`, 0 new deps); offline `nimagentLlmClient` & `nimagentToolProvider` via `core/execution.nim` gate; host confirmation denial & mandate refusal -> `mkError`; `AccountingSink` parity. |

---

## 3. Architecture & File Layout

```text
tests/e2e/
├── run_phase2_e2e.py                       # [Infra] Auto-discovering Phase 2 runner (<= 20480 B)
├── phase2_helpers.py                       # [Infra] Shared builders, CLI/NDJSON/repo helpers (<= 20480 B)
├── cases/
│   ├── phase2_ver.py                       # [Writer 1] C-VER-1 (5 T1 + 5 T2 = 10)
│   ├── phase2_c1_contracts.py              # [Writer 2] C1      (5 T1 + 5 T2 = 10)
│   ├── phase2_c2_leases.py                 # [Writer 3] C2      (5 T1 + 5 T2 = 10)
│   ├── phase2_c3_c11_hygiene.py            # [Writer 4] C3+C11  (10 T1 + 10 T2 = 20)
│   ├── phase2_c4_checkpoint.py             # [Writer 5] C4      (5 T1 + 5 T2 = 10)
│   ├── phase2_c5_c6_accounting_events.py   # [Writer 6] C5+C6   (10 T1 + 10 T2 = 20)
│   ├── phase2_c7_c8_joins_subgraphs.py     # [Writer 7] C7+C8   (10 T1 + 10 T2 = 20)
│   ├── phase2_c9_c10_human_conditions.py   # [Writer 8] C9+C10  (10 T1 + 10 T2 = 20)
│   ├── phase2_c12_nimagent.py              # [Writer 9] C12     (5 T1 + 5 T2 = 10)
│   └── phase2_t3_t4_scenarios.py           # [Writer 10] T3+T4  (18 T3 + 8 T4 = 26)
└── fixtures/
    └── phase2/
        ├── ver/
        ├── c1_contracts/
        ├── c2_leases/
        ├── c3_c11_hygiene/
        ├── c4_checkpoint/
        ├── c5_c6_accounting_events/
        ├── c7_c8_joins_subgraphs/
        ├── c9_c10_human_conditions/
        ├── c12_nimagent/
        └── t3_t4_scenarios/
```

### 3.1 Runner Contract (`tests/e2e/run_phase2_e2e.py`)
- Sets `sys.dont_write_bytecode = True` before importing local modules.
- Reuses `TargetConfig`, `TestCase`, and `run_cli` from `harness.py` (read-only).
- Auto-discovers `cases/phase2_*.py` in sorted order (`sorted((E2E_DIR / "cases").glob("phase2_*.py"))`) and calls `get_cases()`.
- **CLI flags**:
  - `--bin <path>`: binary resolution order `--bin` -> `NIMGRAPH_BIN` -> `bin/orch` -> `bin/nimgraph` (plus `secondary_cmd` sibling). Exit `2` if missing.
  - `--tier {1,2,3,4,all}` (default `all`).
  - `--clause <csv>`: case-insensitive boundary-aware filter matching `area` or `test_id` (e.g., `--clause C1,C2` or `--clause VER`).
  - `--list`: prints `test_id\tT{tier}\t{area}\t{name}` and `Total: N tests`, exits `0`.
  - `--dry-run`: validates clean import of every `phase2_*.py`, unique `test_id`s, `tier in {1,2,3,4}`, `<= 20480` B on all new `.py` files under `tests/e2e/`, zero forbidden origin-doc filename references in `tests/e2e/**/*.py`, valid JSON for all `.json` under `tests/e2e/fixtures/phase2/`, and target binary `--help` exit `0`.
  - `--json-report <path>`: writes report JSON with `schemaVersion: "1.1"`, `target`, `tier`, `clause`, `total`, `passed`, `failed`, `durationSec`, `tiers`, `results`.
  - `-v`, `--verbose`: prints per-test status.
- **Exit codes**: `0` on `failed == 0 and total > 0` (or `--list`, or passing `--dry-run`), `1` on failures / zero matching tests / `--dry-run` violations, `2` on missing binary.

### 3.2 Helper Library (`tests/e2e/phase2_helpers.py`)
- `PHASE2_FIXTURES_DIR`: `E2E_DIR / "fixtures" / "phase2"`.
- Fixture/workspace helpers: `load_phase2_fixture(*parts)`, `read_phase2_text(*parts)`, `write_phase2_graph(ws, rel, data)`.
- Subprocess & assertion helpers: `run_orch(...)`, `run_secondary(...)`, `assert_cli_ok(...)`, `assert_cli_fail(...)`, `assert_usage_err(...)`, `parse_json_stdout(...)`, `parse_ndjson(...)`.
- Opaque-box flag discovery: `detect_cli_flag(target, subcmd, candidates)` inspects `<bin> <subcmd> --help`, caches per `(cmd, subcmd)`, and raises `AssertionError("Phase 2 CLI flag missing from <subcmd> --help: tried ...")` if absent (failing explicitly pre-M10 rather than skipping).
- Phase 2 JSON builders: `make_payload_contract(...)`, `make_edge_condition(...)` (`cond_always`, `cond_slot_present`, `cond_compare`, `cond_and`, `cond_or`), `make_join_config(...)`, `make_phase2_graph(...)`, `make_phase2_role(...)`, `make_phase2_roles_dir(...)`, `make_human_node(...)`, `make_subgraph_node(...)`.
- Repo/offline verification helper: `run_repo_cmd(args, timeout=60.0)` for `check_rules.py`, `nimble`, `nim c`, and `git ls-files` (rejecting direct `orch`/`nimgraph` runs in `REPO_ROOT` to protect `.keys`).

---

## 4. Tier Structure & Thresholds (`156` Tests Total)

With `N = 13` Phase 2 feature areas (`C-VER-1`, `C1`–`C12`):
- **Tier 1 — Happy-Path Feature Tests**: `65` tests (`5` per feature area: `T1-P2-VER-01..05`, `T1-P2-C1-01..05`, ..., `T1-P2-C12-01..05`).
- **Tier 2 — Boundary, Corner & Negative Fail-Closed Tests**: `65` tests (`5` per feature area: `T2-P2-VER-01..05`, `T2-P2-C1-01..05`, ..., `T2-P2-C12-01..05`).
- **Tier 3 — Cross-Feature Pairwise Combinations**: `18` tests (`T3-P2-01..18`, `>= N = 13`).
- **Tier 4 — Realistic Multi-Feature Scenarios**: `8` tests (`T4-P2-01..08`, `>= max(5, ceil(N/2)) = 7`).
- **Combined Phase 2 Threshold**: **`65 + 65 + 18 + 8 = 156` tests** (100% pass required at `Final_Milestone` alongside all 122 v1 tests).

---

## 5. Verification Commands

```bash
# 1. Syntax & CI rule compliance
python3 -m py_compile tests/e2e/run_phase2_e2e.py tests/e2e/phase2_helpers.py
python3 tests/ci/check_rules.py
wc -c tests/e2e/run_phase2_e2e.py tests/e2e/phase2_helpers.py tests/e2e/cases/phase2_*.py

# 2. Structural & discovery checks
python3 tests/e2e/run_phase2_e2e.py --list
python3 tests/e2e/run_phase2_e2e.py --dry-run --bin bin/orch

# 3. Incremental per-milestone execution (example)
python3 tests/e2e/run_phase2_e2e.py --bin bin/orch --clause VER,C1,C2 -v

# 4. Full Phase 2 suite + JSON report
python3 tests/e2e/run_phase2_e2e.py --bin bin/orch --tier all --json-report phase2_e2e_report.json -v
```
