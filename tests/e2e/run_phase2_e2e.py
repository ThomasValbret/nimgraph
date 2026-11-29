#!/usr/bin/env python3
"""Phase 2 opaque-box 4-tier E2E test runner for nimgraph (pure Python 3 stdlib)."""

from __future__ import annotations

import argparse
import importlib
import json
import os
from pathlib import Path
import re
import sys
sys.dont_write_bytecode = True
import time
import traceback

E2E_DIR = Path(__file__).resolve().parent
if str(E2E_DIR) not in sys.path:
    sys.path.insert(0, str(E2E_DIR))

from harness import REPO_ROOT, TargetConfig, TestCase, run_cli

MAX_PY_BYTES = 20480
FORBIDDEN_DOC = "ORIGINAL_" + "REQUEST.md"
LEGACY_E2E_PY = {
    "run_e2e.py",
    "harness.py",
    "stub_orch.py",
    "cases/__init__.py",
    "cases/tier1_features.py",
    "cases/tier2_boundaries.py",
    "cases/tier3_pairwise.py",
    "cases/tier4_scenarios.py",
}


def discover_case_paths() -> list[Path]:
    """Return sorted list of Phase 2 case modules under tests/e2e/cases/."""
    cases_dir = E2E_DIR / "cases"
    if not cases_dir.is_dir():
        return []
    return sorted(cases_dir.glob("phase2_*.py"))


def _matches_clause(case: TestCase, tokens: list[str]) -> bool:
    if not tokens:
        return True
    haystacks = (case.area.upper(), case.test_id.upper())
    for raw_tok in tokens:
        tok = raw_tok.strip().upper()
        if not tok:
            continue
        pat = re.compile(rf"(?<![A-Z0-9]){re.escape(tok)}(?![A-Z0-9])")
        if any(pat.search(h) for h in haystacks):
            return True
    return False


def filter_cases(
    cases: list[TestCase], tier_arg: str, clause_arg: str | None
) -> list[TestCase]:
    """Filter cases by tier and comma-separated clause tokens."""
    selected = cases
    if tier_arg != "all":
        tier_num = int(tier_arg)
        selected = [c for c in selected if c.tier == tier_num]
    if clause_arg:
        tokens = [t.strip() for t in clause_arg.split(",") if t.strip()]
        selected = [c for c in selected if _matches_clause(c, tokens)]
    return selected


def collect_cases(tier_arg: str, clause_arg: str | None = None) -> list[TestCase]:
    """Auto-discover cases/phase2_*.py, load cases, and apply tier/clause filters."""
    all_cases: list[TestCase] = []
    for path in discover_case_paths():
        mod = importlib.import_module(f"cases.{path.stem}")
        loaded = mod.get_cases()
        all_cases.extend(loaded)
    return filter_cases(all_cases, tier_arg=tier_arg, clause_arg=clause_arg)


def _is_executable_file(path: Path) -> bool:
    return path.is_file() and os.access(path, os.X_OK)


def resolve_target(bin_arg: str | None) -> TargetConfig:
    """Resolve compiled orch/nimgraph binary in standard order."""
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
            "Build bin/orch first or pass --bin <path>."
        )

    secondary: tuple[str, ...] | None = None
    alt_nimgraph = (REPO_ROOT / "bin" / "nimgraph").resolve()
    alt_orch = (REPO_ROOT / "bin" / "orch").resolve()
    if primary == alt_orch and _is_executable_file(alt_nimgraph):
        secondary = (str(alt_nimgraph),)
    elif primary == alt_nimgraph and _is_executable_file(alt_orch):
        secondary = (str(alt_orch),)

    return TargetConfig(
        primary_cmd=(str(primary),),
        secondary_cmd=secondary,
        is_self_test=False,
    )


