"""Phase 2 E2E tests for C3 (CI/Repo Hygiene) and C11 (Module Split)."""
from __future__ import annotations
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path
from harness import REPO_ROOT, TargetConfig, TestCase, make_temp_workspace, sanitized_env
from phase2_helpers import (
    assert_cli_ok, assert_usage_err, load_phase2_fixture, run_orch, run_repo_cmd, run_secondary, write_phase2_graph,
)

MAX_B = 20480
FORBID_ORIGIN, FORBID_PLAN = "ORIGINAL_" + "REQUEST.md", "PLAN." + "md"
ROLES_DIR, SEQ_GRAPH = str(REPO_ROOT / "roles"), str(REPO_ROOT / "examples/spec/01_sequential.json")
SEC_NAMES, SEC_PFX, SEC_SFX = {".keys", ".env"}, (".env.", "id_rsa", "id_ed25519"), (".keys", ".env")


def _cfg() -> dict:
    return load_phase2_fixture("c3_c11_hygiene", "checks_config.json")


def _copy_repo(dst: Path, with_ex: bool = False) -> Path:
    dst.mkdir(parents=True, exist_ok=True)
    # CHANGELOG.md is linked from README.md; omitting it fails doc_check in test_cli_control (T1/D7/I1, T1-P2-C11-02).
    for nm in ("AGENTS.md", "README.md", "CHANGELOG.md", "LICENSE", "nimgraph.nimble", "config.nims"):
        if (REPO_ROOT / nm).is_file():
            shutil.copy2(REPO_ROOT / nm, dst / nm)
    ign = shutil.ignore_patterns("*.keys", ".keys", ".env*", "nimcache", "__pycache__", "test_*", "!test_*.nim", "live_gemini_smoke", "e2e")
    for sub in ["src", "docs", "roles", "tests"] + (["examples"] if with_ex else []):
        if (REPO_ROOT / sub).exists():
            shutil.copytree(REPO_ROOT / sub, dst / sub, ignore=ign)
    if (REPO_ROOT / "tests/ci").exists() and not (dst / "tests/ci").exists():
        shutil.copytree(REPO_ROOT / "tests/ci", dst / "tests/ci")
    for nf in sorted((REPO_ROOT / "tests").glob("test_*.nim")):
        shutil.copy2(nf, dst / "tests" / nf.name)
    if with_ex and (REPO_ROOT / "tests/e2e/fixtures").exists():
        shutil.copytree(REPO_ROOT / "tests/e2e/fixtures", dst / "tests/e2e/fixtures")
    return dst


def _exec(args: list[str], cwd: Path, timeout: float = 120.0) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, cwd=str(cwd), env=sanitized_env(include_web_fixtures=False), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)


def _rule_fail(root: Path, tag: str) -> str:
    res = _exec([sys.executable, str(REPO_ROOT / "tests/ci/check_rules.py"), "--root", str(root)], root, 60.0)
    assert res.returncode != 0 and tag in res.stderr, f"Expected {tag} (rc={res.returncode}): {res.stderr}"
    return res.stderr


def _audit_cli(cli_dir: Path) -> list[str]:
    errs, calls_core = [], False
    nims = sorted(cli_dir.rglob("*.nim"))
    assert nims, f"No .nim in {cli_dir}"
    for p in nims:
        txt = re.sub(r"#\[.*?\]#", "", re.sub(r'""".*?"""', '""', p.read_text(encoding="utf-8"), flags=re.S), flags=re.S)
        code = re.sub(r"#[^\n]*", "", re.sub(r'"(?:\\.|[^"\\])*"', '""', txt))
        rel = p.relative_to(cli_dir).as_posix()
        if re.search(r"\bproc\s+(runGraph|applyDeltas?|stepSuperstep|deliverEnvelopes)\*?\s*\(", code):
            errs.append(f"{rel}: dup proc")
        if re.search(r"(?:from|import)\s+[^\n]*\bcore/delta\b|\bfrom\s+\.\./core\s+import\s+[^\n]*\bdelta\b", code):
            errs.append(f"{rel}: core/delta import")
        if re.search(r"\bwhile\b[^\n]*\bmaxSteps\b", code):
            errs.append(f"{rel}: maxSteps loop")
        calls_core = calls_core or ("runGraph(" in code)
    return errs if calls_core else errs + ["missing runGraph("]


