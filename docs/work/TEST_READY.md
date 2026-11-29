# TEST_READY — `nimgraph` Phase 2 E2E Suite (`E2E_Track` / `F16`)

**Status**: READY FOR `Final_Milestone` INTEGRATION (100% offline, opaque-box, requirement-driven)
**Authoritative Spec**: `docs/SPEC2.md` (`C-VER-1`, `C1`–`C12`, `AC1.1`–`AC12.3`), `docs/SPEC-ISSUES.md` (`SI-5`, `SI-10`–`SI-16`), `docs/SPEC.md`, `AGENTS.md`
**Test Infrastructure**: `TEST_INFRA.md`

---

## Test Runner

- **Phase 2 Command**:
  - Full Phase 2 suite: `python3 -B tests/e2e/run_phase2_e2e.py --bin bin/orch --tier all`
  - Incremental per-clause execution: `python3 -B tests/e2e/run_phase2_e2e.py --bin bin/orch --clause <C1,C2,...>`
  - Case listing: `python3 -B tests/e2e/run_phase2_e2e.py --list`
  - JSON report (`schemaVersion: "1.1"`): `python3 -B tests/e2e/run_phase2_e2e.py --bin bin/orch --tier all --json-report <path>`
- **Existing v1 Baseline Command**:
  - `python3 -B tests/e2e/run_e2e.py --bin bin/orch --tier all` (`122` tests; untouched v1 baseline. `Final_Milestone` will wire `cases/phase2_*.py` into `tests/e2e/run_e2e.py` `tier=all` once `M7`–`M10` are complete.)
- **Dry-run & CI Rules**:
  - `python3 -B tests/e2e/run_phase2_e2e.py --dry-run --bin bin/orch`
  - `python3 -B tests/ci/check_rules.py`
  - `python3 -B tests/ci/check_rules.py --self-test`
- **Expected**: All tests pass with exit code `0` once `M7`–`M10` are complete. (Missing binary exits `2`; any failing test or `--dry-run` violation exits `1`.)

---

## Coverage Summary

| Tier | Category | Count | Details |
|---|---|---|---|
| Tier 1 | Feature Coverage | `65` | `5` happy-path tests per feature across `13` Phase 2 areas (`C-VER-1`, `C1`–`C12`) |
| Tier 2 | Boundary & Corner | `65` | `5` boundary/negative/fail-closed tests per feature across `13` Phase 2 areas |
| Tier 3 | Cross-Feature | `18` | Pairwise combinations (`T3-P2-01..18`) |
| Tier 4 | Real-World Application | `8` | Multi-feature end-to-end offline scenarios (`T4-P2-01..08`) |
| **Total Phase 2** | **Phase 2 E2E** | **`156`** | **Alongside `122` preserved v1 tests = `278` total E2E tests** |

Supporting infrastructure (`<= 20480` B per new `.py` file, pure Python 3 stdlib, offline):
- `tests/e2e/run_phase2_e2e.py` (`12041` B)
- `tests/e2e/phase2_helpers.py` (`18772` B)
- `88` Phase 2 JSON fixtures across `10` directories under `tests/e2e/fixtures/phase2/`

---

## Feature Checklist

