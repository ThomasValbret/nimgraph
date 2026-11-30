#!/usr/bin/env python3
"""Offline static verification of AGENTS.md blocking rules, AC3.2 doc refs, R37 secrets, and C11.3 sizes."""
from __future__ import annotations
import argparse, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
from check_ac_coverage import check_ac_coverage

FORBIDDEN_ORIGIN = "ORIGINAL_" + "REQUEST.md"
FORBIDDEN_PLAN = "PLAN." + "md"
FORBIDDEN_ARCH = "ARCHITECTURE." + "md"

FORBIDDEN_EFFECTS = {
    "os", "osproc", "times", "monotimes", "random", "httpclient", "httpcore",
    "net", "nativesockets", "asyncdispatch", "asynchttpserver", "threadpool",
    "db_sqlite", "posix", "envvars",
}

MAX_NEW_BYTES = 20480
LEGACY_OVERSIZED = {
    "src/motifs/motifs.nim",
    "src/tools/web_tools.nim", "src/tools/doc_tools.nim", "src/tools/sql_tools.nim",
    "src/tools/dev_tools.nim", "src/llm/openai_compat.nim", "src/llm/gemini.nim",
    "src/llm/replay.nim",
}
# BR-2 : seuls state et la famille runtime (C11.1, décomposition de runtime.nim) importent delta.
BR2_DELTA_IMPORTERS = {
    "src/core/state.nim", "src/core/runtime.nim", "src/core/runtime_types.nim", "src/core/replay.nim",
    "src/core/run_state.nim", "src/core/run_stage_commit.nim",
}
LEGACY_PY = {
    "tests/e2e/harness.py", "tests/e2e/stub_orch.py",
    "tests/e2e/cases/tier1_features.py", "tests/e2e/cases/tier2_boundaries.py",
}
STRICT_MAX_FILES = {
    "src/cli/runner.nim", "src/roles/factories.nim",
    "tests/e2e/run_e2e.py", "tests/e2e/phase2_helpers.py", "tests/e2e/run_phase2_e2e.py",
}
PLANNED_OR_EXT = {
    "src/core/payload.nim", "core/payload.nim", "core/accounting.nim",
    "core/condition.nim", "core/builder.nim", "core/execution.nim",
    # SI-20 historical snapshot paths for legacy suites split under C11.3/C11.4:
    "tests/test_roles.nim", "tests/test_llm.nim", "tests/test_tier5_hardening.nim",
}


def strip_nim(text: str) -> str:
    """Strip Nim comments and string/char literals while preserving line breaks."""
    out: list[str] = []
    i, n = 0, len(text)
    while i < n:
        ch = text[i]
        if text.startswith("#[", i):
            d, i = 1, i + 2
            out.append("  ")
            while i < n and d > 0:
                if text.startswith("#[", i):
                    d += 1; i += 2; out.append("  ")
                elif text.startswith("]#", i):
                    d -= 1; i += 2; out.append("  ")
                else:
                    out.append("\n" if text[i] == "\n" else " "); i += 1
        elif ch == "#":
            while i < n and text[i] != "\n":
                i += 1
        elif text.startswith('"""', i):
            i += 3; out.append('""')
            while i < n and not text.startswith('"""', i):
                out.append("\n" if text[i] == "\n" else " "); i += 1
            if i < n:
                i += 3
        elif ch in ('"', "'"):
            q = ch; i += 1; out.append(q * 2)
            while i < n:
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                elif text[i] == q:
                    i += 1; break
                else:
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
        else:
            out.append(ch); i += 1
    return "".join(out)


def parse_imports(raw: str) -> list[str]:
    lines = strip_nim(raw).splitlines()
    mods: list[str] = []
    i = 0
    while i < len(lines):
        m = re.match(r"^(import|from|include)\s+(.*)$", lines[i].strip())
        if not m:
            i += 1; continue
        kw, buf = m.group(1), m.group(2)
        if kw == "from":
            toks = buf.split()
            if toks:
                mods.append(toks[0])
            i += 1; continue
        while buf.rstrip().endswith((",", "[")) or buf.count("[") > buf.count("]"):
            i += 1
            if i >= len(lines):
                break
            buf += " " + lines[i].strip()
        for grp in re.finditer(r"([A-Za-z0-9_./]+)\s*\[([^\]]+)\]", buf):
            pfx = grp.group(1).rstrip("/")
            for it in grp.group(2).split(","):
                it = re.split(r"\s+as\s+", it.strip())[0].strip()
                if it:
                    mods.append(f"{pfx}/{it}")
        rem = re.sub(r"[A-Za-z0-9_./]+\s*\[[^\]]+\]", "", buf)
        for it in rem.split(","):
            it = re.split(r"\s+as\s+", it.strip())[0].strip()
            if it and it != "except":
                mods.append(it.split()[0])
        i += 1
    return mods