def t1_c3_01(cfg: TargetConfig) -> None:
    lic = (REPO_ROOT / "LICENSE").read_text(encoding="utf-8")
    assert "MIT License" in lic and "Permission is hereby granted" in lic
    assert 'license       = "MIT"' in (REPO_ROOT / "nimgraph.nimble").read_text(encoding="utf-8")
    for rel in ("AGENTS.md", "docs/SPEC.md", "docs/SPEC2.md", "docs/SPEC-ISSUES.md"):
        assert (REPO_ROOT / rel).is_file() and (REPO_ROOT / rel).stat().st_size > 100, rel
    ag = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")
    assert "Règles bloquantes" in ag and "SPEC 2 — Phase 2" in ag
    si5 = [ln for ln in (REPO_ROOT / "docs/SPEC-ISSUES.md").read_text(encoding="utf-8").splitlines() if ln.startswith("SI-5")]
    assert si5 and "RATIFI" in si5[0].upper(), si5
    assert_cli_ok(run_repo_cmd([sys.executable, "tests/ci/check_rules.py"]), "check_rules.py")


def t1_c3_02(cfg: TargetConfig) -> None:
    txt = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    for tok in _cfg()["ci_tokens"]:
        assert tok in txt, tok
    assert "--mode gemini" not in txt and ".keys" not in txt


def t1_c3_03(cfg: TargetConfig) -> None:
    assert "SELF-TEST OK" in assert_cli_ok(run_repo_cmd([sys.executable, "tests/ci/check_rules.py", "--self-test"], timeout=60.0)).stdout


def t1_c3_04(cfg: TargetConfig) -> None:
    with tempfile.TemporaryDirectory(prefix="ng_b_") as tmp:
        tp = Path(tmp)
        cp = _copy_repo(tp / "repo")
        br = _exec(["nimble", "build", "-y", "--offline"], cp, 180.0)
        assert br.returncode == 0 and "Warning:" not in br.stdout + br.stderr, br.stdout + br.stderr
        assert (cp / "bin/orch").is_file() and (cp / "bin/nimgraph").is_file()
        for m in ("on", "off"):
            cr = _exec(["nim", "c", "-f", "-r", f"--threads:{m}", "--path:src/core", f"--nimcache:{tp / f'nc_{m}'}", f"-o:{tp / f'c_{m}'}", "tests/test_core_standalone.nim"], REPO_ROOT, 90.0)
            assert cr.returncode == 0 and "Warning:" not in cr.stdout + cr.stderr, cr.stdout + cr.stderr


def t1_c3_05(cfg: TargetConfig) -> None:
    graphs = sorted((REPO_ROOT / "examples").glob("*.json")) + sorted((REPO_ROOT / "examples/spec").glob("*.json"))
    traces = sorted((REPO_ROOT / "examples/spec/results/traces").glob("*.json"))
    # SI-36 : examples/live_debate_demo.json s'ajoute aux 11 graphes historiques.
    assert len(graphs) == 12 and len(traces) == 9
    with make_temp_workspace() as ws:
        for gp in graphs:
            assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", ROLES_DIR], cwd=ws), gp.name)
        for tp in traces:
            assert_cli_ok(run_orch(cfg, ["replay", str(tp), "--no-color", "--json"], cwd=ws), tp.name)
        t1, t2 = Path(ws) / "t1.json", Path(ws) / "t2.json"
        r1 = assert_cli_ok(run_orch(cfg, ["run", SEQ_GRAPH, "--roles", ROLES_DIR, "--mode", "mock", "--no-color", "--trace", str(t1)], cwd=ws))
        r2 = assert_cli_ok(run_orch(cfg, ["run", SEQ_GRAPH, "--roles", ROLES_DIR, "--mode", "mock", "--no-color", "--trace", str(t2)], cwd=ws))
        assert t1.read_bytes() == t2.read_bytes() and r1.stdout == r2.stdout
        assert assert_cli_ok(run_orch(cfg, ["replay", str(t1), "--no-color"], cwd=ws)).stdout == r1.stdout


def t2_c3_01(cfg: TargetConfig) -> None:
    with tempfile.TemporaryDirectory(prefix="ng_br1_") as tmp:
        cp = _copy_repo(Path(tmp) / "r")
        (cp / "src/core/bad_inh.nim").write_text("type BadObj* = object of RootObj\n", encoding="utf-8")
        _rule_fail(cp, "BR-1")


def t2_c3_02(cfg: TargetConfig) -> None:
    with tempfile.TemporaryDirectory(prefix="ng_br6_") as tmp:
        cp = _copy_repo(Path(tmp) / "r")
        (cp / "src/core/bad_eff.nim").write_text("import std/[os, times, random]\nproc bad*() = discard\n", encoding="utf-8")
        err = _rule_fail(cp, "BR-6")
        assert all(m in err for m in ("std/os", "std/times", "std/random")), err


