"""Phase 2 C12 E2E tests: Optional nimagent first-party adapters (10 tests)."""

from __future__ import annotations

import json
from pathlib import Path
import re

from harness import REPO_ROOT, TargetConfig, TestCase, make_temp_workspace, seed_dummy_keys, write_json
from phase2_helpers import (
    PHASE2_FIXTURES_DIR, PHASE2_SCHEMA_VERSION, assert_cli_fail, assert_cli_ok,
    assert_ndjson_monotonic_seq, detect_cli_flag, extract_error_records,
    load_json, parse_ndjson, run_orch, run_repo_cmd,
)

AREA = "C12 Adapters"
C12_DIR = PHASE2_FIXTURES_DIR / "c12_nimagent"


def _strip_nim(text: str) -> str:
    text = re.sub(r"#\[[\s\S]*?\]#", " ", text)
    text = re.sub(r'"""[\s\S]*?"""', '""', text)
    text = re.sub(r'"(?:\\.|[^"\\])*"', '""', text)
    text = re.sub(r"'(?:\\.|[^'\\])*'", "''", text)
    return re.sub(r"#[^\n]*", "", text)


def _require_adapters() -> list[Path]:
    adp = REPO_ROOT / "src" / "adapters"
    assert adp.is_dir(), f"M10.4 adapter directory missing: {adp}"
    files = sorted(adp.rglob("*.nim"))
    assert files, f"M10.4 adapter artifacts missing: no .nim files in {adp}"
    src = "\n".join(p.read_text("utf-8") for p in files)
    for sym in ("nimagentLlmClient", "nimagentToolProvider"):
        assert sym in src, f"Missing C12.1 symbol '{sym}' in src/adapters/"
    return files


def _run_help(target: TargetConfig, ws_p: Path) -> str:
    r = assert_cli_ok(run_orch(target, ["run", "--help"], cwd=ws_p), "run --help")
    return f"{r.stdout}\n{r.stderr}"


def _has_tok(txt: str, tok: str) -> bool:
    return bool(re.search(rf"(?<![A-Za-z0-9_-]){re.escape(tok)}(?![A-Za-z0-9_-])", txt))


def _resolve_adapter(cfg: TargetConfig, ws_p: Path) -> tuple[TargetConfig, list[str]]:
    _require_adapters()
    tgt, htxt = cfg, _run_help(cfg, ws_p)
    if not any(_has_tok(htxt, f) for f in ("--adapter", "--nimagent-adapter", "--nimagent", "nimagent")):
        out_bin = ws_p / "orch_nimagent"
        c = run_repo_cmd([
            "nim", "c", "-d:nimgraphNimagent", "--path:src",
            f"--nimcache:{ws_p / 'nc_adp'}", f"-o:{out_bin}", "src/cli/orch.nim",
        ], timeout=120.0)
        assert c.returncode == 0, f"-d:nimgraphNimagent build failed:\n{c.stderr}"
        assert "Warning:" not in f"{c.stdout}\n{c.stderr}", f"Build warnings:\n{c.stderr}"
        tgt = TargetConfig(primary_cmd=(str(out_bin),), secondary_cmd=None, is_self_test=False)
        htxt = _run_help(tgt, ws_p)
    for c in ("--adapter", "--nimagent-adapter"):
        if _has_tok(htxt, c):
            return tgt, [c, "nimagent"]
    if _has_tok(htxt, "--nimagent"):
        return tgt, ["--nimagent"]
    if _has_tok(htxt, "nimagent"):
        return tgt, ["--mode", "nimagent"]
    detect_cli_flag(tgt, "run", ["--adapter", "--nimagent-adapter", "--nimagent"])
    raise AssertionError("Unreachable")


def _confirm_args(tgt: TargetConfig, ws_p: Path, approve: bool) -> list[str]:
    flag = detect_cli_flag(tgt, "run", ["--host-confirm", "--confirm-tools", "--human-confirm", "--approval"])
    ln = next((x for x in _run_help(tgt, ws_p).splitlines() if flag in x), "").lower()
    if "deny" in ln:
        return [flag, "approve" if approve else "deny"]
    if "reject" in ln:
        return [flag, "approve" if approve else "reject"]
    return [f"{flag}={'true' if approve else 'false'}"]