def nim_files(root: Path, sub: str) -> list[Path]:
    b = root / sub
    return sorted(p for p in b.rglob("*.nim") if p.is_file()) if b.exists() else []


def check_br1(root: Path, errs: list[str]) -> None:
    for p in nim_files(root, "src"):
        code = strip_nim(p.read_text(encoding="utf-8"))
        if re.search(r"\bobject\s+of\b|\bof\s+(RootObj|CatchableError|Exception|Defect)\b", code):
            errs.append(f"BR-1: inheritance in {p.relative_to(root)}")


def check_br2(root: Path, errs: list[str]) -> None:
    dp = root / "src/core/delta.nim"
    if not dp.exists():
        errs.append("BR-2: missing src/core/delta.nim"); return
    m = re.search(r"State\*\s*=\s*object\n((?:\s+.*\n)+)", dp.read_text(encoding="utf-8"))
    if not m or any(f"{f}*" in m.group(1) for f in ("declared", "slots", "version")):
        errs.append("BR-2: State* fields in delta.nim must be private")
    for p in nim_files(root, "src"):
        rel = p.relative_to(root).as_posix()
        if rel == "src/core/delta.nim":
            continue
        raw = p.read_text(encoding="utf-8")
        if rel not in BR2_DELTA_IMPORTERS:
            for mod in parse_imports(raw):
                if mod.split("/")[-1] == "delta":
                    errs.append(f"BR-2: disallowed delta import in {rel}")
        code = strip_nim(raw)
        if re.search(r"\.slots\s*\[[^\]]+\]\s*=|\.(slots|declared)\s*=|\b(st|state)\.version\s*=", code):
            errs.append(f"BR-2: direct State mutation in {rel}")


def check_br3(root: Path, errs: list[str]) -> None:
    for rel in ("src/core/run_stage_outcomes.nim", "src/core/validate.nim", "src/channels/channels.nim"):
        p = root / rel
        if not p.exists() or "mkInfo" not in p.read_text(encoding="utf-8"):
            errs.append(f"BR-3: missing mkInfo guard in {rel}")
    for p in nim_files(root, "src/roles"):
        for mod in parse_imports(p.read_text(encoding="utf-8")):
            if "channels" in mod.split("/"):
                errs.append(f"BR-3: role imports channels in {p.relative_to(root)}")


def check_br4(root: Path, errs: list[str]) -> None:
    tp = root / "src/core/types_enums.nim"
    if not tp.exists() or "CurrentSchemaVersion*" not in tp.read_text(encoding="utf-8"):
        errs.append("BR-4: CurrentSchemaVersion* missing in src/core/types_enums.nim")
    facade = root / "src/core/types.nim"
    ftxt = facade.read_text(encoding="utf-8") if facade.exists() else ""
    if "types_enums" not in ftxt or "types_codec" not in ftxt:
        errs.append("BR-4: src/core/types.nim facade must re-export types_enums and types_codec")
    req = {
        "src/core/graph.nim": "checkSchemaVersion",
        "src/core/trace.nim": "checkSchemaVersion",
        "src/core/checkpoint.nim": "checkSchemaVersion",
        "src/core/state.nim": "checkSchemaVersion",
        "src/core/types_codec.nim": "checkSchemaVersion",
        "src/roles/loader.nim": "checkSchemaVersion",
        "src/store/store.nim": "validateSchemaVersion",
        "src/llm/types.nim": "checkLlmSchemaVersion",
    }
    for rel, fn in req.items():
        p = root / rel
        if not p.exists() or fn not in p.read_text(encoding="utf-8"):
            errs.append(f"BR-4: missing {fn} in {rel}")


