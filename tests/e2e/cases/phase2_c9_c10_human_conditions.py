"""Phase 2 E2E tests for C9 (ncHuman gate) and C10 (closed EdgeCondition AST)."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from harness import REPO_ROOT, TargetConfig, TestCase, load_json, make_temp_workspace, seed_docs_workspace, write_json
from phase2_helpers import (
    PHASE2_FIXTURES_DIR,
    assert_cli_fail,
    assert_cli_ok,
    assert_ndjson_monotonic_seq,
    cond_always,
    cond_and,
    cond_compare,
    detect_cli_flag,
    extract_error_records,
    load_phase2_fixture,
    parse_json_stdout,
    parse_ndjson,
    run_orch,
)

_FX = "c9_c10_human_conditions"
_DIR = PHASE2_FIXTURES_DIR / _FX
_ROLES = _DIR / "roles_v11"
_C9_G = _DIR / "c9_human_gate.json"


def _fl(cfg: TargetConfig) -> dict[str, str]:
    return {
        "store": detect_cli_flag(cfg, "run", ("--store-dir", "--store")),
        "rid": detect_cli_flag(cfg, "run", ("--run-id",)),
        "res": detect_cli_flag(cfg, "run", ("--resume", "--resume-from")),
        "hum": detect_cli_flag(cfg, "run", ("--human-input", "--human-inputs", "--input-file")),
        "ev": detect_cli_flag(cfg, "run", ("--events", "--event-sink", "--ndjson")),
    }


def _host_args(cfg: TargetConfig, allow: bool) -> list[str]:
    f = detect_cli_flag(
        cfg, "run",
        ("--host-confirm", "--confirm-host", "--host-confirmation", "--human-confirm", "--host-decision", "--deny-host", "--host-deny"),
    )
    hr = assert_cli_ok(run_orch(cfg, ["run", "--help"]), "run --help")
    ln = next((x for x in f"{hr.stdout}\n{hr.stderr}".splitlines() if f in x), "")
    if "deny" in f:
        return [] if allow else [f]
    for p, n in (("approve", "deny"), ("allow", "deny"), ("accept", "reject"), ("true", "false")):
        if p in ln and n in ln:
            return [f, p if allow else n]
    return ([f] if allow else []) if ("<" not in ln and "|" not in ln) else [f, "approve" if allow else "deny"]


def _inp(ws: Path, name: str, rid: str, nid: str, pl: dict[str, Any]) -> Path:
    return write_json(ws / name, {"schemaVersion": "1.1", "runId": rid, "nodeId": nid, "payload": pl})


def _rc9(cfg: TargetConfig, fl: dict[str, str], ws: Path, rid: str, st: Path | None = None,
         ck: Path | None = None, res: Path | None = None, hum: Path | None = None,
         tr: Path | None = None, ev: Path | None = None, ex: list[str] | None = None):
    args = ["run", str(_C9_G), "--roles", str(_ROLES), "--mode", "mock", "--workspace", str(ws), fl["store"], str(st or ws / "store"), fl["rid"], rid]
    for k, v in (("--checkpoint", ck), (fl["res"], res), (fl["hum"], hum), ("--trace", tr), (fl["ev"], ev)):
        if v is not None:
            args += [k, str(v)]
    if ex:
        args += ex
    return run_orch(cfg, args, cwd=ws)


def _not_v1(res: Any, ctx: str) -> None:
    err = f"{res.stderr}\n{res.stdout}"
    assert "schemaVersion" not in err and "Unknown NodeCategory" not in err, f"{ctx} hit v1 rejection: {err}"


def _vpl() -> dict[str, Any]:
    return load_phase2_fixture(_FX, "c9_human_input_valid.json")["payload"]


def _errs(tr: Path, ev: Path) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    if tr.is_file():
        out.extend(extract_error_records(load_json(tr)))
    if ev.is_file():
        out.extend(extract_error_records(parse_ndjson(ev)))
    return out


# C9: Human Gate (T1-P2-C9-01..05, T2-P2-C9-01..05)
def _t1_c9_01(cfg: TargetConfig) -> None:
    fl = _fl(cfg)
    with make_temp_workspace() as ws:
        wp = Path(ws); ck, tr, ev = wp / "ck.json", wp / "tr.json", wp / "ev.ndjson"
        res = assert_cli_ok(_rc9(cfg, fl, wp, "r9-1", ck=ck, tr=tr, ev=ev, ex=["--json"]), "ncHuman pause")
        assert not (wp / "downstream.txt").exists(), "Downstream ran while waiting"
        ckd = load_json(ck)
        assert ckd.get("schemaVersion") == "1.1" and ckd.get("status") == "waiting", f"Bad ckpt: {ckd} / {res.stdout}"
        assert_ndjson_monotonic_seq(parse_ndjson(ev), "1.1")


def _t1_c9_02(cfg: TargetConfig) -> None:
    fl, pl = _fl(cfg), _vpl()
    with make_temp_workspace() as ws:
        wp = Path(ws); wa, wb = wp / "wa", wp / "wb"; wa.mkdir(); wb.mkdir()
        ck, tr_r, tr_c = wp / "ck.json", wp / "tr_r.json", wp / "tr_c.json"
        assert_cli_ok(_rc9(cfg, fl, wa, "r9-2", st=wp / "sa", ck=ck), "pause")
        inp = _inp(wp, "in.json", "r9-2", "human_gate", pl)
        assert_cli_ok(_rc9(cfg, fl, wa, "r9-2", st=wp / "sa", res=ck, hum=inp, tr=tr_r), "resume")
        assert_cli_ok(_rc9(cfg, fl, wb, "r9-2", st=wp / "sb", hum=inp, tr=tr_c), "continuous")
        assert (wa / "downstream.txt").is_file() and (wb / "downstream.txt").is_file()
        assert load_json(tr_r)["finalState"] == load_json(tr_c)["finalState"]


def _t1_c9_03(cfg: TargetConfig) -> None:
    fl, pl = _fl(cfg), _vpl()
    with make_temp_workspace() as ws:
        wp = Path(ws); tr, ck = wp / "tr.json", wp / "ck.json"
        inp = _inp(wp, "in.json", "r9-3", "human_gate", pl)
        assert_cli_ok(_rc9(cfg, fl, wp, "r9-3", ck=ck, hum=inp, tr=tr), "pre-supplied")
        assert load_json(ck)["status"] in ("completed", "ok") and (wp / "downstream.txt").is_file()
        assert load_json(tr)["finalState"]["slots"]["human_decision"]["reviewer"] == "alice"


def _t1_c9_04(cfg: TargetConfig) -> None:
    fl, ha, pl = _fl(cfg), _host_args(cfg, True), _vpl()
    with make_temp_workspace() as ws:
        wp = Path(ws); ev, tr = wp / "ev.ndjson", wp / "tr.json"
        inp = _inp(wp, "in.json", "r9-4", "human_gate", pl)
        assert_cli_ok(_rc9(cfg, fl, wp, "r9-4", hum=inp, tr=tr, ev=ev, ex=ha), "host allow")
        recs = parse_ndjson(ev)
        assert_ndjson_monotonic_seq(recs, "1.1")
        ci = [i for i, r in enumerate(recs) if any(k in json.dumps(r).lower() for k in ("confirm", "approv")) and "human" in json.dumps(r).lower()]
        di = [i for i, r in enumerate(recs) if r.get("nodeId") == "downstream_write"]
        assert ci and di and ci[0] < di[0], f"Host confirmation missing before downstream: {recs}"


def _t1_c9_05(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        vd = parse_json_stdout(assert_cli_ok(run_orch(cfg, ["validate", str(_C9_G), "--roles", str(_ROLES), "--json"], cwd=ws), "validate"))
        assert vd.get("valid") is True and vd.get("schemaVersion") == "1.1"
        id_ = parse_json_stdout(assert_cli_ok(run_orch(cfg, ["inspect", str(_C9_G), "--json"], cwd=ws), "inspect"))
        assert id_.get("artifact") == "GraphDef" and id_.get("schemaVersion") == "1.1"


def _t2_c9_01(cfg: TargetConfig) -> None:
    fl, bad = _fl(cfg), load_phase2_fixture(_FX, "c9_human_input_invalid.json")["payload"]
    with make_temp_workspace() as ws:
        wp = Path(ws); ck1, ck2, tr, ev = wp / "ck1.json", wp / "ck2.json", wp / "tr.json", wp / "ev.ndjson"
        assert_cli_ok(_rc9(cfg, fl, wp, "r9-b1", ck=ck1), "pause")
        inp = _inp(wp, "bad.json", "r9-b1", "human_gate", bad)
        res = assert_cli_fail(_rc9(cfg, fl, wp, "r9-b1", ck=ck2, res=ck1, hum=inp, tr=tr, ev=ev), 1, "bad payload")
        _not_v1(res, "T2-P2-C9-01")
        assert not (wp / "downstream.txt").exists() and load_json(ck2)["status"] == "waiting"
        errs = _errs(tr, ev)
        assert errs and "contract" in json.dumps(errs).lower()


def _t2_c9_02(cfg: TargetConfig) -> None:
    fl, pl = _fl(cfg), _vpl()
    with make_temp_workspace() as ws:
        wp = Path(ws); ck1, ck2 = wp / "ck1.json", wp / "ck2.json"
        assert_cli_ok(_rc9(cfg, fl, wp, "r9-b2", ck=ck1), "pause")
        res = _rc9(cfg, fl, wp, "r9-b2", ck=ck2, res=ck1, hum=_inp(wp, "w.json", "r9-b2", "other_node", pl))
        assert not res.timed_out and res.returncode in (0, 1)
        _not_v1(res, "T2-P2-C9-02")
        assert not (wp / "downstream.txt").exists() and load_json(ck2)["status"] == "waiting"


def _t2_c9_03(cfg: TargetConfig) -> None:
    fl, ha, pl = _fl(cfg), _host_args(cfg, False), _vpl()
    with make_temp_workspace() as ws:
        wp = Path(ws); tr, ev = wp / "tr.json", wp / "ev.ndjson"
        res = assert_cli_fail(_rc9(cfg, fl, wp, "r9-b3", hum=_inp(wp, "in.json", "r9-b3", "human_gate", pl), tr=tr, ev=ev, ex=ha), 1, "host deny")
        _not_v1(res, "T2-P2-C9-03")
        assert not (wp / "downstream.txt").exists() and _errs(tr, ev)


def _t2_c9_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = assert_cli_fail(run_orch(cfg, ["validate", str(_DIR / "c9_bad_human_no_out.json"), "--roles", str(_ROLES)], cwd=ws), 1, "bad human")
        _not_v1(res, "T2-P2-C9-04")
        assert res.stderr.strip()


def _t2_c9_05(cfg: TargetConfig) -> None:
    fl, pl = _fl(cfg), _vpl()
    with make_temp_workspace() as ws:
        wp = Path(ws); ck1, ck2, tr1, tr2, ev2 = wp / "ck1.json", wp / "ck2.json", wp / "tr1.json", wp / "tr2.json", wp / "ev2.ndjson"
        assert_cli_ok(_rc9(cfg, fl, wp, "r9-b5", ck=ck1), "pause")
        inp = _inp(wp, "in.json", "r9-b5", "human_gate", pl)
        assert_cli_ok(_rc9(cfg, fl, wp, "r9-b5", ck=ck2, res=ck1, hum=inp, tr=tr1), "resume 1")
        r2 = _rc9(cfg, fl, wp, "r9-b5", res=ck2, hum=inp, tr=tr2, ev=ev2)
        assert not r2.timed_out and r2.returncode in (0, 1)
        _not_v1(r2, "T2-P2-C9-05")
        if r2.returncode == 0:
            assert load_json(tr2)["finalState"] == load_json(tr1)["finalState"]
        assert not [r for r in parse_ndjson(ev2) if r.get("nodeId") == "downstream_write" and r.get("eventType") == "tool_call"]


# C10: Closed EdgeCondition Grammar (T1-P2-C10-01..05, T2-P2-C10-01..05)
def _t1_c10_01(cfg: TargetConfig) -> None:
    sd = REPO_ROOT / "examples" / "spec"; rd = sd / "roles_gemini"; gs = sorted(sd.glob("0[1-8]_*.json"))
    assert len(gs) == 8, f"Expected 8 graphs, got {len(gs)}"
    with make_temp_workspace() as ws:
        wp = Path(ws); seed_docs_workspace(wp)
        for gp in gs:
            assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", str(rd)], cwd=wp), f"val {gp.name}")
            assert_cli_ok(run_orch(cfg, ["run", str(gp), "--roles", str(rd), "--mode", "mock", "--workspace", str(wp)], cwd=wp), f"run {gp.name}")


def _t1_c10_02(cfg: TargetConfig) -> None:
    g = load_phase2_fixture(_FX, "c10_always_slot_present.json")
    with make_temp_workspace() as ws:
        wp = Path(ws); w1, w2 = wp / "w1", wp / "w2"; w1.mkdir(); w2.mkdir()
        g1 = json.loads(json.dumps(g)); g1["slots"][1]["defaultValue"] = "ready"; tr1 = wp / "tr1.json"
        assert_cli_ok(run_orch(cfg, ["run", str(write_json(wp / "g1.json", g1)), "--mode", "mock", "--workspace", str(w1), "--trace", str(tr1)], cwd=w1), "present")
        assert (w1 / "present.txt").is_file() and not (w1 / "fallback.txt").exists()
        assert_cli_ok(run_orch(cfg, ["run", str(write_json(wp / "g2.json", g)), "--mode", "mock", "--workspace", str(w2)], cwd=w2), "absent")
        assert (w2 / "fallback.txt").is_file() and not (w2 / "present.txt").exists()
        assert_cli_ok(run_orch(cfg, ["replay", str(tr1)], cwd=w1), "replay")


def _t1_c10_03(cfg: TargetConfig) -> None:
    g = load_phase2_fixture(_FX, "c10_compare_ops.json")
    with make_temp_workspace() as ws:
        wp = Path(ws); w1, w2 = wp / "p", wp / "f"; w1.mkdir(); w2.mkdir(); tr = wp / "tr.json"
        assert_cli_ok(run_orch(cfg, ["run", str(write_json(wp / "p.json", g)), "--mode", "mock", "--workspace", str(w1), "--trace", str(tr)], cwd=w1), "cmp pass")
        assert (w1 / "compare_ok.txt").is_file() and not (w1 / "compare_fail.txt").exists()
        assert_cli_ok(run_orch(cfg, ["replay", str(tr)], cwd=w1), "replay cmp")
        g2 = json.loads(json.dumps(g)); g2["slots"][1]["defaultValue"] = 74
        assert_cli_ok(run_orch(cfg, ["run", str(write_json(wp / "f.json", g2)), "--mode", "mock", "--workspace", str(w2)], cwd=w2), "cmp fail")
        assert (w2 / "compare_fail.txt").is_file() and not (w2 / "compare_ok.txt").exists()


def _t1_c10_04(cfg: TargetConfig) -> None:
    g = load_phase2_fixture(_FX, "c10_compound_and_or.json")
    with make_temp_workspace() as ws:
        wp = Path(ws); gp, tr = write_json(wp / "comp.json", g), wp / "tr.json"
        assert parse_json_stdout(assert_cli_ok(run_orch(cfg, ["inspect", str(gp), "--json"], cwd=wp), "inspect")).get("schemaVersion") == "1.1"
        assert_cli_ok(run_orch(cfg, ["run", str(gp), "--mode", "mock", "--workspace", str(wp), "--trace", str(tr)], cwd=wp), "run compound")
        assert (wp / "compound_ok.txt").is_file() and not (wp / "compound_fail.txt").exists()
        assert_cli_ok(run_orch(cfg, ["replay", str(tr)], cwd=wp), "replay compound")


def _t1_c10_05(cfg: TargetConfig) -> None:
    ts = sorted((REPO_ROOT / "examples" / "spec" / "results" / "traces").glob("*.json"))
    assert len(ts) == 9, f"Expected 9 traces, got {len(ts)}"
    with make_temp_workspace() as ws:
        for tp in ts:
            assert parse_json_stdout(assert_cli_ok(run_orch(cfg, ["replay", str(tp), "--json"], cwd=ws), tp.name)).get("schemaVersion") == "1.0"


def _t2_c10_01(cfg: TargetConfig) -> None:
    base = load_phase2_fixture(_FX, "c10_always_slot_present.json")
    bads: list[Any] = [{"kind": "eval", "expr": "1+1"}, {"kind": "regex", "slotId": "target_slot", "pattern": ".*"}, {"kind": "compare", "slotId": "target_slot", "op": "~=", "value": "x"}, "js:exit(1)"]
    with make_temp_workspace() as ws:
        for i, c in enumerate(bads):
            g = json.loads(json.dumps(base)); g["edges"][1]["condition"] = c
            _not_v1(assert_cli_fail(run_orch(cfg, ["validate", str(write_json(Path(ws) / f"b{i}.json", g))], cwd=ws), 1, f"bad_{i}"), f"T2-P2-C10-01[{i}]")


def _t2_c10_02(cfg: TargetConfig) -> None:
    g = load_phase2_fixture(_FX, "c10_always_slot_present.json")
    g["edges"][1]["condition"] = cond_compare("undeclared_slot_xyz", "==", 42)
    with make_temp_workspace() as ws:
        _not_v1(assert_cli_fail(run_orch(cfg, ["validate", str(write_json(Path(ws) / "u.json", g))], cwd=ws), 1, "undeclared"), "T2-P2-C10-02")


def _t2_c10_03(cfg: TargetConfig) -> None:
    g = load_phase2_fixture(_FX, "c10_always_slot_present.json")
    c: dict[str, Any] = cond_compare("target_slot", "==", "x")
    for _ in range(64):
        c = cond_and(c, cond_always())
    g["edges"][1]["condition"] = c
    with make_temp_workspace() as ws:
        _not_v1(assert_cli_fail(run_orch(cfg, ["validate", str(write_json(Path(ws) / "d.json", g))], cwd=ws), 1, "deep"), "T2-P2-C10-03")


def _t2_c10_04(cfg: TargetConfig) -> None:
    g = load_phase2_fixture(_FX, "c10_always_slot_present.json"); g["schemaVersion"] = "1.0"
    with make_temp_workspace() as ws:
        res = assert_cli_fail(run_orch(cfg, ["validate", str(write_json(Path(ws) / "v10.json", g))], cwd=ws), 1, "1.0 ast")
        assert res.stderr.strip()


def _t2_c10_05(cfg: TargetConfig) -> None:
    g = load_phase2_fixture(_FX, "c10_compare_ops.json")
    g["slots"][4]["defaultValue"] = "not-a-number"
    g["nodes"][1]["reads"] = ["tag", "cmp_out"]
    g["edges"][1]["condition"] = cond_compare("cmp_out", "<", 10)
    with make_temp_workspace() as ws:
        wp = Path(ws); tr = wp / "tr.json"
        gp = write_json(wp / "tm.json", g)
        assert_cli_ok(run_orch(cfg, ["validate", str(gp)], cwd=wp), "validate 1.1 ecCompare")
        res = assert_cli_fail(run_orch(cfg, ["run", str(gp), "--mode", "mock", "--workspace", str(wp), "--trace", str(tr)], cwd=wp), 1, "mismatch")
        _not_v1(res, "T2-P2-C10-05")
        assert "Unhandled" not in res.stderr and "Traceback" not in res.stderr
        tr_doc = load_json(tr) if tr.is_file() else {}
        tr_errs = ([tr_doc["error"]] if tr_doc.get("error") else []) + [
            r for r in tr_doc.get("records", []) if isinstance(r, dict) and r.get("kind") == "error"
        ]
        blob = f"{json.dumps(tr_errs)}\n{res.stderr}\n{res.stdout}".lower()
        assert (tr_errs or res.stderr.strip()) and "must be a string" not in blob and "matched no route" not in blob, f"Bad failure mode: {blob}"
        assert any(k in blob for k in ("contract", "mismatch", "type", "compare")), f"Missing runtime type-mismatch detail: {blob}"


def get_cases() -> list[TestCase]:
    return [
        TestCase("T1-P2-C9-01", 1, "C9 Human", "ncHuman pauses in waiting status + 1.1 checkpoint", _t1_c9_01),
        TestCase("T1-P2-C9-02", 1, "C9 Human", "Resume from ncHuman checkpoint matches continuous run", _t1_c9_02),
        TestCase("T1-P2-C9-03", 1, "C9 Human", "Pre-populated human input runs without pause", _t1_c9_03),
        TestCase("T1-P2-C9-04", 1, "C9 Human", "ncHuman invokes host confirmation callback before advancing", _t1_c9_04),
        TestCase("T1-P2-C9-05", 1, "C9 Human", "validate and inspect accept 1.1 ncHuman graph", _t1_c9_05),
        TestCase("T2-P2-C9-01", 2, "C9 Human", "Invalid payload on ncHuman resume stays waiting (ekContract)", _t2_c9_01),
        TestCase("T2-P2-C9-02", 2, "C9 Human", "Mismatched (RunId, NodeId) key ignored on resume", _t2_c9_02),
        TestCase("T2-P2-C9-03", 2, "C9 Human", "Host confirmation denial emits typed refusal and blocks", _t2_c9_03),
        TestCase("T2-P2-C9-04", 2, "C9 Human", "Malformed ncHuman topology fails validate", _t2_c9_04),
        TestCase("T2-P2-C9-05", 2, "C9 Human", "Double-resume of completed ncHuman is idempotent", _t2_c9_05),
        TestCase("T1-P2-C10-01", 1, "C10 Conditions", "All 8 unmodified examples/spec graphs validate and run", _t1_c10_01),
        TestCase("T1-P2-C10-02", 1, "C10 Conditions", "Typed AST ecAlways and ecSlotPresent route deterministically", _t1_c10_02),
        TestCase("T1-P2-C10-03", 1, "C10 Conditions", "Typed AST ecCompare evaluates all six operators purely", _t1_c10_03),
        TestCase("T1-P2-C10-04", 1, "C10 Conditions", "Bounded ecAnd and ecOr evaluate and round-trip canonically", _t1_c10_04),
        TestCase("T1-P2-C10-05", 1, "C10 Conditions", "All 9 archived 1.0 traces replay intact", _t1_c10_05),
        TestCase("T2-P2-C10-01", 2, "C10 Conditions", "Out-of-grammar EdgeCondition operator rejected at validate", _t2_c10_01),
        TestCase("T2-P2-C10-02", 2, "C10 Conditions", "ecCompare referencing undeclared SlotId rejected", _t2_c10_02),
        TestCase("T2-P2-C10-03", 2, "C10 Conditions", "Unbounded nesting depth in ecAnd/ecOr rejected", _t2_c10_03),
        TestCase("T2-P2-C10-04", 2, "C10 Conditions", "1.1 typed EdgeCondition AST rejected under 1.0 schemaVersion", _t2_c10_04),
        TestCase("T2-P2-C10-05", 2, "C10 Conditions", "ecCompare runtime type mismatch fails closed without exception", _t2_c10_05),
    ]
