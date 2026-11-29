"""Phase 2 E2E Tier 3 Pairwise (18) & Tier 4 Scenarios (8) tests (SPEC2 C1-C12)."""
from __future__ import annotations

import contextlib
import json
from pathlib import Path
import re
import subprocess
import sys
import time

sys.dont_write_bytecode = True

from harness import (
    REPO_ROOT, TargetConfig, TestCase, assert_juxtaposed_layout, assert_no_ansi,
    load_json, make_temp_workspace, sanitized_env, seed_docs_workspace, seed_sqlite_db, write_json,
)
from phase2_helpers import (
    assert_cli_fail, assert_cli_ok, assert_ndjson_monotonic_seq, detect_cli_flag,
    extract_error_records, load_phase2_fixture, parse_ndjson, run_orch,
    run_repo_cmd, run_secondary, write_phase2_graph,
)

_CACHE: dict[str, dict] = {}
EX = REPO_ROOT / "examples" / "spec"


def _fx(n: str) -> dict:
    if n not in _CACHE:
        _CACHE[n] = load_phase2_fixture("t3_t4_scenarios", n)
    return _CACHE[n]


def _roles(ws: Path, bundle: str = "roles_v11.json") -> Path:
    d = ws / "roles"
    d.mkdir(parents=True, exist_ok=True)
    for k, v in _fx(bundle).items():
        write_json(d / f"{k}.json", v)
    return d