def check_br5(root: Path, errs: list[str]) -> None:
    for p in nim_files(root, "src"):
        code = strip_nim(p.read_text(encoding="utf-8"))
        if re.search(r"^\s*except(?:\s+error)?\s*:", code, re.M):
            errs.append(f"BR-5: blind except in {p.relative_to(root)}")


def check_br6_br10(root: Path, errs: list[str]) -> None:
    for sub in ("src/core", "src/channels", "src/roles", "src/motifs"):
        for p in nim_files(root, sub):
            rel = p.relative_to(root).as_posix()
            for mod in parse_imports(p.read_text(encoding="utf-8")):
                if mod.split("/")[-1] in FORBIDDEN_EFFECTS:
                    errs.append(f"BR-6: forbidden import '{mod}' in {rel}")
                if sub == "src/core" and not (mod.startswith("std/") or mod.startswith("./")):
                    errs.append(f"BR-10: core non-std/local import '{mod}' in {rel}")
    for sub in ("src/llm", "src/tools", "src/store"):
        for p in nim_files(root, sub):
            rel = p.relative_to(root).as_posix()
            for mod in parse_imports(p.read_text(encoding="utf-8")):
                if any(s in mod.split("/") for s in ("core", "channels", "roles", "motifs", "cli")):
                    errs.append(f"BR-10: {sub} imports '{mod}' in {rel}")


def check_br7(root: Path, errs: list[str]) -> None:
    tp = root / "src/core/types_enums.nim"
    if not tp.exists():
        errs.append("BR-7: missing types_enums.nim"); return
    facade = root / "src/core/types.nim"
    if not facade.exists() or "types_enums" not in facade.read_text(encoding="utf-8"):
        errs.append("BR-7: src/core/types.nim facade missing types_enums export")
    txt = tp.read_text(encoding="utf-8")
    mv = re.search(r'CurrentSchemaVersion\*\s*=\s*"([^"]+)"', txt)
    ver = mv.group(1) if mv else ""
    if ver not in ("1.0", "1.1"):
        errs.append(f"BR-7: bad CurrentSchemaVersion '{ver}'")

    def cases(nm: str) -> list[str]:
        m = re.search(rf"{nm}\*\s*=\s*enum\n((?:\s+[A-Za-z0-9_]+\s*=.*\n)+)", txt)
        return re.findall(r"^\s+([A-Za-z0-9_]+)\s*=", m.group(1), re.M) if m else []

    if cases("MessageKind") != ["mkControl", "mkData", "mkInfo", "mkError"]:
        errs.append("BR-7: MessageKind changed")
    if cases("ChannelSemantics") != ["csDirect", "csBroadcast", "csQueue", "csLatest", "csBarrier"]:
        errs.append("BR-7: ChannelSemantics changed")
    nc, ek = cases("NodeCategory"), cases("ErrorKind")
    bnc = ["ncStart", "ncEnd", "ncLlm", "ncTool", "ncRouter", "ncMerge", "ncSubgraph"]
    bek = ["ekValidation", "ekVersion", "ekContract", "ekChannel", "ekNode", "ekBudget", "ekTimeout", "ekUnknown"]
    if ver == "1.0":
        if nc != bnc or ek != bek:
            errs.append(f"BR-7: 1.0 enum mismatch nc={nc} ek={ek}")
    else:
        if nc not in (bnc, bnc + ["ncHuman"]) or ek not in (bek, bek + ["ekStale"]):
            errs.append(f"BR-7: 1.1 enum mismatch nc={nc} ek={ek}")


def check_br8(root: Path, errs: list[str]) -> None:
    jsons = sorted((root / "roles").glob("*.json")) if (root / "roles").exists() else []
    if not jsons:
        errs.append("BR-8: no roles/*.json")
    for jp in jsons:
        try:
            if "schemaVersion" not in json.loads(jp.read_text(encoding="utf-8")):
                errs.append(f"BR-8: missing schemaVersion in {jp.relative_to(root)}")
        except Exception as exc:
            errs.append(f"BR-8: bad JSON {jp.relative_to(root)}: {exc}")
    for sub in ("src/core", "src/channels", "src/llm", "src/tools", "src/store"):
        for p in nim_files(root, sub):
            if "RoleSpec(" in strip_nim(p.read_text(encoding="utf-8")):
                errs.append(f"BR-8: RoleSpec( in {p.relative_to(root)}")


