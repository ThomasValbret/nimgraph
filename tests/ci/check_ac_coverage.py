#!/usr/bin/env python3
"""Automated verification that docs/AC_COVERAGE.md maps every AC1.1-AC12.3 from docs/SPEC2.md to existing tests."""
from __future__ import annotations
import re
from pathlib import Path

AC_ID_RE = re.compile(r"\b(AC\d+\.\d+)\b")
SPEC2_DEF_RE = re.compile(r"^- (AC\d+\.\d+)\.\s+", re.M)
ROW_RE = re.compile(r"^\|\s*`(AC\d+\.\d+)`\s*\|(.*)$", re.M)
BACKTICK_RE = re.compile(r"`([^`]+)`")


def extract_spec2_acs(spec2_text: str) -> set[str]:
    """Return the set of all AC<n>.<m> criteria defined in docs/SPEC2.md."""
    defined = set(SPEC2_DEF_RE.findall(spec2_text))
    mentioned = set(AC_ID_RE.findall(spec2_text))
    return defined | mentioned


def check_ac_coverage(root: Path, errs: list[str]) -> None:
    """Enforce docs/AC_COVERAGE.md completeness, existing test paths, and zero 'manquante' status."""
    spec2_path = root / "docs/SPEC2.md"
    cov_path = root / "docs/AC_COVERAGE.md"
    if not cov_path.is_file():
        errs.append("AC-COV: missing docs/AC_COVERAGE.md")
        return
    if not spec2_path.is_file():
        errs.append("AC-COV: missing docs/SPEC2.md")
        return

    spec_acs = extract_spec2_acs(spec2_path.read_text(encoding="utf-8"))
    if not spec_acs:
        errs.append("AC-COV: no AC<n>.<m> found in docs/SPEC2.md")
        return

    cov_text = cov_path.read_text(encoding="utf-8")
    mapped: dict[str, list[str]] = {}
    for m in ROW_RE.finditer(cov_text):
        ac_id, rest = m.group(1), m.group(2)
        if ac_id in mapped:
            errs.append(f"AC-COV: duplicate mapping row for {ac_id} in docs/AC_COVERAGE.md")
            continue
        cells = [c.strip() for c in rest.strip().rstrip("|").split("|")]
        status_cell = cells[-1] if cells else ""
        if "manquante" in status_cell.lower() or "`couverte`" not in status_cell:
            errs.append(f"AC-COV: {ac_id} not marked `couverte` (status='{status_cell}')")
        toks = BACKTICK_RE.findall(rest)
        test_files = [
            t for t in toks
            if t.startswith("tests/") and t.endswith((".nim", ".py")) and "*" not in t
        ]
        if not test_files:
            errs.append(f"AC-COV: {ac_id} has no mapped test file under tests/ in docs/AC_COVERAGE.md")
        for tf in test_files:
            if not (root / tf).is_file():
                errs.append(f"AC-COV: missing mapped test file '{tf}' for {ac_id} in docs/AC_COVERAGE.md")
        mapped[ac_id] = test_files

    for ac_id in sorted(spec_acs - set(mapped.keys()), key=lambda s: [int(x) for x in s[2:].split(".")]):
        errs.append(f"AC-COV: {ac_id} defined in docs/SPEC2.md is missing from docs/AC_COVERAGE.md")
    for ac_id in sorted(set(mapped.keys()) - spec_acs, key=lambda s: [int(x) for x in s[2:].split(".")]):
        errs.append(f"AC-COV: unknown {ac_id} in docs/AC_COVERAGE.md not defined in docs/SPEC2.md")