def t2_c3_03(cfg: TargetConfig) -> None:
    with tempfile.TemporaryDirectory(prefix="ng_doc_") as tmp:
        for i, (tok, tag) in enumerate(((FORBID_ORIGIN, "C3.1"), (FORBID_PLAN, "AC3.2"))):
            cp = _copy_repo(Path(tmp) / f"r{i}")
            sp = cp / "docs/SPEC.md"
            sp.write_text(sp.read_text(encoding="utf-8") + f"\nRef: `{tok}`\n", encoding="utf-8")
            _rule_fail(cp, tag)


def t2_c3_04(cfg: TargetConfig) -> None:
    for rel in assert_cli_ok(run_repo_cmd(["git", "ls-files"])).stdout.splitlines():
        nm = Path(rel).name
        assert nm not in SEC_NAMES and not nm.startswith(SEC_PFX) and not nm.endswith(SEC_SFX), rel
    sec, graph = "SECRET_C3_KEYS_998877", load_phase2_fixture("c3_c11_hygiene", "keys_probe_graph.json")
    with make_temp_workspace() as ws:
        wp = Path(ws)
        kf = wp / "custom.keys"
        kf.write_text(f"geminikey: {sec}\nopenaikey: {sec}_OAI\n", encoding="utf-8")
        gp, tp = write_phase2_graph(wp, "g.json", graph), wp / "t.json"
        rr = assert_cli_ok(run_orch(cfg, ["run", str(gp), "--roles", ROLES_DIR, "--mode", "mock", "--keys", str(kf), "--prompt", f"leak {sec}", "--no-color", "--trace", str(tp)], cwd=wp))
        tr = tp.read_text(encoding="utf-8")
        assert all(sec not in b for b in (rr.stdout, rr.stderr, tr))
        assert "[REDACTED]" in rr.stdout or "[REDACTED]" in tr
    with tempfile.TemporaryDirectory(prefix="ng_r37_") as tmp:
        cp = _copy_repo(Path(tmp) / "r")
        _exec(["git", "init"], cp)
        (cp / ".keys").write_text("geminikey: DUMMY\n", encoding="utf-8")
        _exec(["git", "add", ".keys"], cp)
        _rule_fail(cp, "R37")


