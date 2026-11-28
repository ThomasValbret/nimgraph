# `nimgraph` Opaque-Box E2E Test Suite (`tests/e2e/`)

Pure Python 3 stdlib (zero external dependencies) 4-tier opaque-box E2E test suite verifying `bin/orch` and `bin/nimgraph`.

## 100% Offline Guarantee
- All Tiers 1–4 run **100% offline** using `--mode mock`, `--mode replay`, offline web fixtures, isolated temporary `git` repos, and temporary SQLite databases.
- Every test executes inside a fresh `tempfile.TemporaryDirectory` with API keys stripped from the environment.
- Repository `.keys` files are **never** read or copied.

## Usage

```bash
# List all 122 tests across Tiers 1-4
python3 tests/e2e/run_e2e.py --list

# Run all tiers against compiled binary (auto-resolves NIMGRAPH_BIN, bin/orch, or bin/nimgraph)
python3 tests/e2e/run_e2e.py --tier all -v

# Run a specific binary and tier, emitting a JSON report
python3 tests/e2e/run_e2e.py --bin bin/orch --tier 1 --json-report e2e_report.json -v

# Self-verify test suite mechanics against the offline contract stub (ONLY when --self-test is passed)
python3 tests/e2e/run_e2e.py --self-test -v
```

## CLI Flags
- `--bin <path>`: Explicit path to `orch` / `nimgraph` binary (overrides `NIMGRAPH_BIN`, `bin/orch`, `bin/nimgraph`).
- `--tier 1|2|3|4|all`: Select tier(s) to run (default: `all`).
- `--self-test`: Execute against `tests/e2e/stub_orch.py` (never used silently without this flag).
- `--list`: Print all test IDs and descriptions without running them.
- `--json-report <path>`: Write structured JSON summary report to `<path>`.
- `-v`, `--verbose`: Print per-test PASS/FAIL details.

## Directory Layout
- `run_e2e.py`: CLI test runner and binary resolver.
- `harness.py`: Subprocess & PTY runner, ANSI SGR/UTF-8 width parser, juxtaposed/stream validators, temp SQLite/git/workspace seeders.
- `stub_orch.py`: Contract-compliant offline stub used **only** with `--self-test`.
- `fixtures/`: Canonical `schemaVersion: "1.0"` roles, graphs, traces, and mock web fixtures.
- `cases/`:
  - `tier1_features.py` (50 tests across 10 feature areas)
  - `tier2_boundaries.py` (50 boundary & fail-closed tests)
  - `tier3_pairwise.py` (16 cross-feature pairwise tests)
  - `tier4_scenarios.py` (6 real-world workflow scenarios)