def check_br9(root: Path, errs: list[str]) -> None:
    for p in nim_files(root, "src"):
        rel = p.relative_to(root).as_posix()
        txt = p.read_text(encoding="utf-8")
        for m in re.finditer(r"proc\s+[A-Za-z0-9_]*ToJson\*?\([^)]*\)\s*:\s*JsonNode\s*=\n((?:  .*\n|\n)+)", txt):
            body = m.group(1)
            if "HashSet" in body:
                errs.append(f"BR-9: HashSet in ToJson {rel}")
            if ".keys" in body and "sort(" not in body and "canonicalJson(" not in body:
                errs.append(f"BR-9: unsorted .keys in ToJson {rel}")


def check_docs_and_secrets(root: Path, errs: list[str]) -> None:
    if not (root / "LICENSE").exists():
        errs.append("C3.2: missing LICENSE")
    if (root / ".git").exists():
        res = subprocess.run(["git", "-C", str(root), "ls-files"], capture_output=True, text=True, check=False)
        if res.returncode == 0:
            for rel in res.stdout.splitlines():
                nm = Path(rel).name
                if nm == ".keys" or nm.endswith(".keys") or nm == ".env" or nm.startswith(".env.") or nm.endswith(".env") or nm.startswith(("id_rsa", "id_ed25519")):
                    errs.append(f"R37: tracked secret {rel}")
    for sub in ("src", "tests", "docs"):
        base = root / sub
        if not base.exists():
            continue
        for p in sorted(base.rglob("*")):
            if p.is_file() and p.suffix in (".md", ".nim", ".py"):
                rel = p.relative_to(root).as_posix()
                if rel in ("docs/SPEC2.md", "tests/ci/check_rules.py"):
                    continue
                if FORBIDDEN_ORIGIN in p.read_text(encoding="utf-8"):
                    errs.append(f"C3.1: forbidden {FORBIDDEN_ORIGIN} in {rel}")
    ag = root / "AGENTS.md"
    if ag.exists() and FORBIDDEN_ORIGIN in ag.read_text(encoding="utf-8").split("<!-- Phase 2 normative addition", 1)[0]:
        errs.append(f"C3.1: forbidden {FORBIDDEN_ORIGIN} in AGENTS.md part 1")
    for doc_rel in ("AGENTS.md", "README.md", "docs/SPEC.md", "docs/SPEC2.md", "docs/SPEC-ISSUES.md", "docs/AC_COVERAGE.md", "docs/INTEROP.md"):
        dp = root / doc_rel
        if not dp.exists():
            errs.append(f"AC3.2: missing {doc_rel}"); continue
        dtxt = dp.read_text(encoding="utf-8")
        if FORBIDDEN_PLAN in dtxt or FORBIDDEN_ARCH in dtxt:
            errs.append(f"AC3.2: forbidden gitignored doc ref in {doc_rel}")
        scan = dtxt.split("<!-- Phase 2 normative addition", 1)[0] if doc_rel == "AGENTS.md" else dtxt
        for tok in re.findall(r"`([A-Za-z0-9_./-]+\.(?:md|nim|py|json|nimble)|LICENSE)`", scan):
            if "*" in tok or tok in PLANNED_OR_EXT:
                continue
            if "/" not in tok:
                if tok in ("LICENSE", "AGENTS.md", "README.md", "nimgraph.nimble") and not (root / tok).exists():
                    errs.append(f"AC3.2: missing '{tok}' cited in {doc_rel}")
            elif tok.startswith(("src/", "docs/", "tests/", "examples/", "roles/")) and not (root / tok).exists():
                errs.append(f"AC3.2: broken path '{tok}' in {doc_rel}")


def check_sizes(root: Path, errs: list[str]) -> None:
    for sub in ("src", "tests"):
        base = root / sub
        if not base.exists():
            continue
        for p in sorted(base.rglob("*")):
            if p.is_file() and p.suffix in (".nim", ".py"):
                rel = p.relative_to(root).as_posix()
                if rel in LEGACY_PY:
                    continue
                sz = p.stat().st_size
                if sz <= MAX_NEW_BYTES:
                    continue
                if rel in STRICT_MAX_FILES or rel.startswith(("tests/test_cli", "tests/test_factory_", "tests/e2e/cases/phase2_")):
                    errs.append(f"C11.3: split/new file {rel} exceeds {MAX_NEW_BYTES} B ({sz} B)")
                else:
                    head = "\n".join(p.read_text(encoding="utf-8").splitlines()[:10])
                    if "C11.3" not in head and "justification" not in head.lower():
                        label = "legacy file" if rel in LEGACY_OVERSIZED else "oversized new file"
                        errs.append(f"C11.3: {label} {rel} ({sz} B)")


