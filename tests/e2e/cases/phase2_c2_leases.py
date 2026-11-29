"""Phase 2 C2 Atomic Activation Lease & Epoch E2E tests (10 opaque-box cases)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import time

sys.dont_write_bytecode = True

from harness import TargetConfig, TestCase, load_json, make_temp_workspace, sanitized_env
from phase2_helpers import (
    PHASE2_FIXTURES_DIR,
    assert_cli_fail,
    assert_cli_ok,
    detect_cli_flag,
    parse_json_stdout,
    run_orch,
)

AREA = "C2 Lease"
C2 = PHASE2_FIXTURES_DIR / "c2_leases"
ROLES = C2 / "roles"
G_LLM, G_FAN, G_TOOL = C2 / "graph_single_llm.json", C2 / "graph_fanout_3.json", C2 / "graph_tool_worker.json"


def _flags(t: TargetConfig) -> tuple[str, str, str]:
    return (
        detect_cli_flag(t, "run", ("--store-dir", "--store", "--lease-store")),
        detect_cli_flag(t, "run", ("--run-id",)),
        detect_cli_flag(t, "run", ("--lease-ttl-ms", "--lease-ttl")),
    )


def _opt_flag(t: TargetConfig, cands: tuple[str, ...]) -> str | None:
    r = run_orch(t, ["run", "--help"])
    txt = f"{r.stdout}\n{r.stderr}"
    return None if (r.timed_out or r.returncode != 0) else next((c for c in cands if c in txt), None)


def _leases(sdir: Path) -> list[Path]:
    return sorted(p for p in sdir.rglob("*.json") if p.is_file() and not p.name.startswith(".nimgraph_tmp_")) if sdir.is_dir() else []


def _wait(cond_fn, msg: str, timeout_s: float = 5.0):
    dl = time.monotonic() + timeout_s
    while time.monotonic() < dl:
        val = cond_fn()
        if val:
            return val
        time.sleep(0.015)
    raise AssertionError(f"Timed out: {msg}")


def _spawn(t: TargetConfig, args: list[str], cwd: Path) -> subprocess.Popen[bytes]:
    return subprocess.Popen(list(t.primary_cmd) + args, cwd=str(cwd), env=sanitized_env(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def _finish(p: subprocess.Popen[bytes]) -> tuple[int, str, str]:
    ob, eb = p.communicate(timeout=15.0)
    return p.returncode, ob.decode("utf-8", errors="replace"), eb.decode("utf-8", errors="replace")


def _kill(p: subprocess.Popen[bytes]) -> None:
    if p.poll() is None:
        p.kill()
    p.wait(timeout=5.0)


def _epochs(obj: object) -> list[int]:
    if isinstance(obj, dict):
        ep = obj.get("epoch")
        cur = [ep] if isinstance(ep, int) and not isinstance(ep, bool) else []
        for v in obj.values():
            cur.extend(_epochs(v))
        return cur
    return [e for v in obj for e in _epochs(v)] if isinstance(obj, list) else []


def _targs(fl: tuple[str, str, str], sdir: Path, rid: str, ttl: int, ws: Path, extra: list[str] | None = None) -> list[str]:
    return ["run", str(G_TOOL), fl[0], str(sdir), fl[1], rid, fl[2], str(ttl), "--workspace", str(ws), "--allow-shell", *(extra or [])]


def _check_released(sdir: Path) -> None:
    for p in _leases(sdir):
        d = load_json(p)
        if "activationId" in d or "expiresAtMs" in d:
            assert d.get("released") is True or str(d.get("status", "")).lower() == "released", d


def _check_canon_lease(raw: str, d: dict, rid: str, nid: str) -> None:
    assert d.get("schemaVersion") == "1.1" and list(d.keys()) == sorted(d.keys()), raw
    act = d.get("activationId")
    assert isinstance(act, dict) and list(act.keys()) == sorted(act.keys()), act
    assert act.get("runId") == rid and act.get("nodeId") == nid and isinstance(act.get("branch"), str), act
    for k, lo in (("attempt", 0), ("epoch", 1), ("acquiredAtMs", 0), ("expiresAtMs", 1)):
        v = act[k] if k == "attempt" else d.get(k)
        assert isinstance(v, int) and not isinstance(v, bool) and v >= lo, d
    assert d["expiresAtMs"] > d["acquiredAtMs"]


def _check_stale(err: str, tp: Path, forbidden: str) -> None:
    txt = f"{err}\n{tp.read_text(encoding='utf-8') if tp.is_file() else ''}"
    assert "errStaleEpoch" in txt and "stale" in txt.lower(), txt
    if tp.is_file():
        assert forbidden not in json.dumps(load_json(tp).get("finalState", {}).get("slots", {}))


def t1_p2_c2_01_lease_acquire_release(t: TargetConfig) -> None:
    sf, rf, tf = _flags(t)
    with make_temp_workspace() as ws_s:
        ws, sdir = Path(ws_s), Path(ws_s) / "store"
        t1, t2 = ws / "t1.json", ws / "t2.json"
        base = ["run", str(G_LLM), "--roles", str(ROLES), "--mode", "mock", sf, str(sdir), rf, "run-c2-01", tf, "5000"]
        assert_cli_ok(run_orch(t, base + ["--prompt", "lease check", "--trace", str(t1)], cwd=ws), "T1-P2-C2-01")
        doc = load_json(t1)
        assert doc.get("schemaVersion") == "1.1" and doc.get("status") == "ok" and doc.get("usage", {}).get("requestCount") == 1
        eps = _epochs(doc)
        assert not eps or 1 in eps, eps
        _check_released(sdir)
        assert_cli_ok(run_orch(t, base + ["--prompt", "re-run", "--trace", str(t2)], cwd=ws), "T1-P2-C2-01 re-run")


def t1_p2_c2_02_fanout_distinct_leases(t: TargetConfig) -> None:
    sf, rf, tf = _flags(t)
    with make_temp_workspace() as ws_s:
        ws, sdir, tp = Path(ws_s), Path(ws_s) / "store", Path(ws_s) / "fan.json"
        res = assert_cli_ok(run_orch(t, ["run", str(G_FAN), "--roles", str(ROLES), "--mode", "mock", "--prompt", "fanout", "--concurrency", "3", sf, str(sdir), rf, "run-c2-02", tf, "5000", "--trace", str(tp)], cwd=ws))
        doc = load_json(tp)
        assert doc.get("status") == "ok" and doc.get("usage", {}).get("requestCount") == 3
        slots = doc.get("finalState", {}).get("slots", {})
        for k in ("branch_a", "branch_b", "branch_c", "merged_branches"):
            assert slots.get(k) not in (None, ""), k
        assert "errLeaseRefused" not in f"{res.stderr}\n{tp.read_text(encoding='utf-8')}"
        _check_released(sdir)


def t1_p2_c2_03_expired_lease_reacquired(t: TargetConfig) -> None:
    fl = _flags(t)
    clk, rsm = _opt_flag(t, ("--clock-ms", "--sim-clock-ms", "--now-ms")), _opt_flag(t, ("--resume", "--resume-from"))
    with make_temp_workspace() as ws_s:
        ws, sdir = Path(ws_s), Path(ws_s) / "store"
        t1, t2, ck = ws / "t1.json", ws / "t2.json", ws / "ckpt.json"
        (ws / "worker.py").write_text("import pathlib, time\nif pathlib.Path('fast.flag').exists():\n  pathlib.Path('p2.flag').write_text('1'); time.sleep(0.35); print('ok')\nelse:\n  pathlib.Path('p1.flag').write_text('1'); time.sleep(3.0)\n", encoding="utf-8")
        p1 = _spawn(t, _targs(fl, sdir, "run-c2-03", 120, ws, ["--checkpoint", str(ck), "--trace", str(t1)] + ([clk, "1000"] if clk else [])), ws)
        try:
            _wait((ws / "p1.flag").is_file, "p1.flag")
            ls = [load_json(p) for p in _wait(lambda: _leases(sdir), "p1 lease") if "expiresAtMs" in load_json(p)]
            assert ls and all(d.get("epoch") == 1 for d in ls)
            max_exp = max(int(d["expiresAtMs"]) for d in ls)
        finally:
            _kill(p1)
        time.sleep(0.25)
        (ws / "fast.flag").write_text("1", encoding="utf-8")
        ex2 = ["--trace", str(t2)] + ([clk, str(max_exp + 500)] if clk else []) + ([rsm, str(ck)] if rsm and ck.is_file() else [])
        p2 = _spawn(t, _targs(fl, sdir, "run-c2-03", 5000, ws, ex2), ws)
        try:
            _wait((ws / "p2.flag").is_file, "p2.flag")
            snap = [e for p in _leases(sdir) for e in _epochs(load_json(p))]
            rc2, o2, e2 = _finish(p2)
        finally:
            _kill(p2)
        assert rc2 == 0, f"rc={rc2}\n{o2}\n{e2}"
        all_eps = snap + [e for p in _leases(sdir) for e in _epochs(load_json(p))] + _epochs(load_json(t2))
        assert any(e >= 2 for e in all_eps), all_eps


def t1_p2_c2_04_canonical_lease_json(t: TargetConfig) -> None:
    fl = _flags(t)
    with make_temp_workspace() as ws_s:
        ws, sdir, tp = Path(ws_s), Path(ws_s) / "store", Path(ws_s) / "t.json"
        (ws / "worker.py").write_text("import pathlib, time\npathlib.Path('go.flag').write_text('1'); time.sleep(0.45); print('ok')\n", encoding="utf-8")
        p = _spawn(t, _targs(fl, sdir, "run-c2-04", 5000, ws, ["--trace", str(tp)]), ws)
        try:
            _wait((ws / "go.flag").is_file, "go.flag")
            n = 0
            for lp in _wait(lambda: _leases(sdir), "lease json"):
                raw = lp.read_text(encoding="utf-8")
                d = json.loads(raw)
                if "activationId" in d:
                    _check_canon_lease(raw, d, "run-c2-04", "worker")
                    n += 1
            assert n >= 1, "No Lease artifact"
            rc, o, e = _finish(p)
        finally:
            _kill(p)
        assert rc == 0, f"rc={rc}\n{o}\n{e}"


def t1_p2_c2_05_deterministic_replay(t: TargetConfig) -> None:
    sf, rf, tf = _flags(t)
    with make_temp_workspace() as ws_s:
        ws = Path(ws_s)
        tc, tl = ws / "tc.json", ws / "tl.json"
        base = ["run", str(G_LLM), "--roles", str(ROLES), "--mode", "mock", "--prompt", "replay check", rf, "run-c2-05", tf, "5000"]
        assert_cli_ok(run_orch(t, base + [sf, str(ws / "s1"), "--trace", str(tc)], cwd=ws))
        assert_cli_ok(run_orch(t, base + [sf, str(ws / "s2"), "--trace", str(tl)], cwd=ws))
        rj = parse_json_stdout(assert_cli_ok(run_orch(t, ["replay", str(tl), "--json"], cwd=ws)))
        cd, ld = load_json(tc), load_json(tl)
        assert rj.get("finalState") == cd.get("finalState") and ld.get("deltas") == cd.get("deltas")
        assert assert_cli_ok(run_orch(t, ["replay", str(tc), "--no-color"], cwd=ws)).stdout == assert_cli_ok(run_orch(t, ["replay", str(tl), "--no-color"], cwd=ws)).stdout


def t2_p2_c2_01_concurrent_dual_collision(t: TargetConfig) -> None:
    fl = _flags(t)
    with make_temp_workspace() as ws_s:
        ws, sdir, t1, t2 = Path(ws_s), Path(ws_s) / "store", Path(ws_s) / "t1.json", Path(ws_s) / "t2.json"
        (ws / "worker.py").write_text("import pathlib, time\nwith pathlib.Path('calls.log').open('a') as f: f.write('1\\n')\npathlib.Path('go.flag').write_text('1'); time.sleep(0.7); print('win')\n", encoding="utf-8")
        p1 = _spawn(t, _targs(fl, sdir, "run-c2-coll", 5000, ws, ["--trace", str(t1)]), ws)
        try:
            _wait((ws / "go.flag").is_file, "go.flag")
            _wait(lambda: _leases(sdir), "active lease")
            r2 = run_orch(t, _targs(fl, sdir, "run-c2-coll", 5000, ws, ["--trace", str(t2)]), cwd=ws)
            rc1, o1, e1 = _finish(p1)
        finally:
            _kill(p1)
        assert len((ws / "calls.log").read_text(encoding="utf-8").splitlines()) == 1
        assert rc1 == 0, f"rc={rc1}\n{o1}\n{e1}"
        assert_cli_fail(r2, expected_rc=1, msg="T2-P2-C2-01")
        assert "errLeaseRefused" in f"{r2.stderr}\n{t2.read_text(encoding='utf-8') if t2.is_file() else ''}"


def t2_p2_c2_02_stale_epoch_rejected_on_publish(t: TargetConfig) -> None:
    fl = _flags(t)
    clk = _opt_flag(t, ("--clock-ms", "--sim-clock-ms", "--now-ms"))
    with make_temp_workspace() as ws_s:
        ws, sdir, t1, t2 = Path(ws_s), Path(ws_s) / "store", Path(ws_s) / "t1.json", Path(ws_s) / "t2.json"
        (ws / "worker.py").write_text("import pathlib, time\nif pathlib.Path('fast.flag').exists(): print('fresh_epoch_payload')\nelse: pathlib.Path('p1.flag').write_text('1'); time.sleep(0.65); print('stale_epoch_payload')\n", encoding="utf-8")
        p1 = _spawn(t, _targs(fl, sdir, "run-c2-stale", 150, ws, ["--trace", str(t1)] + ([clk, "1000"] if clk else [])), ws)
        try:
            _wait((ws / "p1.flag").is_file, "p1.flag")
            max_exp = max(int(load_json(p)["expiresAtMs"]) for p in _wait(lambda: _leases(sdir), "p1 lease") if "expiresAtMs" in load_json(p))
            time.sleep(0.25)
            (ws / "fast.flag").write_text("1", encoding="utf-8")
            ex2 = ["--trace", str(t2)] + ([clk, str(max_exp + 500)] if clk else [])
            assert_cli_ok(run_orch(t, _targs(fl, sdir, "run-c2-stale", 5000, ws, ex2), cwd=ws))
            rc1, _, err1 = _finish(p1)
        finally:
            _kill(p1)
        assert "fresh_epoch_payload" in json.dumps(load_json(t2).get("finalState", {}))
        assert rc1 == 1
        _check_stale(err1, t1, "stale_epoch_payload")


def t2_p2_c2_03_inflight_exceeding_ttl_not_aborted(t: TargetConfig) -> None:
    fl = _flags(t)
    with make_temp_workspace() as ws_s:
        ws, sdir, tp = Path(ws_s), Path(ws_s) / "store", Path(ws_s) / "trace.json"
        (ws / "worker.py").write_text("import pathlib, time\np = pathlib.Path('inflight.log'); p.write_text('started\\n'); time.sleep(0.35)\np.write_text(p.read_text() + 'finished\\n'); print('late_ttl_result')\n", encoding="utf-8")
        res = run_orch(t, _targs(fl, sdir, "run-c2-ttl", 100, ws, ["--trace", str(tp)]), cwd=ws)
        log = (ws / "inflight.log").read_text(encoding="utf-8") if (ws / "inflight.log").is_file() else ""
        assert "started" in log and "finished" in log, f"Aborted mid-flight: {log!r}"
        assert_cli_fail(res, expected_rc=1, msg="T2-P2-C2-03")
        _check_stale(res.stderr, tp, "late_ttl_result")


def t2_p2_c2_04_corrupt_forged_lease_fail_closed(t: TargetConfig) -> None:
    fl = _flags(t)
    with make_temp_workspace() as ws_s:
        ws, sdir = Path(ws_s), Path(ws_s) / "store"
        (ws / "worker.py").write_text("import pathlib, time\npathlib.Path('go.flag').write_text('1'); time.sleep(1.5)\n", encoding="utf-8")
        p1 = _spawn(t, _targs(fl, sdir, "run-c2-corrupt", 5000, ws), ws)
        try:
            _wait((ws / "go.flag").is_file, "go.flag")
            lps = [p for p in _wait(lambda: _leases(sdir), "lease") if "activationId" in load_json(p)]
            assert lps
            lp, valid = lps[0], load_json(lps[0])
        finally:
            _kill(p1)
        (ws / "worker.py").write_text("import pathlib\npathlib.Path('calls.log').write_text('BAD\\n')\n", encoding="utf-8")
        bad_ep, no_act = {**valid, "epoch": 0}, {k: v for k, v in valid.items() if k != "activationId"}
        for idx, raw in enumerate((json.dumps(bad_ep, sort_keys=True), json.dumps(no_act, sort_keys=True), "{CORRUPT")):
            lp.write_text(raw, encoding="utf-8")
            assert_cli_fail(run_orch(t, _targs(fl, sdir, "run-c2-corrupt", 5000, ws), cwd=ws), expected_rc=1, msg=f"case {idx}")
            assert not (ws / "calls.log").exists()


def t2_p2_c2_05_readonly_store_fail_closed(t: TargetConfig) -> None:
    fl = _flags(t)
    with make_temp_workspace() as ws_s:
        ws, sdir, tp = Path(ws_s), Path(ws_s) / "ro_store", Path(ws_s) / "trace.json"
        sdir.mkdir(parents=True, exist_ok=True)
        (ws / "worker.py").write_text("import pathlib\npathlib.Path('calls.log').write_text('BAD\\n')\n", encoding="utf-8")
        os.chmod(sdir, 0o555)
        try:
            res = run_orch(t, _targs(fl, sdir, "run-c2-ro", 5000, ws, ["--trace", str(tp)]), cwd=ws)
        finally:
            os.chmod(sdir, 0o755)
        assert_cli_fail(res, expected_rc=1, msg="T2-P2-C2-05")
        assert not (ws / "calls.log").exists() and (res.stderr.strip() or tp.is_file())


def get_cases() -> list[TestCase]:
    return [
        TestCase("T1-P2-C2-01", 1, AREA, "Lease acquired (epoch 1) and released cleanly", t1_p2_c2_01_lease_acquire_release),
        TestCase("T1-P2-C2-02", 1, AREA, "Fan-out 3 distinct activations acquire independent leases", t1_p2_c2_02_fanout_distinct_leases),
        TestCase("T1-P2-C2-03", 1, AREA, "Expired lease reacquired on resume with epoch >= 2", t1_p2_c2_03_expired_lease_reacquired),
        TestCase("T1-P2-C2-04", 1, AREA, "Persisted Store lease JSON conforms to 1.1 canonical format", t1_p2_c2_04_canonical_lease_json),
        TestCase("T1-P2-C2-05", 1, AREA, "Deterministic orch replay of lease-protected run", t1_p2_c2_05_deterministic_replay),
        TestCase("T2-P2-C2-01", 2, AREA, "Concurrent dual CLI collision refuses loser pre-effect", t2_p2_c2_01_concurrent_dual_collision),
        TestCase("T2-P2-C2-02", 2, AREA, "Late result with stale epoch rejected on publish (ekStale)", t2_p2_c2_02_stale_epoch_rejected_on_publish),
        TestCase("T2-P2-C2-03", 2, AREA, "In-flight external call exceeding TTL not aborted; rejected at publish", t2_p2_c2_03_inflight_exceeding_ttl_not_aborted),
        TestCase("T2-P2-C2-04", 2, AREA, "Corrupt or forged Lease JSON in Store fails closed", t2_p2_c2_04_corrupt_forged_lease_fail_closed),
        TestCase("T2-P2-C2-05", 2, AREA, "Read-only Store directory fails closed pre-effect", t2_p2_c2_05_readonly_store_fail_closed),
    ]