def run_dry_run(bin_arg: str | None, tier_arg: str, clause_arg: str | None) -> int:
    """Verify structural invariants, fixtures, imports, sizes, and binary help."""
    errors: list[str] = []

    for py_path in sorted(E2E_DIR.rglob("*.py")):
        if "__pycache__" in py_path.parts:
            continue
        rel = py_path.relative_to(E2E_DIR).as_posix()
        txt = py_path.read_text(encoding="utf-8")
        if FORBIDDEN_DOC in txt:
            errors.append(f"Forbidden doc string in tests/e2e/{rel}")
        if rel not in LEGACY_E2E_PY:
            size = py_path.stat().st_size
            if size > MAX_PY_BYTES:
                errors.append(
                    f"File tests/e2e/{rel} exceeds {MAX_PY_BYTES} B ({size} B)"
                )

    case_paths = discover_case_paths()
    all_cases: list[TestCase] = []
    seen_ids: dict[str, str] = {}
    for cpath in case_paths:
        mod_name = f"cases.{cpath.stem}"
        try:
            mod = importlib.import_module(mod_name)
        except Exception as exc:
            errors.append(f"Failed importing {mod_name}: {exc}")
            continue
        getter = getattr(mod, "get_cases", None)
        if not callable(getter):
            errors.append(f"{mod_name} missing callable get_cases()")
            continue
        try:
            loaded = list(getter())
        except Exception as exc:
            errors.append(f"{mod_name}.get_cases() raised: {exc}")
            continue
        for case in loaded:
            if not isinstance(case, TestCase):
                errors.append(f"{mod_name} yielded non-TestCase: {case!r}")
                continue
            if case.tier not in (1, 2, 3, 4):
                errors.append(f"{case.test_id} has invalid tier={case.tier!r}")
            if not case.area.strip() or not case.name.strip():
                errors.append(f"{case.test_id} has empty area/name")
            if case.test_id in seen_ids:
                errors.append(
                    f"Duplicate test_id {case.test_id} in {mod_name} and {seen_ids[case.test_id]}"
                )
            else:
                seen_ids[case.test_id] = mod_name
            all_cases.append(case)

    fixtures_dir = E2E_DIR / "fixtures" / "phase2"
    fixture_count = 0
    if fixtures_dir.exists():
        for jp in sorted(fixtures_dir.rglob("*.json")):
            fixture_count += 1
            try:
                raw = jp.read_text(encoding="utf-8")
                if FORBIDDEN_DOC in raw:
                    errors.append(
                        f"Forbidden doc string in {jp.relative_to(E2E_DIR)}"
                    )
                json.loads(raw)
            except Exception as exc:
                errors.append(
                    f"Invalid JSON in {jp.relative_to(E2E_DIR)}: {exc}"
                )

    try:
        cfg = resolve_target(bin_arg)
    except FileNotFoundError as exc:
        sys.stderr.write(f"ERROR: {exc}\n")
        return 2

    help_res = run_cli(cfg.primary_cmd, ["--help"])
    if help_res.timed_out or help_res.returncode != 0:
        errors.append(
            f"Primary binary --help failed (rc={help_res.returncode}, timed_out={help_res.timed_out})"
        )
    if cfg.secondary_cmd is not None:
        sec_res = run_cli(cfg.secondary_cmd, ["--help"])
        if sec_res.timed_out or sec_res.returncode != 0:
            errors.append(
                f"Secondary binary --help failed (rc={sec_res.returncode}, timed_out={sec_res.timed_out})"
            )

    filtered = filter_cases(all_cases, tier_arg=tier_arg, clause_arg=clause_arg)
    if errors:
        for err in errors:
            sys.stderr.write(f"DRY-RUN ERROR: {err}\n")
        return 1

    print(
        f"DRY-RUN OK: {len(case_paths)} case modules, {len(all_cases)} total cases "
        f"({len(filtered)} selected), {fixture_count} Phase 2 JSON fixtures, "
        f"target={' '.join(cfg.primary_cmd)}"
    )
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Phase 2 opaque-box 4-tier E2E test runner for nimgraph"
    )
    parser.add_argument(
        "--bin",
        dest="bin_path",
        default=None,
        help="Path to compiled orch/nimgraph binary",
    )
    parser.add_argument(
        "--tier",
        choices=("1", "2", "3", "4", "all"),
        default="all",
        help="Tier to execute (default: all)",
    )
    parser.add_argument(
        "--clause",
        default=None,
        help="Comma-separated clause/area/test-id filter (e.g. C1,C2 or VER)",
    )
    parser.add_argument(
        "--list",
        action="store_true",
        help="List matching Phase 2 test cases and exit",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate imports, IDs, sizes, fixtures, and binary --help without executing tests",
    )
    parser.add_argument(
        "--json-report",
        default=None,
        help="Write Phase 2 JSON report (schemaVersion 1.1) to path",
    )
    parser.add_argument(
        "-v", "--verbose", action="store_true", help="Verbose per-test output"
    )
    args = parser.parse_args(argv)

    if args.dry_run:
        return run_dry_run(args.bin_path, tier_arg=args.tier, clause_arg=args.clause)

    cases = collect_cases(tier_arg=args.tier, clause_arg=args.clause)

    if args.list:
        for c in cases:
            print(f"{c.test_id}\tT{c.tier}\t{c.area}\t{c.name}")
        print(f"Total: {len(cases)} tests")
        return 0

    try:
        cfg = resolve_target(args.bin_path)
    except FileNotFoundError as exc:
        sys.stderr.write(f"ERROR: {exc}\n")
        return 2

    target_label = " ".join(cfg.primary_cmd)
    print(
        f"Running {len(cases)} Phase 2 E2E tests "
        f"(tier={args.tier}, clause={args.clause or 'all'}, target={target_label})"
    )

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

    print(f"Summary: {passed}/{len(cases)} passed, {failed} failed in {total_s:.3f}s")

    if args.json_report:
        report = {
            "schemaVersion": "1.1",
            "target": list(cfg.primary_cmd),
            "tier": args.tier,
            "clause": args.clause,
            "total": len(cases),
            "passed": passed,
            "failed": failed,
            "durationSec": total_s,
            "tiers": tier_counts,
            "results": results,
        }
        report_path = Path(args.json_report)
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text(
            json.dumps(report, indent=2, sort_keys=True),
            encoding="utf-8",
        )

    return 0 if failed == 0 and len(cases) > 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