def t2_c3_05(cfg: TargetConfig) -> None:
    assert 'grep -E "Warning:"' in (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    with tempfile.TemporaryDirectory(prefix="ng_w_") as tmp:
        tp = Path(tmp)
        snip = tp / "warn_probe.nim"
        snip.write_text("proc oldFn() {.deprecated.} = discard\noldFn()\n", encoding="utf-8")
        cr = _exec(["nim", "c", f"--nimcache:{tp / 'nc'}", f"-o:{tp / 'wp'}", str(snip)], tp)
        out = cr.stdout + "\n" + cr.stderr
        assert cr.returncode == 0 and re.search(r"Warning:", out), out
        assert _exec(["bash", "-c", "printf '%s' \"$1\" | grep -E 'Warning:'", "_", out], tp).returncode == 0


def t1_c11_01(cfg: TargetConfig) -> None:
    leg = set(_cfg()["legacy_py"])
    assert len(list((REPO_ROOT / "src/cli").glob("*.nim"))) >= 7
    assert len(list((REPO_ROOT / "src/roles").glob("*.nim"))) >= 5
    assert len(list((REPO_ROOT / "tests").glob("test_cli*.nim"))) >= 2
    for sub in ("src", "tests"):
        for p in sorted((REPO_ROOT / sub).rglob("*")):
            if not p.is_file() or p.suffix not in (".nim", ".py"):
                continue
            rel = p.relative_to(REPO_ROOT).as_posix()
            if rel in leg:
                continue
            sz = p.stat().st_size
            if rel in {"src/cli/runner.nim", "src/roles/factories.nim"} or rel.startswith(("tests/test_cli", "tests/e2e/")):
                assert sz <= MAX_B, f"{rel} > {MAX_B} B ({sz} B)"
            elif sz > MAX_B:
                head = "\n".join(p.read_text(encoding="utf-8").splitlines()[:10])
                assert "C11.3" in head or "justification" in head.lower(), f"{rel} ({sz} B) missing C11.3"


def t1_c11_02(cfg: TargetConfig) -> None:
    t_clis = sorted((REPO_ROOT / "tests").glob("test_cli*.nim"))
    assert len(t_clis) >= 2 and all(tf.stat().st_size <= MAX_B for tf in t_clis)
    with tempfile.TemporaryDirectory(prefix="ng_c11_") as tmp:
        tp = Path(tmp)
        for tf in t_clis:
            res = _exec(["nim", "c", "-r", "--path:src", f"--nimcache:{tp / f'nc_{tf.stem}'}", f"-o:{tp / tf.stem}", f"tests/{tf.name}"], REPO_ROOT, 120.0)
            assert res.returncode == 0, f"{tf.name}:\n{res.stdout}\n{res.stderr}"
        # Cold-compile of the full unit suite (~55 files) exceeds 420s on GHA (AC11.1, C3.3).
        nr = _exec(["nimble", "--offline", "test"], _copy_repo(tp / "repo", with_ex=True), 900.0)
        assert nr.returncode == 0, f"nimble test:\n{nr.stdout}\n{nr.stderr}"


def t1_c11_03(cfg: TargetConfig) -> None:
    findings = _audit_cli(REPO_ROOT / "src/cli")
    assert not findings, "\n".join(findings)


def t1_c11_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        for args in (["nodes"], ["nodes", "--json"], ["motifs"], ["motifs", "--json"], ["validate", SEQ_GRAPH, "--roles", ROLES_DIR]):
            r1, r2 = assert_cli_ok(run_orch(cfg, args, cwd=wp)), assert_cli_ok(run_secondary(cfg, args, cwd=wp))
            assert r1.stdout == r2.stdout and r1.stderr == r2.stderr
        t1, t2 = wp / "t_o.json", wp / "t_n.json"
        ro = assert_cli_ok(run_orch(cfg, ["run", SEQ_GRAPH, "--roles", ROLES_DIR, "--mode", "mock", "--no-color", "--trace", str(t1)], cwd=wp))
        rn = assert_cli_ok(run_secondary(cfg, ["run", SEQ_GRAPH, "--roles", ROLES_DIR, "--mode", "mock", "--no-color", "--trace", str(t2)], cwd=wp))
        assert ro.stdout == rn.stdout and t1.read_bytes() == t2.read_bytes()
        assert assert_cli_ok(run_orch(cfg, ["replay", str(t1), "--no-color"], cwd=wp)).stdout == assert_cli_ok(run_secondary(cfg, ["replay", str(t2), "--no-color"], cwd=wp)).stdout


def t1_c11_05(cfg: TargetConfig) -> None:
    graph = load_phase2_fixture("c3_c11_hygiene", "all_factories_graph.json")
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp, tp = write_phase2_graph(wp, "factories.json", graph), wp / "trace.json"
        assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", ROLES_DIR], cwd=wp))
        assert_cli_ok(run_orch(cfg, ["run", str(gp), "--roles", ROLES_DIR, "--mode", "mock", "--no-color", "--trace", str(tp)], cwd=wp))
        tr = json.loads(tp.read_text(encoding="utf-8"))
        assert tr.get("status") == "ok" and tr.get("error") is None, tr
        assert {"llm_out", "tool_out", "sub_out", "merged_all"} <= set(tr["finalState"]["slots"])
        assert {"llm_node", "tool_node", "sub_node", "final_merge"} <= {d["nodeId"] for d in tr.get("deltas", [])}


def t2_c11_01(cfg: TargetConfig) -> None:
    with tempfile.TemporaryDirectory(prefix="ng_nb_") as tmp:
        cp = _copy_repo(Path(tmp) / "r1")
        (cp / "src/core/new_oversized.nim").write_text("let pad = 1\n" * 2200, encoding="utf-8")
        _rule_fail(cp, "C11.3")
        cp2 = _copy_repo(Path(tmp) / "r2")
        (cp2 / "tests/e2e/cases").mkdir(parents=True, exist_ok=True)
        (cp2 / "tests/e2e/cases/new_oversized_case.py").write_text("X = 1\n" * 4200, encoding="utf-8")
        _rule_fail(cp2, "C11.3")


def t2_c11_02(cfg: TargetConfig) -> None:
    with tempfile.TemporaryDirectory(prefix="ng_lg_") as tmp:
        cp = _copy_repo(Path(tmp) / "r")
        rt = cp / "src/core/runtime.nim"
        txt = "\n".join(ln for ln in rt.read_text(encoding="utf-8").splitlines() if "C11.3" not in ln and "justification" not in ln.lower()) + "\n"
        rt.write_text(txt if len(txt.encode("utf-8")) > MAX_B else txt + "# pad\n" * 3500, encoding="utf-8")
        _rule_fail(cp, "C11.3")


def t2_c11_03(cfg: TargetConfig) -> None:
    with tempfile.TemporaryDirectory(prefix="ng_dp_") as tmp:
        cp = _copy_repo(Path(tmp) / "r")
        (cp / "src/cli/dup_engine.nim").write_text("import ../core/delta\nproc applyDeltas*(x: int) = discard\nproc runGraph*(x: int) = discard\n", encoding="utf-8")
        _rule_fail(cp, "BR-2")
        assert _audit_cli(cp / "src/cli")


def t2_c11_04(cfg: TargetConfig) -> None:
    with tempfile.TemporaryDirectory(prefix="ng_r2_") as tmp:
        tp = Path(tmp)
        cp = _copy_repo(tp / "r")
        bad = cp / "src/core/bad_noncore.nim"
        bad.write_text("import llm/types\nimport roles/loader\nimport channels/channels\n", encoding="utf-8")
        _rule_fail(cp, "BR-10")
        assert _exec(["nim", "c", "--path:src/core", f"--nimcache:{tp / 'nc'}", f"-o:{tp / 'bad'}", str(bad)], cp).returncode != 0


def t2_c11_05(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        for argv in _cfg()["bad_cli_args"]:
            r1, r2 = assert_usage_err(run_orch(cfg, argv, cwd=ws), str(argv)), assert_usage_err(run_secondary(cfg, argv, cwd=ws), str(argv))
            assert r1.stderr.strip() and r1.stderr == r2.stderr, argv


def get_cases() -> list[TestCase]:
    return [
        TestCase("T1-P2-C3-01", 1, "C3 Hygiene", "MIT LICENSE and normative docs present", t1_c3_01),
        TestCase("T1-P2-C3-02", 1, "C3 Hygiene", "CI workflow covers offline checks and replay", t1_c3_02),
        TestCase("T1-P2-C3-03", 1, "C3 Hygiene", "check_rules.py --self-test passes", t1_c3_03),
        TestCase("T1-P2-C3-04", 1, "C3 Hygiene", "Isolated nimble build and standalone core pass", t1_c3_04),
        TestCase("T1-P2-C3-05", 1, "C3 Hygiene", "Examples validate and 01_sequential replays identically", t1_c3_05),
        TestCase("T2-P2-C3-01", 2, "C3 Hygiene", "Negative BR-1 inheritance caught", t2_c3_01),
        TestCase("T2-P2-C3-02", 2, "C3 Hygiene", "Negative BR-6 forbidden core imports caught", t2_c3_02),
        TestCase("T2-P2-C3-03", 2, "C3 Hygiene", "Negative broken doc reference caught", t2_c3_03),
        TestCase("T2-P2-C3-04", 2, "C3 Hygiene", ".keys secret untracked and redacted via --keys", t2_c3_04),
        TestCase("T2-P2-C3-05", 2, "C3 Hygiene", "Compiler Warning gate fails on warning snippet", t2_c3_05),
        TestCase("T1-P2-C11-01", 1, "C11 Split", "Modules <= 20480 B or justified and split present", t1_c11_01),
        TestCase("T1-P2-C11-02", 1, "C11 Split", "Split tests/test_cli*.nim and nimble test pass", t1_c11_02),
        TestCase("T1-P2-C11-03", 1, "C11 Split", "Zero duplicated execution loop in src/cli/", t1_c11_03),
        TestCase("T1-P2-C11-04", 1, "C11 Split", "Dual binary parity (orch vs nimgraph)", t1_c11_04),
        TestCase("T1-P2-C11-05", 1, "C11 Split", "All role factory categories execute via CLI", t1_c11_05),
        TestCase("T2-P2-C11-01", 2, "C11 Split", "Unjustified new > 20480 B file caught", t2_c11_01),
        TestCase("T2-P2-C11-02", 2, "C11 Split", "Unjustified oversized legacy file caught", t2_c11_02),
        TestCase("T2-P2-C11-03", 2, "C11 Split", "Duplicated execution engine in src/cli/ fails audit", t2_c11_03),
        TestCase("T2-P2-C11-04", 2, "C11 Split", "core importing non-core fails rules and compile", t2_c11_04),
        TestCase("T2-P2-C11-05", 2, "C11 Split", "Invalid CLI flags/subcommands yield consistent exit 2", t2_c11_05),
    ]