| # | Clause | Feature Area | Tier 1 | Tier 2 | Tier 3 | Tier 4 | Case Module | Fixture Directory |
|---|---|---|---|---|---|---|---|---|
| 1 | `C-VER-1` | Closed Enums & Schema Versioning (`1.0` <-> `1.1`) | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_ver.py` | `tests/e2e/fixtures/phase2/ver/` |
| 2 | `C1` | Semantic Payload Contracts (`PayloadContract`, `outputContract`) | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c1_contracts.py` | `tests/e2e/fixtures/phase2/c1_contracts/` |
| 3 | `C2` | Atomic Activation Lease & Epoch | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c2_leases.py` | `tests/e2e/fixtures/phase2/c2_leases/` |
| 4 | `C3` | CI & Repository Hygiene | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c3_c11_hygiene.py` | `tests/e2e/fixtures/phase2/c3_c11_hygiene/` |
| 5 | `C4` | Multi-Run Checkpoint `"1.1"` & Idempotent Resume | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c4_checkpoint.py` | `tests/e2e/fixtures/phase2/c4_checkpoint/` |
| 6 | `C5` | Injectable `AccountingSink` (micro-USD) & `BudgetTracker` | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c5_c6_accounting_events.py` | `tests/e2e/fixtures/phase2/c5_c6_accounting_events/` |
| 7 | `C6` | Versioned NDJSON `EventSink` Export | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c5_c6_accounting_events.py` | `tests/e2e/fixtures/phase2/c5_c6_accounting_events/` |
| 8 | `C7` | Explicit `JoinPolicy` & Bounded `csQueue` Wait | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c7_c8_joins_subgraphs.py` | `tests/e2e/fixtures/phase2/c7_c8_joins_subgraphs/` |
| 9 | `C8` | Programmatic `GraphDef` Builder API & Subgraph Isolation | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c7_c8_joins_subgraphs.py` | `tests/e2e/fixtures/phase2/c7_c8_joins_subgraphs/` |
| 10 | `C9` | Human Gate (`ncHuman`) & Host Confirmation | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c9_c10_human_conditions.py` | `tests/e2e/fixtures/phase2/c9_c10_human_conditions/` |
| 11 | `C10` | Closed Edge Condition Grammar (`EdgeCondition`) | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c9_c10_human_conditions.py` | `tests/e2e/fixtures/phase2/c9_c10_human_conditions/` |
| 12 | `C11` | Oversized Module Split & `<= 20 KB` Rule | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c3_c11_hygiene.py` | `tests/e2e/fixtures/phase2/c3_c11_hygiene/` |
| 13 | `C12` | Optional `nimagent` First-Party Adapters | `5` | `5` | ✓ | ✓ | `tests/e2e/cases/phase2_c12_nimagent.py` | `tests/e2e/fixtures/phase2/c12_nimagent/` |
| — | `T3`+`T4` | Cross-Feature Pairwise (`T3-P2-01..18`) & Scenarios (`T4-P2-01..08`) | — | — | `18` | `8` | `tests/e2e/cases/phase2_t3_t4_scenarios.py` | `tests/e2e/fixtures/phase2/t3_t4_scenarios/` |

---

## Gate & Integration Notes for Final_Milestone

### Iteration 3 Gate Status
- **Iteration 3 Gate**: **PASS**
  - `reviewer_r3`: **APPROVE**
  - `challenger_r3`: **CONFIRMED**
  - `auditor_r3`: **CLEAN**

### Pre-M10 Verification Baseline (Verified Offline)
- **v1 E2E baseline** (`python3 -B tests/e2e/run_e2e.py --bin bin/orch --tier all`): **122/122 PASS** (`0` failed, `1.226s`).
- **Phase 2 live subset** (`python3 -B tests/e2e/run_phase2_e2e.py --bin bin/orch --clause C1,C3,T2-P2-C5-04`): **21/21 PASS** (`0` failed, `52.754s`).
- **Phase 2 structural dry-run** (`python3 -B tests/e2e/run_phase2_e2e.py --dry-run --bin bin/orch`): **156/156 PASS** (`DRY-RUN OK: 10 case modules, 156 total cases (156 selected), 88 Phase 2 JSON fixtures`).
- **CI blocking rules & negative self-test**:
  - `python3 -B tests/ci/check_rules.py`: **PASS** (`CHECK_RULES OK: BR-1..10, R37, AC3.2, and C11.3 passed.`)
  - `python3 -B tests/ci/check_rules.py --self-test`: **PASS** (`SELF-TEST OK: clean baseline passed and all 6 blocking-rule mutations failed closed.`)

### Cross-Track Implementation Defects & Integration Items for `M7`/`M8`/`M10` & `Final_Milestone`
1. **`M7` (`T2-P2-VER-02` & `T1-P2-C3-05`)**:
   - `T2-P2-VER-02`: `src/core/trace.nim:179` (`runtimeErrorFromJson`) / `src/core/types.nim:491` (`parseErrorKind`) accepts a `"schemaVersion": "1.0"` `TraceFile` containing `"1.1"`-only `ErrorKind.ekStale` (`"stale"`) instead of rejecting it fail-closed under `"1.0"`.
   - `T1-P2-C3-05`: `orch replay` on `"1.0"` `examples/spec/results/traces/01_sequential.json` fails if `finalState` re-serializes `"schemaVersion": "1.1"` instead of preserving `"1.0"` during `"1.0"` replay verification (must remain guarded across `M7`/`M8` state/checkpoint `"1.1"` changes).
2. **`M10` (`T2-P2-C10-04`)**:
   - `src/cli/runner.nim:607-609` (line `601-603` prior to `M7` `payloadContract` insertion) checks `if item.hasKey("condition") and item["condition"].kind == JString:` and silently ignores non-string `EdgeDef.condition` objects (such as a `"1.1"` typed AST object placed in a `"1.0"` graph) instead of failing closed.
3. **`Final_Milestone` Integration**:
   - Wire `cases/phase2_*.py` into `tests/e2e/run_e2e.py` `tier=all` once `M7`–`M10` complete, so the unified runner executes all `278` tests (`122` v1 + `156` Phase 2).