def run_all(root: Path) -> list[str]:
    errs: list[str] = []
    for fn in (check_br1, check_br2, check_br3, check_br4, check_br5, check_br6_br10, check_br7, check_br8, check_br9, check_docs_and_secrets, check_ac_coverage, check_sizes):
        fn(root, errs)
    return errs


def copy_subset(src: Path, dst: Path) -> None:
    dst.mkdir(parents=True, exist_ok=True)
    for item in ("AGENTS.md", "README.md", "LICENSE", "nimgraph.nimble"):
        if (src / item).exists():
            shutil.copy2(src / item, dst / item)
    for sub in ("src", "docs", "roles", "tests", "examples"):
        sp = src / sub
        if sp.exists():
            shutil.copytree(sp, dst / sub, ignore=shutil.ignore_patterns("*.keys", ".keys", ".env*", "nimcache", "__pycache__"))


def run_self_test(repo_root: Path) -> int:
    with tempfile.TemporaryDirectory(prefix="nimgraph_ci_selftest_") as tmp:
        base = Path(tmp) / "clean"
        copy_subset(repo_root, base)
        base_errs = run_all(base)
        if base_errs:
            print("SELF-TEST FAILED: clean baseline errors:", base_errs, file=sys.stderr)
            return 1
        cov_orig = (base / "docs/AC_COVERAGE.md").read_text(encoding="utf-8")
        cov_no_ac123 = "\n".join(ln for ln in cov_orig.splitlines() if not ln.startswith("| `AC12.3` |")) + "\n"
        cov_bad_path = cov_orig.replace("`tests/test_payload_motifs.nim`", "`tests/test_nonexistent_ac_gap.nim`", 1)
        cov_manquante = cov_orig.replace("| `couverte` |", "| `manquante` |", 1)
        mutations = [
            ("BR-1 inheritance", "src/core/bad_inh.nim", "type Bad* = object of RootObj\n"),
            ("BR-5 blind catch", "src/core/bad_catch.nim", "proc f() =\n  try:\n    discard\n  except error:\n    discard\n"),
            ("BR-6/BR-10 forbidden import", "src/core/bad_os.nim", "import std/os\nproc f() = discard\n"),
            ("BR-10 store->core", "src/store/bad_dep.nim", "import ../core/types\nproc f() = discard\n"),
            ("AC3.2 broken doc ref", "docs/SPEC.md", "\nSee `docs/MISSING_DOC.md`.\n"),
            ("C11.3 oversized file", "src/core/bad_big.nim", "let x = 1\n" * 2600),
            ("AC-COV missing AC", "docs/AC_COVERAGE.md", cov_no_ac123),
            ("AC-COV nonexistent test path", "docs/AC_COVERAGE.md", cov_bad_path),
            ("AC-COV status manquante", "docs/AC_COVERAGE.md", cov_manquante),
        ]
        for idx, (label, rel, content) in enumerate(mutations):
            cdir = Path(tmp) / f"case_{idx}"
            copy_subset(base, cdir)
            tgt = cdir / rel
            tgt.write_text((tgt.read_text(encoding="utf-8") + content) if label.startswith("AC3.2") else content, encoding="utf-8")
            if not run_all(cdir):
                print(f"SELF-TEST FAILED: '{label}' passed unexpectedly!", file=sys.stderr)
                return 1
    print("SELF-TEST OK: clean baseline passed and all 9 blocking-rule mutations failed closed.")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=".")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    root = Path(args.root).resolve()
    if args.self_test:
        return run_self_test(root)
    errs = run_all(root)
    if errs:
        for e in errs:
            print(f"ERROR: {e}", file=sys.stderr)
        return 1
    print("CHECK_RULES OK: BR-1..10, R37, AC3.2, and C11.3 passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