def _no_ex(res, ctx: str) -> None:
    low = f"{res.stdout}\n{res.stderr}".lower()
    for b in ("unhandled exception", "traceback (most recent", "sigsegv", "defect"):
        assert b not in low, f"{ctx}: Nim exception leaked ({b}):\n{res.stderr}"


def _run_adp(cfg: TargetConfig, ws_p: Path, gname: str, roles_sub: str = "roles",
             extra: list[str] | None = None, approve: bool | None = None, events: bool = True):
    tgt, adp_flags = _resolve_adapter(cfg, ws_p)
    gp = write_json(ws_p / gname, load_json(C12_DIR / gname))
    tp, ep = ws_p / f"{gname}.trace.json", ws_p / f"{gname}.events.ndjson"
    args = ["run", str(gp), "--roles", str(C12_DIR / roles_sub), "--workspace", str(ws_p),
            *adp_flags, "--trace", str(tp), "--no-color"]
    if approve is not None:
        args.extend(_confirm_args(tgt, ws_p, approve))
    if events:
        args.extend([detect_cli_flag(tgt, "run", ["--events", "--event-sink", "--ndjson"]), str(ep)])
    if extra:
        args.extend(extra)
    return run_orch(tgt, args, cwd=ws_p), tp, ep


def _run_unit_suite(ws_p: Path) -> None:
    unit = REPO_ROOT / "tests" / "test_nimagent_adapters.nim"
    assert unit.is_file(), f"Missing offline adapter suite: {unit}"
    r = run_repo_cmd(["nim", "c", "-r", "-d:nimgraphNimagent", "--path:src",
                      f"--nimcache:{ws_p / 'nc_u'}", f"-o:{ws_p / 'adp_u'}",
                      "tests/test_nimagent_adapters.nim"], timeout=120.0)
    assert r.returncode == 0, f"test_nimagent_adapters.nim failed:\n{r.stdout}\n{r.stderr}"
    assert "Warning:" not in f"{r.stdout}\n{r.stderr}", f"Unit warnings:\n{r.stderr}"


def _check_nimble_and_core() -> None:
    reqs = [ln.strip() for ln in (REPO_ROOT / "nimgraph.nimble").read_text("utf-8").splitlines()
            if ln.strip().startswith("requires ")]
    assert reqs, "nimgraph.nimble missing 'requires'"
    for ln in reqs:
        for pkg in (p.strip().strip('"').strip("'") for p in ln[9:].split(",")):
            assert re.match(r"^nim(?:\s*[<>=~!]|\s*$)", pkg.lower()), f"C12.6 external dep: {pkg}"
    for p in sorted((REPO_ROOT / "src" / "core").rglob("*.nim")):
        code = _strip_nim(p.read_text("utf-8")).lower()
        assert "adapters" not in code and "nimagent" not in code, f"R2/C12.6 leak in {p.name}"


def _errs(tp: Path, ep: Path) -> list[dict]:
    te = extract_error_records(load_json(tp)) if tp.is_file() else []
    ee = extract_error_records(parse_ndjson(ep)) if ep.is_file() else []
    return te or ee


def t1_01_standalone_build(cfg: TargetConfig) -> None:
    _check_nimble_and_core()
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        bld = run_repo_cmd(["nimble", "build", "-y", "--offline"], timeout=120.0)
        assert bld.returncode == 0, f"nimble build -y failed:\n{bld.stderr}"
        assert "Warning:" not in f"{bld.stdout}\n{bld.stderr}", f"Build warnings:\n{bld.stderr}"
        for thr in ("--threads:on", "--threads:off"):
            cr = run_repo_cmd(["nim", "c", "-r", thr, "--path:src/core",
                               f"--nimcache:{ws_p / ('nc_' + thr[-2:])}",
                               f"-o:{ws_p / ('c_' + thr[-2:])}",
                               "tests/test_core_standalone.nim"], timeout=60.0)
            assert cr.returncode == 0, f"core standalone ({thr}) failed:\n{cr.stderr}"
            assert "Warning:" not in f"{cr.stdout}\n{cr.stderr}", f"core warnings:\n{cr.stderr}"
        nodes = assert_cli_ok(run_orch(cfg, ["nodes", "--json"], cwd=ws_p), "nodes --json")
        assert json.loads(nodes.stdout).get("tools"), "Missing tools in nodes --json"


