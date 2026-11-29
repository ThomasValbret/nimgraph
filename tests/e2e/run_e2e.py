#!/usr/bin/env python3
"""Opaque-box 4-tier E2E test runner for nimgraph (pure Python 3 stdlib)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
sys.dont_write_bytecode = True
import time
import traceback

E2E_DIR = Path(__file__).resolve().parent
if str(E2E_DIR) not in sys.path:
    sys.path.insert(0, str(E2E_DIR))

from cases import tier1_features, tier2_boundaries, tier3_pairwise, tier4_scenarios
from harness import REPO_ROOT, STUB_PATH, TargetConfig, TestCase
import run_phase2_e2e


def collect_cases(tier_arg: str, include_phase2: bool = True, clause_arg: str | None = None) -> list[TestCase]:
    if clause_arg and include_phase2:
        return run_phase2_e2e.collect_cases(tier_arg, clause_arg=clause_arg)
    all_cases = (
        tier1_features.get_cases()
        + tier2_boundaries.get_cases()
        + tier3_pairwise.get_cases()
        + tier4_scenarios.get_cases()
    )
    if tier_arg == "all":
        selected = all_cases
    else:
        tier_num = int(tier_arg)
        selected = [c for c in all_cases if c.tier == tier_num]
    if include_phase2:
        selected.extend(run_phase2_e2e.collect_cases(tier_arg, clause_arg=clause_arg))
    return selected


def _is_executable_file(path: Path) -> bool:
    return path.is_file() and os.access(path, os.X_OK)


def resolve_target(bin_arg: str | None, self_test: bool) -> TargetConfig:
    if self_test:
        if not STUB_PATH.is_file():
            raise RuntimeError(f"Self-test stub missing: {STUB_PATH}")
        cmd = (sys.executable, str(STUB_PATH))
        return TargetConfig(primary_cmd=cmd, secondary_cmd=cmd, is_self_test=True)

    candidates: list[Path] = []
    if bin_arg:
        candidates.append(Path(bin_arg))
    elif os.environ.get("NIMGRAPH_BIN"):
        candidates.append(Path(os.environ["NIMGRAPH_BIN"]))
    else:
        candidates.append(REPO_ROOT / "bin" / "orch")
        candidates.append(REPO_ROOT / "bin" / "nimgraph")

    primary: Path | None = None
    for cand in candidates:
        if _is_executable_file(cand):
            primary = cand.resolve()
            break

    if primary is None:
        checked = ", ".join(str(c) for c in candidates)
        raise FileNotFoundError(
            f"No compiled nimgraph/orch binary found (checked: {checked}). "
            "Build bin/orch first or pass --bin <path> / --self-test."
        )

    secondary: tuple[str, ...] | None = None
    alt_nimgraph = (REPO_ROOT / "bin" / "nimgraph").resolve()
    alt_orch = (REPO_ROOT / "bin" / "orch").resolve()
    if primary == alt_orch and _is_executable_file(alt_nimgraph):
        secondary = (str(alt_nimgraph),)
    elif primary == alt_nimgraph and _is_executable_file(alt_orch):
        secondary = (str(alt_orch),)

    return TargetConfig(primary_cmd=(str(primary),), secondary_cmd=secondary, is_self_test=False)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="nimgraph opaque-box 4-tier E2E test runner")
    parser.add_argument("--bin", dest="bin_path", default=None, help="Path to compiled orch/nimgraph binary")
    parser.add_argument("--tier", choices=("1", "2", "3", "4", "all"), default="all", help="Tier to execute")
    parser.add_argument("--clause", default=None, help="Optional Phase 2 clause filter")
    parser.add_argument("--self-test", action="store_true", help="Run against tests/e2e/stub_orch.py")
    parser.add_argument("--list", action="store_true", help="List all test cases and exit")
    parser.add_argument("--json-report", default=None, help="Write JSON report to path")
    parser.add_argument("-v", "--verbose", action="store_true", help="Verbose per-test output")
    args = parser.parse_args(argv)

    cases = collect_cases(args.tier, include_phase2=not args.self_test, clause_arg=args.clause)

    if args.list:
        for c in cases:
            print(f"{c.test_id}\tT{c.tier}\t{c.area}\t{c.name}")
        print(f"Total: {len(cases)} tests")
        return 0

    try:
        cfg = resolve_target(args.bin_path, self_test=args.self_test)
    except (FileNotFoundError, RuntimeError) as exc:
        sys.stderr.write(f"ERROR: {exc}\n")
        return 2

    mode_label = "SELF-TEST (stub_orch.py)" if cfg.is_self_test else " ".join(cfg.primary_cmd)
    print(f"Running {len(cases)} E2E tests (tier={args.tier}, target={mode_label})")

    results: list[dict] = []
    passed = 0
    failed = 0
    t_start = time.monotonic()

    for case in cases:
        case_t0 = time.monotonic()
        err_msg = ""
        ok = False
        try:
            case.fn(cfg)
            ok = True
            passed += 1
        except Exception as exc:
            failed += 1
            err_msg = f"{type(exc).__name__}: {exc}\n{traceback.format_exc()}"
        dt_ms = round((time.monotonic() - case_t0) * 1000.0, 2)

        results.append(
            {
                "id": case.test_id,
                "tier": case.tier,
                "area": case.area,
                "name": case.name,
                "status": "PASS" if ok else "FAIL",
                "durationMs": dt_ms,
                "error": err_msg if not ok else "",
            }
        )

        if args.verbose or not ok:
            tag = "PASS" if ok else "FAIL"
            print(f"  [{tag}] {case.test_id} ({case.area}): {case.name} ({dt_ms:.1f} ms)")
            if not ok:
                print(err_msg.rstrip())

    total_s = round(time.monotonic() - t_start, 3)
    tier_counts = {}
    for t in (1, 2, 3, 4):
        sub = [r for r in results if r["tier"] == t]
        if sub:
            tier_counts[f"tier{t}"] = {
                "total": len(sub),
                "passed": sum(1 for r in sub if r["status"] == "PASS"),
                "failed": sum(1 for r in sub if r["status"] == "FAIL"),
            }

    print(
        f"Summary: {passed}/{len(cases)} passed, {failed} failed in {total_s:.3f}s"
    )

    if args.json_report:
        report = {
            "schemaVersion": "1.0",
            "selfTest": cfg.is_self_test,
            "target": list(cfg.primary_cmd),
            "tier": args.tier,
            "total": len(cases),
            "passed": passed,
            "failed": failed,
            "durationSec": total_s,
            "tiers": tier_counts,
            "results": results,
        }
        Path(args.json_report).write_text(
            json.dumps(report, indent=2, sort_keys=True),
            encoding="utf-8",
        )

    return 0 if failed == 0 and len(cases) > 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