class _W:
    def __init__(self, cfg: TargetConfig, wp: Path, rd: Path, gp: Path, b: dict):
        self.cfg, self.wp, self.rd, self.gp, self.b = cfg, wp, rd, gp, b

    def p(self, rel: str) -> Path:
        return self.wp / rel

    def w(self, rel: str, data: dict) -> str:
        return str(write_phase2_graph(self.wp, rel, data))

    def j(self, rel: str, msg: str = "") -> dict:
        fp = self.wp / rel
        assert fp.is_file(), f"Missing artifact {rel}: {msg}"
        return load_json(fp)

    def slots(self, rel: str = "tr.json") -> dict:
        return self.j(rel)["finalState"]["slots"]

    def fl(self, key: str) -> str:
        return detect_cli_flag(self.cfg, "run", _fx("manifest.json")["flags"][key])

    def ev(self, *rels: str) -> str:
        out: list[str] = []
        for rel in rels:
            evs = parse_ndjson(self.wp / rel)
            assert_ndjson_monotonic_seq(evs)
            out.extend(json.dumps(e, sort_keys=True) for e in evs)
        return "\n".join(out).lower()

    def args(self, ex: list[str] | None = None, mode: str = "mock", gp: str | None = None, **kw: str | None) -> list[str]:
        a = ["run", gp or str(self.gp), "--mode", mode, "--roles", str(self.rd)]
        lit = {"rep": "--replay-file", "tr": "--trace", "ck": "--checkpoint"}
        dyn = {"st": "store", "rid": "run_id", "ttl": "ttl", "res": "resume", "ev": "events", "hum": "human", "flt": "fault", "clk": "clock", "nim": "nim"}
        for k, v in kw.items():
            if v is None:
                continue
            flag = lit[k] if k in lit else self.fl(dyn[k])
            a.extend([flag, v if k in ("rid", "ttl", "flt", "clk", "nim") else str(self.wp / v)])
        return a + (ex or [])

    def r(self, ex: list[str] | None = None, mode: str = "mock", rc: int | None = 0, gp: str | None = None, pty: bool = False, **kw: str | None):
        res = run_orch(self.cfg, self.args(ex, mode, gp, **kw), cwd=self.wp, use_pty=pty)
        if rc == 0:
            assert_cli_ok(res)
        elif rc is not None:
            assert_cli_fail(res, rc)
        return res

    def p2(self, a1: list[str], a2: list[str], wait_lease: Path | None = None) -> tuple[int, int]:
        env = sanitized_env()
        p1 = subprocess.Popen(list(self.cfg.primary_cmd) + a1, cwd=self.wp, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if wait_lease is not None:
            dl = time.monotonic() + 5.0
            while time.monotonic() < dl and not any(wait_lease.rglob("*.json")):
                if p1.poll() is not None:
                    break
                time.sleep(0.005)
        p2 = subprocess.Popen(list(self.cfg.primary_cmd) + a2, cwd=self.wp, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        p1.communicate(timeout=20)
        p2.communicate(timeout=20)
        return p1.returncode, p2.returncode


def _hum(nid: str, pl: dict) -> dict:
    return {"schemaVersion": "1.1", "runId": "cli-run", "nodeId": nid, "payload": pl}


def _use_nimagent(c: _W) -> None:
    hr = assert_cli_ok(run_orch(c.cfg, ["run", "--help"], cwd=c.wp), "run --help")
    if any(tok in f"{hr.stdout}\n{hr.stderr}" for tok in ("--adapter", "--nimagent-adapter", "--nimagent-mock")):
        return
    out = c.p("orch_nimagent")
    res = run_repo_cmd(["nim", "c", "-d:nimgraphNimagent", "--path:src", f"--nimcache:{c.p('nc_adp')}", f"-o:{out}", "src/cli/orch.nim"], timeout=120.0)
    assert res.returncode == 0 and "Warning:" not in f"{res.stdout}\n{res.stderr}", res.stderr
    c.cfg = TargetConfig(primary_cmd=(str(out),), secondary_cmd=None, is_self_test=False)


@contextlib.contextmanager
def _ws(cfg: TargetConfig, bn: str, gk: str, rb: str = "roles_v11.json"):
    with make_temp_workspace() as ws:
        wp, b = Path(ws), _fx(bn)
        yield _W(cfg, wp, _roles(wp, rb), write_phase2_graph(wp, "g.json", b[gk]), b)


def t3_01(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c1_c2") as c:
        c.w("rb.json", c.b["replay_c1_invalid"]); c.w("ro.json", c.b["replay_c1_valid"]); c.p("s").mkdir()
        c.r(mode="replay", rc=1, rep="rb.json", st="s", rid="r1", tr="t1.json", ev="e1.ndjson")
        assert "errpayloadcontract" in c.ev("e1.ndjson")
        c.r(mode="replay", rc=0, rep="ro.json", st="s", rid="r1", tr="t2.json")


def t3_02(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c1_c7_quorum") as c:
        c.w("r.json", c.b["replay_c1_c7_quorum"])
        c.r(["--concurrency", "3"], "replay", 0, rep="r.json", tr="tr.json")
        tr = c.j("tr.json")
        assert "errpayloadcontract" in json.dumps(extract_error_records(tr)).lower()
        m = str(tr["finalState"]["slots"].get("merged", ""))
        assert "branch2 ok" in m and "branch3 ok" in m and "invalid_field" not in m


def t3_03(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c1_c9") as c:
        c.w("r.json", _fx("graphs_t3_b.json")["replay_summary_valid"])
        c.w("h.json", _hum("human_gate", {"approved": True, "ticket": "REL-42"}))
        p1 = c.r(["--json"], "replay", None, rep="r.json", ck="c.json")
        assert "waiting" in p1.stdout.lower() or c.j("c.json", p1.stderr).get("status") == "waiting"
        c.r(mode="replay", rc=0, rep="r.json", res="c.json", hum="h.json", tr="tr.json")
        assert_cli_ok(run_orch(cfg, ["replay", str(c.p("tr.json")), "--no-color"], cwd=c.wp))


def t3_04(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c1_c10") as c:
        b2 = _fx("graphs_t3_b.json")
        c.w("ro.json", b2["replay_c1_c10_pass"]); c.w("rb.json", b2["replay_c1_c10_fail"])
        c.r(mode="replay", rc=0, rep="ro.json")
        assert c.p("high.txt").is_file() and not c.p("err_contract.txt").exists()
        c.r(mode="replay", rc=0, rep="rb.json", tr="tb.json")
        assert c.p("err_contract.txt").is_file() and "errpayloadcontract" in json.dumps(c.j("tb.json")).lower()


def t3_05(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c2_c4_chain") as c:
        c.p("s").mkdir()
        p1 = c.r(rc=None, st="s", rid="r5", ttl="50", flt="pre_publish:step2", ck="c.json")
        assert c.j("c.json", p1.stderr)["schemaVersion"] == "1.1"
        c.r(rc=0, st="s", rid="r5", ttl="50", clk="200", res="c.json", ev="e.ndjson")
        c.ev("e.ndjson")
        c.r(rc=1, st="s", rid="r5", flt="stale_publish:epoch=1", res="c.json", ev="es.ndjson")
        assert "stale" in c.ev("es.ndjson")


def t3_06(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c2_c5_fan") as c:
        c.p("s").mkdir()
        a1 = c.args(["--max-budget-eur", "1.0"], st="s", rid="r6", ttl="5000", flt="slow_provider:300", tr="t1.json", ev="e1.ndjson")
        a2 = c.args(["--max-budget-eur", "1.0"], st="s", rid="r6", ttl="5000", tr="t2.json", ev="e2.ndjson")
        rc1, rc2 = c.p2(a1, a2, wait_lease=c.p("s"))
        assert sorted([rc1, rc2]) == [0, 1]
        txt = c.ev("e1.ndjson", "e2.ndjson")
        assert "errleaserefused" in txt and "releasebeforesend" in txt
        assert c.j("t1.json" if rc1 == 0 else "t2.json")["usage"]["requestCount"] == 1


def t3_07(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c2_c4_chain") as c:
        c.p("s").mkdir()
        c.r(rc=None, st="s", rid="r7", ttl="40", flt="pre_publish:step1", ck="c.json", ev="e1.ndjson")
        c.r(rc=None, st="s", rid="r7", ttl="40", clk="150", res="c.json", ev="e2.ndjson")
        c.r(rc=None, st="s", rid="r7", flt="stale_publish:epoch=1", res="c.json", ev="e3.ndjson")
        txt = c.ev("e1.ndjson", "e2.ndjson", "e3.ndjson")
        assert "lease" in txt and "epoch" in txt and "stale" in txt


def t3_08(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c4_c5_timeout") as c:
        p1 = c.r(rc=None, flt="post_send_timeout:ext_call", ck="c.json", ev="e1.ndjson")
        ck = c.j("c.json", p1.stderr)
        assert ck["schemaVersion"] == "1.1" and ck.get("unknownEffects") and "accounting_unknown" in c.ev("e1.ndjson")
        c.r(rc=None, res="c.json", ev="e2.ndjson", tr="tr.json")
        assert "unknown" in c.ev("e2.ndjson") and c.j("tr.json")["usage"]["requestCount"] <= 1


def t3_09(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c2_c4_chain") as c:
        c.r(rc=0, tr="full.json", ev="ef.ndjson")
        c.r(rc=None, flt="post_barrier:step1", ck="c.json", ev="e1.ndjson")
        c.r(rc=0, res="c.json", tr="res.json", ev="e2.ndjson")
        assert c.slots("res.json") == c.slots("full.json")
        c.ev("e1.ndjson", "e2.ndjson")
        assert len(parse_ndjson(c.p("e1.ndjson"))) + len(parse_ndjson(c.p("e2.ndjson"))) >= len(parse_ndjson(c.p("ef.ndjson")))


def t3_10(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_b.json", "g_c4_c9_two_stage") as c:
        c.w("h.json", _hum("human_gate", {"approved": True}))
        c.r(rc=0, hum="h.json", tr="ref.json")
        c.r(rc=None, ck="c1.json")
        c.r(rc=None, res="c1.json", hum="h.json", flt="post_barrier:barrier_merge", ck="c2.json")
        c.r(rc=0, res="c2.json", tr="res.json")
        assert c.slots("res.json") == c.slots("ref.json")


def t3_11(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_b.json", "g_c5_c6_budget") as c:
        c.r(["--concurrency", "3", "--max-budget-eur", "0.025"], rc=None, tr="tr.json", ev="ev.ndjson")
        txt = c.ev("ev.ndjson")
        assert "reserve" in txt and ("settle" in txt or "budget" in txt) and c.j("tr.json")["usage"]["spentEur"] <= 0.025


def t3_12(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_b.json", "g_c5_c8_subgraph") as c:
        gd = c.b["g_c5_c8_subgraph"]
        ga = json.loads(json.dumps(gd))
        ga["nodes"][1]["config"].update({"allowBudgetOverrun": True, "maxBudgetEur": 0.5})
        c.r(["--max-budget-eur", "0.00002"], rc=1, gp=c.w("gd.json", gd), ev="ed.ndjson")
        assert "budget" in c.ev("ed.ndjson")
        c.r(["--max-budget-eur", "0.5"], rc=0, gp=c.w("ga.json", ga), ev="ea.ndjson")
        assert "child_scope" in c.ev("ea.ndjson")


def t3_13(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_b.json", "g_c6_c7_first_success") as c:
        c.r(["--concurrency", "4"], rc=0, tr="tr.json", ev="ev.ndjson")
        txt = c.ev("ev.ndjson")
        assert "cancel" in txt and ("late" in txt or "reject" in txt)


def t3_14(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_b.json", "g_c7_c8_sub_merge") as c:
        c.r(["--concurrency", "2"], rc=0, tr="tr.json")
        sl = c.slots()
        assert sl.get("parent_guard") == "untouched" and "merged_sub" in sl


def t3_15(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_b.json", "g_c8_c4_sub_resume") as c:
        c.r(rc=0, tr="ref.json")
        p1 = c.r(rc=None, flt="post_barrier:rs_a", ck="c.json")
        assert "resumable_sub" in json.dumps(c.j("c.json", p1.stderr))
        c.r(rc=0, res="c.json", tr="res.json")
        assert c.slots("res.json") == c.slots("ref.json")


def t3_16(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_a.json", "g_c1_c9") as c:
        c.w("r.json", _fx("graphs_t3_b.json")["replay_summary_valid"])
        c.w("hb.json", _hum("human_gate", {"approved": "yes", "ticket": 99})); c.w("ho.json", _hum("human_gate", {"approved": True, "ticket": "OK-1"}))
        c.r(mode="replay", rc=None, rep="r.json", ck="c.json", ev="e1.ndjson")
        c.r(mode="replay", rc=1, rep="r.json", res="c.json", hum="hb.json", ev="e2.ndjson")
        c.r(mode="replay", rc=0, rep="r.json", res="c.json", hum="ho.json", ev="e3.ndjson")
        txt = c.ev("e1.ndjson", "e2.ndjson", "e3.ndjson")
        assert "waiting" in txt and "errpayloadcontract" in txt and "human" in txt


def t3_17(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_b.json", "g_c10_cver_upgraded") as c:
        r10, g10 = _roles(c.p("r10"), "roles_v10.json"), EX / "02_router.json"
        for sub in (["validate", str(g10), "--roles", str(r10)], ["run", str(g10), "--roles", str(r10), "--mode", "mock"], ["validate", str(c.gp), "--roles", str(c.rd)]):
            assert_cli_ok(run_orch(cfg, sub, cwd=c.wp))
        c.r(rc=0, tr="t11.json")
        assert_cli_ok(run_orch(cfg, ["replay", str(c.p("t11.json")), "--no-color"], cwd=c.wp))


def t3_18(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t3_b.json", "g_c12_toolloop") as c:
        _use_nimagent(c)
        c.r(rc=0, nim="mock", tr="tr.json", ev="ev.ndjson")
        assert "accounting" in c.ev("ev.ndjson") and c.j("tr.json")["usage"]["requestCount"] >= 1


def t4_01(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t4.json", "g_t4_01_debate") as c:
        c.w("rep.json", c.b["replay_t4_01"])
        r = c.r(["--max-budget-eur", "0.50", "--layout", "juxtaposed", "--width", "100", "--concurrency", "4", "--prompt", "Phase 2 contracts"], "replay", 0, pty=True, rep="rep.json", tr="tr.json", ev="ev.ndjson")
        assert_juxtaposed_layout(r.stdout, 100, ["architect", "developer", "reviewer", "moderator"], True, 3)
        assert "quorum" in c.ev("ev.ndjson")
        tr = c.j("tr.json")
        assert tr["schemaVersion"] == "1.1" and 0.0 < tr["usage"]["spentEur"] < 0.50
        rep = assert_cli_ok(run_orch(cfg, ["replay", str(c.p("tr.json")), "--layout", "juxtaposed", "--width", "100", "--no-color"], cwd=c.wp))
        assert_no_ansi(rep.stdout)


def t4_02(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t4.json", "g_t4_02_worker") as c:
        c.p("s").mkdir()
        c.r(rc=0, tr="ref.json")
        rw, rl = c.p2(
            c.args(["--interrupt-at", "pre_publish:stage_a"], st="s", rid="pr5", ttl="500", flt="slow_provider:300", ck="c.json", ev="ew.ndjson"),
            c.args(st="s", rid="pr5", ttl="500", ev="el.ndjson"),
            wait_lease=c.p("s"),
        )
        assert 1 in (rw, rl)
        c.r(rc=0, st="s", rid="pr5", ttl="500", clk="600", res="c.json", tr="res.json", ev="er.ndjson")
        assert c.slots("res.json") == c.slots("ref.json")
        c.r(rc=1, st="s", rid="pr5", flt="stale_publish:epoch=1", res="c.json", ev="es.ndjson")
        assert "stale" in c.ev("es.ndjson")


def t4_03(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t4.json", "g_t4_03_release") as c:
        seed_docs_workspace(c.wp)
        p1 = c.r(rc=None, ck="c.json", ev="e1.ndjson")
        assert c.j("c.json", p1.stderr)["schemaVersion"] == "1.1" and not c.p("release_manifest.json").exists()
        c.w("hb.json", _hum("release_gate", {"approved": "nope"})); c.w("ho.json", _hum("release_gate", {"approved": True, "ticket": "REL-2026"}))
        c.r(rc=1, res="c.json", hum="hb.json", ev="e2.ndjson")
        assert not c.p("release_manifest.json").exists()
        c.r(rc=0, res="c.json", hum="ho.json", ev="e3.ndjson")
        assert "REL-2026" in c.p("release_manifest.json").read_text(encoding="utf-8")


def t4_04(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t4.json", "g_t4_04_j03") as c:
        p1 = c.r(rc=None, flt="post_send_timeout:ext_effect", ck="c.json", ev="e1.ndjson")
        ck = c.j("c.json", p1.stderr)
        assert ck["schemaVersion"] == "1.1" and ck.get("unknownEffects") and "accounting_unknown" in c.ev("e1.ndjson")
        c.r(rc=0, res="c.json", tr="tr.json", ev="e2.ndjson")
        assert c.p("j03_audit.log").is_file() and c.j("tr.json")["usage"]["requestCount"] <= 1


def t4_05(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t4.json", "g_t4_05_research_sql") as c:
        seed_docs_workspace(c.wp); seed_sqlite_db(c.p("audit.db"), "clean")
        c.r(["--max-budget-eur", "2.0", "--concurrency", "3"], rc=0, tr="tr.json", ev="ev.ndjson")
        assert "cancel" in c.ev("ev.ndjson") and c.j("tr.json")["usage"]["spentEur"] < 2.0


def t4_06(cfg: TargetConfig) -> None:
    t4 = _fx("graphs_t4.json")
    with make_temp_workspace() as ws:
        wp = Path(ws)
        seed_docs_workspace(wp); seed_sqlite_db(wp / "app.db", "clean")
        r10 = _roles(wp / "r10", "roles_v10.json")
        for i in range(1, 9):
            gm = list(EX.glob(f"0{i}_*.json"))
            assert len(gm) == 1
            assert_cli_ok(run_orch(cfg, ["validate", str(gm[0]), "--roles", str(r10)], cwd=wp))
            assert_cli_ok(run_orch(cfg, ["run", str(gm[0]), "--roles", str(r10), "--mode", "mock"], cwd=wp))
        for tf in sorted((EX / "results" / "traces").glob("*.json")):
            assert_cli_ok(run_orch(cfg, ["replay", str(tf), "--no-color"], cwd=wp))
        cp10 = write_phase2_graph(wp, "ckpt10.json", t4["ckpt_v10_legacy"])
        assert_cli_ok(run_orch(cfg, ["inspect", str(cp10)], cwd=wp))
        fres = detect_cli_flag(cfg, "run", _fx("manifest.json")["flags"]["resume"])
        assert_cli_ok(run_orch(cfg, ["run", str(EX / "01_sequential.json"), "--roles", str(r10), "--mode", "mock", fres, str(cp10)], cwd=wp))
        r12 = assert_cli_fail(run_orch(cfg, ["validate", str(write_phase2_graph(wp, "g12.json", t4["g_v12_bad"]))], cwd=wp), 1)
        assert "1.2" in r12.stderr or "version" in r12.stderr.lower()


def t4_07(cfg: TargetConfig) -> None:
    assert "MIT" in (REPO_ROOT / "LICENSE").read_text(encoding="utf-8")
    for cmd in ([sys.executable, "tests/ci/check_rules.py"], [sys.executable, "tests/ci/check_rules.py", "--self-test"]):
        assert_cli_ok(run_repo_cmd(cmd))
    bld = assert_cli_ok(run_repo_cmd(["nimble", "build", "-y", "--offline"], timeout=120.0))
    assert "Warning:" not in f"{bld.stdout}\n{bld.stderr}"
    for th in ("on", "off"):
        assert_cli_ok(run_repo_cmd(["nim", "c", "-r", f"--threads:{th}", "--path:src/core", "tests/test_core_standalone.nim"], timeout=120.0))
    for p in sorted((REPO_ROOT / "src" / "cli").glob("*.nim")):
        assert not re.search(r"proc\s+(applyDeltas|runGraph)\b", p.read_text(encoding="utf-8")), p.name
    assert_cli_ok(run_repo_cmd(["nimble", "test", "--offline"], timeout=420.0))
    with make_temp_workspace() as ws:
        wp, g01 = Path(ws), EX / "01_sequential.json"
        r1 = assert_cli_ok(run_orch(cfg, ["run", str(g01), "--mode", "mock", "--no-color", "--trace", str(wp / "t1.json")], cwd=wp))
        r2 = assert_cli_ok(run_secondary(cfg, ["run", str(g01), "--mode", "mock", "--no-color", "--trace", str(wp / "t2.json")], cwd=wp))
        assert (wp / "t1.json").read_bytes() == (wp / "t2.json").read_bytes() and r1.stdout == r2.stdout


def t4_08(cfg: TargetConfig) -> None:
    with _ws(cfg, "graphs_t4.json", "g_t4_08_nimagent") as c:
        _use_nimagent(c)
        c.r(rc=0, nim="mock", tr="tr.json", ev="ev.ndjson")
        assert not c.p("denied.txt").exists() and c.p("approved.txt").is_file()
        c.ev("ev.ndjson")
        tr = c.j("tr.json")
        assert len(extract_error_records(tr)) >= 2 and tr["usage"]["requestCount"] >= 2


def get_cases() -> list[TestCase]:
    g = globals()
    return [TestCase(tid, tier, area, name, g[fn]) for tid, tier, area, name, fn in _fx("manifest.json")["cases"]]
