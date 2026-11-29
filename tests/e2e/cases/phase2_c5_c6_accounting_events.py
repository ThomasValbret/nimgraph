"""Phase 2 E2E tests for C5 AccountingSink and C6 NDJSON EventSink (20 tests)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import sys
sys.dont_write_bytecode = True
from typing import Any

from harness import CliResult, TargetConfig, TestCase, load_json, make_temp_workspace, write_json
from phase2_helpers import (
    PHASE2_FIXTURES_DIR,
    assert_cli_fail,
    assert_cli_ok,
    assert_ndjson_monotonic_seq,
    assert_usage_err,
    detect_cli_flag,
    extract_error_records,
    load_phase2_fixture,
    parse_ndjson,
    run_orch,
)

FX = PHASE2_FIXTURES_DIR / "c5_c6_accounting_events"
EV_F = ["--events", "--event-sink", "--ndjson", "--events-out"]
RES_F = ["--resume", "--resume-from", "--from-checkpoint"]
RET_A_F = ["--retry-accounting", "--count-retries", "--transport-retry-accounting", "--transport-retries"]
TO_F = ["--simulate-timeout", "--inject-fault", "--fault-inject", "--mock-timeout"]
LEASE_F = ["--simulate-lease-refusal", "--inject-fault", "--fault-inject"]
RET_F = ["--simulate-retry", "--inject-fault", "--fault-inject"]
SAT_F = ["--simulate-sink-saturation", "--event-sink-capacity", "--sink-capacity", "--inject-fault"]


def _evf(cfg: TargetConfig) -> str:
    return detect_cli_flag(cfg, "run", EV_F)


def _setup(ws: Path, graph: str = "graph_seq_llm.json") -> tuple[Path, Path]:
    rd = ws / "roles"
    if not rd.exists():
        shutil.copytree(FX / "roles", rd)
    return write_json(ws / "g.json", load_phase2_fixture("c5_c6_accounting_events", graph)), rd


def _run(
    cfg: TargetConfig, ws: Path, graph: str = "graph_seq_llm.json",
    budget: str | None = "1.0", tname: str | None = "trace.json",
    evf: str | None = None, ev_name: str = "events.ndjson", extra: list[str] | None = None,
) -> tuple[CliResult, Path | None, Path | None]:
    gp, rd = _setup(ws, graph)
    args = ["run", str(gp), "--roles", str(rd), "--mode", "mock"]
    if budget is not None:
        args += ["--max-budget-eur", budget]
    tp = (ws / tname) if tname else None
    if tp:
        args += ["--trace", str(tp)]
    ep = (ws / ev_name) if evf else None
    if evf and ep:
        args += [evf, str(ep)]
    return run_orch(cfg, args + (extra or []), cwd=ws), tp, ep


def _mode_args(cfg: TargetConfig, flag: str, on: bool) -> list[str]:
    h = run_orch(cfg, ["run", "--help"])
    assert_cli_ok(h, "run --help")
    for ln in f"{h.stdout}\n{h.stderr}".splitlines():
        if flag in ln:
            low = ln.lower()
            if "enabled|disabled" in low:
                return [flag, "enabled" if on else "disabled"]
            if "on|off" in low:
                return [flag, "on" if on else "off"]
            break
    return [f"{flag}={'true' if on else 'false'}"]


def _fault_args(flag: str, name: str) -> list[str]:
    if flag in ("--inject-fault", "--fault-inject"):
        return [flag, name]
    if flag in ("--event-sink-capacity", "--sink-capacity"):
        return [flag, "1"]
    return [flag]


def _ev_type(ev: dict[str, Any]) -> str:
    for k in ("eventType", "kind", "type", "action", "op"):
        if isinstance(ev.get(k), str) and ev[k].strip():
            return ev[k].strip().lower()
    return ""


def _aid(ev: dict[str, Any]) -> str | None:
    for c in (ev, ev.get("details"), ev.get("accounting"), ev.get("data")):
        if isinstance(c, dict):
            a = c.get("attemptId") or c.get("activationId")
            if isinstance(a, str) and a:
                return a
            if isinstance(a, dict):
                return json.dumps(a, sort_keys=True)
    return None


def _musd(ev: dict[str, Any]) -> int | None:
    ks = ("microUsd", "actualMicroUsd", "estimateMicroUsd", "settledMicroUsd", "reservedMicroUsd", "amountMicroUsd", "costMicroUsd")
    for c in (ev, ev.get("details"), ev.get("accounting"), ev.get("data")):
        if isinstance(c, dict):
            for k in ks:
                if c.get(k) is not None:
                    v = c[k]
                    assert type(v) is int and v >= 0, f"Invalid micro-USD {k}={v!r}"
                    return v
    return None


def _acct_op(ev: dict[str, Any]) -> str | None:
    parts, has_k = [_ev_type(ev)], False
    for c in (ev, ev.get("details"), ev.get("accounting"), ev.get("data")):
        if isinstance(c, dict):
            if any(k in c for k in ("attemptId", "microUsd", "actualMicroUsd", "estimateMicroUsd")):
                has_k = True
            for k in ("action", "op", "operation", "accountingOp", "status", "verdict"):
                if isinstance(c.get(k), str):
                    parts.append(c[k].lower())
    s = " ".join(parts)
    if "accounting" not in s and not has_k:
        return None
    for tok, op in (("releasebeforesend", "releaseBeforeSend"), ("release_before_send", "releaseBeforeSend"),
                    ("release", "releaseBeforeSend"), ("unknown", "unknown"), ("settle", "settle"), ("reserve", "reserve")):
        if tok in s:
            return op
    return None


def _acct(evs: list[dict[str, Any]]) -> dict[str, list[dict[str, Any]]]:
    out: dict[str, list[dict[str, Any]]] = {"reserve": [], "settle": [], "unknown": [], "releaseBeforeSend": []}
    for e in evs:
        if (op := _acct_op(e)):
            out[op].append(e)
    return out


def _settled(ac: dict[str, list[dict[str, Any]]]) -> dict[str, int]:
    out: dict[str, int] = {}
    for e in ac["settle"]:
        a, v = _aid(e), _musd(e)
        assert a and v is not None, f"Missing attemptId/microUsd: {e}"
        out[a] = v
    return out


def _tr_musd(tr: dict[str, Any]) -> int | None:
    for sk in ("usage", "accounting"):
        sec = tr.get(sk)
        if isinstance(sec, dict):
            for k in ("spentMicroUsd", "settledMicroUsd", "totalMicroUsd", "actualMicroUsd", "microUsd"):
                if sec.get(k) is not None:
                    assert type(sec[k]) is int
                    return sec[k]
    return None


def _budget_fail(res: CliResult, tp: Path | None, ep: Path | None) -> None:
    assert_cli_fail(res, 1, "expected ekBudget")
    blob = f"{res.stdout}\n{res.stderr}".lower()
    ok = any(t in blob for t in ("budget", "ekbudget", "errbudgetexceeded"))
    if not ok and tp and tp.is_file():
        ok = "budget" in tp.read_text(encoding="utf-8").lower()
    if not ok and ep and ep.is_file():
        ok = "budget" in ep.read_text(encoding="utf-8").lower()
    assert ok, f"Missing ekBudget: {res.stderr!r}"


def t1_p2_c5_01(cfg: TargetConfig) -> None:
    evf = _evf(cfg)
    with make_temp_workspace() as ws:
        res, tp, ep = _run(cfg, Path(ws), evf=evf)
        assert_cli_ok(res, "T1-P2-C5-01")
        evs = parse_ndjson(ep)
        assert_ndjson_monotonic_seq(evs, "1.1")
        ac = _acct(evs)
        assert ac["reserve"] and ac["settle"]
        assert {_aid(e) for e in ac["reserve"] if _aid(e)} & set(_settled(ac))
        assert load_json(tp).get("usage", {}).get("requestCount", 0) >= 1


def t1_p2_c5_02(cfg: TargetConfig) -> None:
    evf, runs = _evf(cfg), []
    for _ in range(2):
        with make_temp_workspace() as ws:
            res, tp, ep = _run(cfg, Path(ws), budget="0.50", evf=evf)
            assert_cli_ok(res, "T1-P2-C5-02")
            evs = parse_ndjson(ep)
            assert_ndjson_monotonic_seq(evs, "1.1")
            sig = [(_acct_op(e), _aid(e), _musd(e)) for e in evs if _acct_op(e)]
            assert sig
            runs.append((load_json(tp)["usage"], sig))
    assert runs[0] == runs[1]


def t1_p2_c5_03(cfg: TargetConfig) -> None:
    evf, rf = _evf(cfg), detect_cli_flag(cfg, "run", RES_F)
    with make_temp_workspace() as ws_s:
        ws = Path(ws_s)
        ckpt = ws / "ckpt.json"
        r1, _, ev1 = _run(cfg, ws, "graph_chain_llm.json", tname="t1.json", evf=evf, ev_name="ev1.ndjson", extra=["--checkpoint", str(ckpt)])
        assert_cli_ok(r1, "chain")
        s1 = _settled(_acct(parse_ndjson(ev1)))
        assert len(s1) >= 2
        r2, t2, ev2 = _run(cfg, ws, "graph_chain_llm.json", tname="t2.json", evf=evf, ev_name="ev2.ndjson", extra=[rf, str(ckpt)])
        assert_cli_ok(r2, "resume")
        for aid, amt in _settled(_acct(parse_ndjson(ev2))).items():
            if aid in s1:
                assert amt == s1[aid]
        if (tm := _tr_musd(load_json(t2))) is not None:
            assert tm == sum(s1.values())


def t1_p2_c5_04(cfg: TargetConfig) -> None:
    evf, rf = _evf(cfg), detect_cli_flag(cfg, "run", RET_A_F)
    for on in (True, False):
        with make_temp_workspace() as ws:
            res, _, ep = _run(cfg, Path(ws), evf=evf, extra=_mode_args(cfg, rf, on))
            assert_cli_ok(res, f"retry={on}")
            evs = parse_ndjson(ep)
            assert_ndjson_monotonic_seq(evs, "1.1")
            assert _settled(_acct(evs))


def t1_p2_c5_05(cfg: TargetConfig) -> None:
    evf = _evf(cfg)
    with make_temp_workspace() as ws:
        res, tp, ep = _run(cfg, Path(ws), "graph_fanout_budget.json", evf=evf, extra=["--concurrency", "2"])
        assert_cli_ok(res, "T1-P2-C5-05")
        sm = _settled(_acct(parse_ndjson(ep)))
        tm = _tr_musd(load_json(tp))
        assert len(sm) == 4 and tm is not None and sum(sm.values()) == tm > 0


def t2_p2_c5_01(cfg: TargetConfig) -> None:
    evf = _evf(cfg)
    with make_temp_workspace() as ws:
        res, tp, ep = _run(cfg, Path(ws), "graph_fanout_budget.json", "0.0015", evf=evf, extra=["--concurrency", "4"])
        _budget_fail(res, tp, ep)
        if ep and ep.is_file():
            assert len(_settled(_acct(parse_ndjson(ep)))) < 4


def t2_p2_c5_02(cfg: TargetConfig) -> None:
    evf, ff = _evf(cfg), detect_cli_flag(cfg, "run", TO_F)
    with make_temp_workspace() as ws:
        res, _, ep = _run(cfg, Path(ws), evf=evf, extra=_fault_args(ff, "post_send_timeout"))
        assert_cli_fail(res, 1, "post-send timeout")
        ac = _acct(parse_ndjson(ep))
        u_ids = {_aid(e) for e in ac["unknown"] if _aid(e)}
        assert ac["unknown"] and u_ids and not (u_ids & set(_settled(ac)))


def t2_p2_c5_03(cfg: TargetConfig) -> None:
    evf, ff = _evf(cfg), detect_cli_flag(cfg, "run", LEASE_F)
    with make_temp_workspace() as ws:
        res, tp, ep = _run(cfg, Path(ws), evf=evf, extra=_fault_args(ff, "lease_refused"))
        assert_cli_fail(res, 1, "lease refusal")
        ac = _acct(parse_ndjson(ep))
        assert ac["releaseBeforeSend"] and not ac["settle"]
        if (tm := _tr_musd(load_json(tp))) is not None:
            assert tm == 0


def t2_p2_c5_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        for bad in ("-0.001", "-1.0", "10.0", "15.0", "NaN"):
            res, _, _ = _run(cfg, Path(ws), budget=bad, tname=None)
            assert_usage_err(res, f"--max-budget-eur={bad}")
            assert res.stderr.strip()
        r0, tp0, _ = _run(cfg, Path(ws), budget="0.0", tname="trace_zero.json")
        _budget_fail(r0, tp0, None)


def t2_p2_c5_05(cfg: TargetConfig) -> None:
    evf, rf, ff = _evf(cfg), detect_cli_flag(cfg, "run", RET_A_F), detect_cli_flag(cfg, "run", RET_F)
    with make_temp_workspace() as ws:
        res, tp, ep = _run(cfg, Path(ws), budget="0.0010", evf=evf, extra=_mode_args(cfg, rf, True) + _fault_args(ff, "transport_retry"))
        _budget_fail(res, tp, ep)


def t1_p2_c6_01(cfg: TargetConfig) -> None:
    evf = _evf(cfg)
    with make_temp_workspace() as ws:
        res, _, ep = _run(cfg, Path(ws), tname=None, evf=evf)
        assert_cli_ok(res, "T1-P2-C6-01")
        lines = [ln for ln in ep.read_text(encoding="utf-8").splitlines() if ln.strip()]
        evs = parse_ndjson(ep)
        assert len(evs) == len(lines) and all("seq" in e for e in evs)
        assert_ndjson_monotonic_seq(evs, "1.1")


def t1_p2_c6_02(cfg: TargetConfig) -> None:
    evf = _evf(cfg)
    with make_temp_workspace() as ws:
        res, _, ep = _run(cfg, Path(ws), "graph_timeline_full.json", tname=None, evf=evf)
        assert_cli_ok(res, "T1-P2-C6-02")
        evs = parse_ndjson(ep)
        assert_ndjson_monotonic_seq(evs, "1.1")
        ts, blob = [_ev_type(e) for e in evs], json.dumps(evs).lower()
        assert any("start" in t for t in ts) and any("end" in t for t in ts) and any("step" in t for t in ts)
        assert any("activation" in t or "node_start" in t for t in ts)
        assert any("llm" in t for t in ts) and "arch_llm" in blob
        assert any("tool" in t for t in ts) and "dev_file_list" in blob
        assert ("barrier" in blob or "merge" in blob) and extract_error_records(evs)


def t1_p2_c6_03(cfg: TargetConfig) -> None:
    evf = _evf(cfg)
    with make_temp_workspace() as ws:
        res, tp, ep = _run(cfg, Path(ws), evf=evf)
        assert_cli_ok(res, "T1-P2-C6-03")
        ac = _acct(parse_ndjson(ep))
        assert ac["reserve"] and ac["settle"]
        if (tm := _tr_musd(load_json(tp))) is not None:
            assert sum(_settled(ac).values()) == tm
        assert_cli_ok(run_orch(cfg, ["inspect", str(ep)], cwd=ws), "inspect NDJSON")


def t1_p2_c6_04(cfg: TargetConfig) -> None:
    evf = _evf(cfg)
    with make_temp_workspace() as ws:
        res, tp, ep = _run(cfg, Path(ws), "graph_timeline_full.json", evf=evf)
        assert_cli_ok(res, "T1-P2-C6-04")
        tr, evs = load_json(tp), parse_ndjson(ep)
        blob = json.dumps(evs)
        assert tr["graphId"] in blob and tr["runId"] in blob
        assert len(extract_error_records(evs)) >= len(extract_error_records(tr)) >= 1
        for nid in ("arch_llm", "tool_ok", "tool_fail", "recover_tool", "worker_a", "worker_b", "barrier_merge"):
            assert nid in blob


def t1_p2_c6_05(cfg: TargetConfig) -> None:
    evf, streams = _evf(cfg), []
    for _ in range(2):
        with make_temp_workspace() as ws:
            res, _, ep = _run(cfg, Path(ws), tname=None, evf=evf, extra=["--prompt", "Deterministic NDJSON"])
            assert_cli_ok(res, "T1-P2-C6-05")
            evs = parse_ndjson(ep)
            assert_ndjson_monotonic_seq(evs, "1.1")
            streams.append(evs)
    assert len(streams[0]) == len(streams[1])
    for a, b in zip(streams[0], streams[1]):
        assert (_ev_type(a), a.get("seq"), a.get("nodeId"), a.get("step")) == (_ev_type(b), b.get("seq"), b.get("nodeId"), b.get("step"))


def _bad_ndjson(cfg: TargetConfig, fname: str, ver: bool = False) -> None:
    with make_temp_workspace() as ws_s:
        ws = Path(ws_s)
        ok = shutil.copy2(FX / "events_valid_1_1.ndjson", ws / "ok_stream.ndjson")
        assert_cli_ok(run_orch(cfg, ["inspect", str(ok)], cwd=ws), "inspect valid 1.1 NDJSON")
        bad = shutil.copy2(FX / fname, ws / "stream.ndjson")
        for args in (["inspect", str(bad)], ["inspect", str(bad), "--json"]):
            res = run_orch(cfg, args, cwd=ws)
            assert_cli_fail(res, 1, fname)
            assert res.stderr.strip()
            if ver:
                assert any(t in res.stderr.lower() for t in ("schemaversion", "1.2", "unsupported")), res.stderr


def t2_p2_c6_01(cfg: TargetConfig) -> None:
    _bad_ndjson(cfg, "events_bad_version.ndjson", ver=True)


def t2_p2_c6_02(cfg: TargetConfig) -> None:
    evf, sf = _evf(cfg), detect_cli_flag(cfg, "run", SAT_F)
    with make_temp_workspace() as ws:
        res, tp, ep = _run(cfg, Path(ws), "graph_timeline_full.json", evf=evf, extra=_fault_args(sf, "event_sink_saturation"))
        assert not res.timed_out
        if res.returncode != 0:
            assert_cli_fail(res, 1, "saturation")
            assert res.stderr.strip()
        else:
            assert len(extract_error_records(parse_ndjson(ep))) >= len(extract_error_records(load_json(tp)))


def t2_p2_c6_03(cfg: TargetConfig) -> None:
    _bad_ndjson(cfg, "events_truncated.ndjson")


def t2_p2_c6_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws_s:
        ws = Path(ws_s)
        gp, rd = _setup(ws, "graph_bad_mkinfo.json")
        vr = run_orch(cfg, ["validate", str(gp), "--roles", str(rd)], cwd=ws)
        assert_cli_fail(vr, 1, "validate mkInfo 1.1")
        assert "mkinfo" in vr.stderr.lower() or "spec 5.4" in vr.stderr.lower(), vr.stderr
        assert_cli_fail(run_orch(cfg, ["run", str(gp), "--roles", str(rd), "--mode", "mock"], cwd=ws), 1, "run mkInfo 1.1")


def t2_p2_c6_05(cfg: TargetConfig) -> None:
    evf = _evf(cfg)
    with make_temp_workspace() as ws_s:
        ws = Path(ws_s)
        gp, rd = _setup(ws, "graph_seq_llm.json")
        r1 = run_orch(cfg, ["run", str(gp), "--roles", str(rd), "--mode", "mock", evf, str(ws / "no_dir" / "ev.ndjson")], cwd=ws)
        assert_cli_fail(r1, 1, "missing events dir")
        assert r1.stderr.strip()
        if os.geteuid() != 0:
            ro = ws / "ro_dir"
            ro.mkdir()
            ro.chmod(0o555)
            try:
                r2 = run_orch(cfg, ["run", str(gp), "--roles", str(rd), "--mode", "mock", evf, str(ro / "ev.ndjson")], cwd=ws)
                assert_cli_fail(r2, 1, "ro events dir")
                assert r2.stderr.strip()
            finally:
                ro.chmod(0o755)


_C5, _C6 = "C5 Accounting", "C6 Events"
_SPECS = [
    ("T1-P2-C5-01", 1, _C5, "AccountingSink reserve->settle micro-USD lifecycle", t1_p2_c5_01),
    ("T1-P2-C5-02", 1, _C5, "BudgetTracker EUR cap deterministic micro-USD conversion", t1_p2_c5_02),
    ("T1-P2-C5-03", 1, _C5, "Idempotent AccountingSink writes on same AttemptId across resume", t1_p2_c5_03),
    ("T1-P2-C5-04", 1, _C5, "Transport retry accounting mode enabled vs disabled", t1_p2_c5_04),
    ("T1-P2-C5-05", 1, _C5, "Settled AttemptId micro-USD sum matches run usage total", t1_p2_c5_05),
    ("T2-P2-C5-01", 2, _C5, "Concurrent branches near micro-USD ceiling enforce ekBudget", t2_p2_c5_01),
    ("T2-P2-C5-02", 2, _C5, "Post-send timeout records markUnknown distinct from 0 settled", t2_p2_c5_02),
    ("T2-P2-C5-03", 2, _C5, "Pre-send lease refusal invokes releaseBeforeSend with 0 settled", t2_p2_c5_03),
    ("T2-P2-C5-04", 2, _C5, "Invalid --max-budget-eur rejects exit 2; 0.0 fails closed ekBudget", t2_p2_c5_04),
    ("T2-P2-C5-05", 2, _C5, "Transport retry overrun under budget cap fails closed ekBudget", t2_p2_c5_05),
    ("T1-P2-C6-01", 1, _C6, "NDJSON EventSink emits valid 1.1 JSON lines with monotonic seq", t1_p2_c6_01),
    ("T1-P2-C6-02", 1, _C6, "Full timeline reconstruction from NDJSON alone (AC6.1)", t1_p2_c6_02),
    ("T1-P2-C6-03", 1, _C6, "NDJSON records AccountingSink observations without altering totals", t1_p2_c6_03),
    ("T1-P2-C6-04", 1, _C6, "1:1 consistency between TraceFile and NDJSON stream", t1_p2_c6_04),
    ("T1-P2-C6-05", 1, _C6, "Deterministic NDJSON event sequence across identical mock runs", t1_p2_c6_05),
    ("T2-P2-C6-01", 2, _C6, "Consumer rejects NDJSON with unknown schemaVersion 1.2 (ekVersion)", t2_p2_c6_01),
    ("T2-P2-C6-02", 2, _C6, "Simulated EventSink saturation bounded wait or fail-closed", t2_p2_c6_02),
    ("T2-P2-C6-03", 2, _C6, "Truncated/malformed NDJSON line rejected fail-closed", t2_p2_c6_03),
    ("T2-P2-C6-04", 2, _C6, "mkInfo routed onto channel/edge in 1.1 graph rejected at validate", t2_p2_c6_04),
    ("T2-P2-C6-05", 2, _C6, "Unwritable --events destination directory fails closed exit 1", t2_p2_c6_05),
]


def get_cases() -> list[TestCase]:
    return [TestCase(*s) for s in _SPECS]