def t1_02_sequential_llm_adapter(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res, tp, _ = _run_adp(cfg, Path(ws), "sequential_graph.json",
                              extra=["--prompt", "Offline nimagent sequential"], events=False)
        assert_cli_ok(res, "sequential nimagentLlmClient run")
        _no_ex(res, "T1-P2-C12-02")
        tr = load_json(tp)
        assert tr.get("status") in ("ok", "completed"), f"Bad status: {tr.get('status')}"
        slots = tr.get("finalState", {}).get("slots", {})
        assert str(slots.get("slot_a", "")).strip(), f"Empty slot_a: {slots}"


def t1_03_tool_loop_execution_gate(cfg: TargetConfig) -> None:
    src = "\n".join(_strip_nim(p.read_text("utf-8")) for p in _require_adapters())
    assert "core/execution" in src or "execution" in src, "C12.2: missing execution gate"
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        (ws_p / "sample_workspace_file.txt").write_text("offline tool target\n", encoding="utf-8")
        res, tp, ep = _run_adp(cfg, ws_p, "tool_loop_graph.json", approve=True,
                               extra=["--prompt", "List files via gated nimagent toolLoop"])
        assert_cli_ok(res, "toolLoop approved host confirm")
        _no_ex(res, "T1-P2-C12-03")
        slots = load_json(tp).get("finalState", {}).get("slots", {})
        tout = slots.get("tool_result", {})
        assert isinstance(tout, dict) and tout.get("ok") is True, f"tool_result.ok!=true: {tout}"
        assert str(slots.get("answer", "")).strip(), f"Empty answer slot: {slots}"
        assert_ndjson_monotonic_seq(parse_ndjson(ep), PHASE2_SCHEMA_VERSION)


def t1_04_accounting_ledger_parity(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        (ws_p / "sample.txt").write_text("accounting check\n", encoding="utf-8")
        res, tp, ep = _run_adp(cfg, ws_p, "tool_loop_graph.json", approve=True,
                               extra=["--max-budget-eur", "2.50"])
        assert_cli_ok(res, "accounting parity run")
        _no_ex(res, "T1-P2-C12-04")
        events = parse_ndjson(ep)
        assert_ndjson_monotonic_seq(events, PHASE2_SCHEMA_VERSION)
        settled = []
        for ev in events:
            et = str(ev.get("eventType", ev.get("kind", ""))).lower()
            if "settle" in et or ev.get("accountingOp") == "settle":
                val = next(
                    (c[k] for c in (ev, ev.get("accounting"), ev.get("payload")) if isinstance(c, dict)
                     for k in ("actualMicroUsd", "microUsd") if c.get(k) is not None),
                    None,
                )
                assert isinstance(val, int) and val >= 0, f"Invalid settled micro-USD: {ev}"
                settled.append(val)
        assert settled, f"Expected settled AccountingSink events: {events}"
        tr = load_json(tp)
        usage = tr.get("accounting", tr.get("usage", {}))
        total = next(
            (usage[k] for k in ("spentMicroUsd", "settledMicroUsd", "totalMicroUsd") if usage.get(k) is not None),
            None,
        )
        assert isinstance(total, int) and total == sum(settled), f"AC12.3: {total} != {sum(settled)}"
        if (REPO_ROOT / "tests" / "test_nimagent_adapters.nim").is_file():
            _run_unit_suite(ws_p)


def t1_05_ndjson_and_secret_redaction(cfg: TargetConfig) -> None:
    sentinel = "DUMMY_ADAPTER_SECRET_424242"
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_dummy_keys(ws_p, sentinel=sentinel)
        res, tp, ep = _run_adp(cfg, ws_p, "sequential_graph.json",
                               extra=["--prompt", f"Inspect {sentinel} safely"])
        assert_cli_ok(res, "adapter NDJSON and secret redaction")
        _no_ex(res, "T1-P2-C12-05")
        assert_ndjson_monotonic_seq(parse_ndjson(ep), PHASE2_SCHEMA_VERSION)
        for lbl, txt in (("stdout", res.stdout), ("stderr", res.stderr),
                         ("trace", tp.read_text("utf-8")), ("ndjson", ep.read_text("utf-8"))):
            assert sentinel not in txt, f"Secret leaked in {lbl}"


def t2_01_host_confirm_denied(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        res, tp, ep = _run_adp(cfg, ws_p, "tool_loop_denied_graph.json", approve=False)
        assert not res.timed_out, "Denied host confirmation timed out"
        _no_ex(res, "T2-P2-C12-01")
        assert not (ws_p / "denied_tool_side_effect.txt").exists(), "AC12.1: denied tool ran!"
        assert _errs(tp, ep), "Expected typed mkError when host confirmation denied"


def t2_02_mandate_refusal(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        r_ok, tp, ep = _run_adp(cfg, ws_p, "mandate_refusal_graph.json", roles_sub="roles_restricted")
        _no_ex(r_ok, "T2-P2-C12-02 routed")
        assert _errs(tp, ep), "AC12.2: expected typed mkError event for mandate refusal"
        r_fail, _, _ = _run_adp(cfg, ws_p, "mandate_refusal_unrouted_graph.json",
                                roles_sub="roles_restricted", events=False)
        assert_cli_fail(r_fail, expected_rc=1, msg="AC12.2 unrouted mandate refusal")
        _no_ex(r_fail, "T2-P2-C12-02 unrouted")


def t2_03_no_raw_calltool_bypass(cfg: TargetConfig) -> None:
    _check_nimble_and_core()
    saw_gate = False
    for p in _require_adapters():
        code = _strip_nim(p.read_text("utf-8"))
        assert not re.search(r"\bregistry\s*\.\s*callTool\b|\.\s*callTool\s*\(", code), (
            f"C12.2 bypass in {p.relative_to(REPO_ROOT)}"
        )
        if "execution" in code:
            saw_gate = True
    assert saw_gate, "C12.2: src/adapters/ must enforce core/execution.nim gate"
    with make_temp_workspace() as ws:
        _run_unit_suite(Path(ws))


def t2_04_budget_overrun_fail_closed(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res, tp, ep = _run_adp(cfg, Path(ws), "sequential_graph.json",
                               extra=["--max-budget-eur", "0.000001"])
        assert_cli_fail(res, expected_rc=1, msg="C12.4 adapter budget overrun")
        _no_ex(res, "T2-P2-C12-04")
        t_txt = tp.read_text("utf-8") if tp.is_file() else ""
        e_txt = ep.read_text("utf-8") if ep.is_file() else ""
        assert "budget" in f"{res.stderr}\n{t_txt}\n{e_txt}".lower(), f"Expected ekBudget:\n{res.stderr}"


def t2_05_fault_and_timeout_to_mkerror(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res, tp, ep = _run_adp(cfg, Path(ws), "adapter_fault_graph.json")
        assert not res.timed_out, "Adapter fault/timeout simulation hung"
        _no_ex(res, "T2-P2-C12-05")
        assert _errs(tp, ep), "C12.5/I9: expected RuntimeError / mkError on adapter fault/timeout"


def get_cases() -> list[TestCase]:
    return [
        TestCase("T1-P2-C12-01", 1, AREA, "Standard build, standalone core, and zero nimble deps without nimagent", t1_01_standalone_build),
        TestCase("T1-P2-C12-02", 1, AREA, "nimagentLlmClient executes sequential graph offline via adapter", t1_02_sequential_llm_adapter),
        TestCase("T1-P2-C12-03", 1, AREA, "nimagentToolProvider executes toolLoop via execution gate with host confirm", t1_03_tool_loop_execution_gate),
        TestCase("T1-P2-C12-04", 1, AREA, "Adapter LLM and tool usages settle into AccountingSink matching ledger", t1_04_accounting_ledger_parity),
        TestCase("T1-P2-C12-05", 1, AREA, "Adapter emits valid 1.1 NDJSON events and redacts secrets cleanly", t1_05_ndjson_and_secret_redaction),
        TestCase("T2-P2-C12-01", 2, AREA, "Host confirmation denied during nimagent toolLoop emits mkError", t2_01_host_confirm_denied),
        TestCase("T2-P2-C12-02", 2, AREA, "nimagent mandate refusal emits typed mkError and routes error edge", t2_02_mandate_refusal),
        TestCase("T2-P2-C12-03", 2, AREA, "Zero raw registry.callTool bypass in src/adapters", t2_03_no_raw_calltool_bypass),
        TestCase("T2-P2-C12-04", 2, AREA, "Adapter spend exceeding AccountingSink ceiling fails closed ekBudget", t2_04_budget_overrun_fail_closed),
        TestCase("T2-P2-C12-05", 2, AREA, "Adapter internal error or timeout converted to RuntimeError and mkError", t2_05_fault_and_timeout_to_mkerror),
    ]
