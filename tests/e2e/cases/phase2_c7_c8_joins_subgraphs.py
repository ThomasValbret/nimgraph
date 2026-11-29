"""Phase 2 E2E tests for C7 (JoinPolicy/csQueue) and C8 (Builder/Subgraphs)."""

from __future__ import annotations

import copy
import json
from pathlib import Path
import subprocess

from harness import REPO_ROOT, TargetConfig, TestCase, make_temp_workspace, sanitized_env
from phase2_helpers import (
    assert_cli_fail,
    assert_cli_ok,
    assert_ndjson_monotonic_seq,
    detect_cli_flag,
    extract_error_records,
    load_phase2_fixture,
    make_join_config,
    make_phase2_graph,
    make_phase2_roles_dir,
    make_subgraph_node,
    parse_json_stdout,
    parse_ndjson,
    read_phase2_text,
    run_orch,
    write_phase2_graph,
)

FX = "c7_c8_joins_subgraphs"


def _prep(ws: str, fx_name: str) -> tuple[Path, Path]:
    wp = Path(ws)
    return write_phase2_graph(wp, fx_name, load_phase2_fixture(FX, fx_name)), make_phase2_roles_dir(wp / "roles")


def _ev_flag(cfg: TargetConfig) -> str:
    return detect_cli_flag(cfg, "run", ["--events", "--events-file", "--ndjson"])


def _resume_flag(cfg: TargetConfig) -> str:
    return detect_cli_flag(cfg, "run", ["--resume", "--checkpoint-in", "--from-checkpoint"])


def _ev_txt(ev: dict) -> str:
    return json.dumps(ev, sort_keys=True).lower()


def _run_fx(cfg: TargetConfig, fx_name: str, events: bool = False) -> tuple[dict, list[dict]]:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp, roles = _prep(ws, fx_name)
        tp, ep = wp / "trace.json", wp / "events.ndjson"
        args = ["run", str(gp), "--roles", str(roles), "--mode", "mock", "--workspace", str(wp), "--trace", str(tp)]
        if events:
            args.extend([_ev_flag(cfg), str(ep)])
        assert_cli_ok(run_orch(cfg, args, cwd=wp), fx_name)
        evs = parse_ndjson(ep) if events else []
        if events:
            assert_ndjson_monotonic_seq(evs)
        return json.loads(tp.read_text(encoding="utf-8")), evs


def _run_fail_fx(cfg: TargetConfig, fx_name: str, extra: list[str] | None = None, events: bool = False) -> tuple[dict, list[dict], str]:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp, roles = _prep(ws, fx_name)
        tp, ep = wp / "trace.json", wp / "events.ndjson"
        args = ["run", str(gp), "--roles", str(roles), "--mode", "mock", "--workspace", str(wp), "--trace", str(tp)]
        if events:
            args.extend([_ev_flag(cfg), str(ep)])
        if extra:
            args.extend(extra)
        res = assert_cli_fail(run_orch(cfg, args, cwd=wp), expected_rc=1, msg=fx_name)
        assert tp.is_file(), f"{fx_name}: no trace (rc={res.returncode}, err={res.stderr})"
        evs = parse_ndjson(ep) if events else []
        if events:
            assert_ndjson_monotonic_seq(evs)
        return json.loads(tp.read_text(encoding="utf-8")), evs, res.stderr


def _val_fail(cfg: TargetConfig, wp: Path, roles: Path, name: str, data: dict) -> None:
    gp = write_phase2_graph(wp, name, data)
    res = assert_cli_fail(run_orch(cfg, ["validate", str(gp), "--roles", str(roles)], cwd=wp), expected_rc=1, msg=name)
    assert "schemaVersion" not in res.stderr, f"{name} hit schemaVersion: {res.stderr}"


def _edge(eid: str, src: str, dst: str, kind: str = "mkControl") -> dict:
    return {"id": eid, "from": src, "to": dst, "kind": kind, "semantics": "csDirect", "meta": {}}


def _slots(tr: dict) -> dict:
    return tr.get("finalState", {}).get("slots", {})


def t1_c7_01(cfg: TargetConfig) -> None:
    tr, _ = _run_fx(cfg, "c7_all_required_3branch.json")
    assert tr.get("status") == "ok"
    sl = _slots(tr)
    for k in ("out_1", "out_2", "out_3", "merged_out"):
        assert sl.get(k) not in (None, ""), f"Missing {k}: {sl}"


def t1_c7_02(cfg: TargetConfig) -> None:
    tr, evs = _run_fx(cfg, "c7_first_success_4branch.json", events=True)
    assert tr.get("status") == "ok"
    sl = _slots(tr)
    assert sl.get("fast_out") not in (None, "") and sl.get("merged_out") not in (None, "")
    cancels = [e for e in evs if "cancel" in _ev_txt(e)]
    assert len(cancels) >= 3, f"Expected >=3 cancel receipts, got {len(cancels)}"


def t1_c7_03(cfg: TargetConfig) -> None:
    tr, evs = _run_fx(cfg, "c7_quorum2_4branch.json", events=True)
    assert tr.get("status") == "ok"
    sl = _slots(tr)
    assert sl.get("out_1") not in (None, "") and sl.get("out_2") not in (None, "") and sl.get("merged_out") not in (None, "")
    assert "Slow branch 4" not in str(sl.get("merged_out", "")), f"quorum(2) waited for slow branch 4: {sl}"
    assert "Slow branch 4" not in str(sl.get("out_4", "")) or any(
        k in _ev_txt(e) for e in evs for k in ("cancel", "late")
    ), f"Slow branch 4 was neither cancelled nor rejected late: {evs}"


def t1_c7_04(cfg: TargetConfig) -> None:
    tr, _ = _run_fx(cfg, "c7_queue_bounded_ok.json")
    assert tr.get("status") == "ok"
    sl = _slots(tr)
    assert sl.get("p1_out") not in (None, "") and sl.get("p2_out") not in (None, "") and sl.get("merged_out") not in (None, "")


def t1_c7_05(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        raw = copy.deepcopy(load_phase2_fixture(FX, "c7_queue_bounded_ok.json"))
        raw["nodes"][3]["config"] = make_join_config("quorum", quorum=2)
        raw["channels"][1]["queueWaitMs"] = 2500
        gp = write_phase2_graph(wp, "inspect_c7.json", raw)
        r1 = assert_cli_ok(run_orch(cfg, ["inspect", str(gp), "--json"], cwd=wp))
        r2 = assert_cli_ok(run_orch(cfg, ["inspect", str(gp), "--json"], cwd=wp))
        assert r1.stdout == r2.stdout
        doc = parse_json_stdout(r1)
        assert doc.get("schemaVersion") == "1.1"
        gobj = doc["graph"] if isinstance(doc, dict) and "graph" in doc else doc
        dump = json.dumps(gobj, sort_keys=True)
        assert '"joinPolicy": "quorum"' in dump and '"quorum": 2' in dump and '"queueWaitMs": 2500' in dump


def t2_c7_01(cfg: TargetConfig) -> None:
    tr, evs = _run_fx(cfg, "c7_first_success_4branch.json", events=True)
    assert tr.get("status") == "ok"
    errs = extract_error_records(evs)
    late = [e for e in (evs + errs) if any(k in _ev_txt(e) for k in ("late", "cancelled", "canceled", "rejected"))]
    assert errs and late, f"Missing late rejection event: {evs}"
    merged = str(_slots(tr).get("merged_out", ""))
    assert "Slow 2" not in merged and "Slow 3" not in merged


def t2_c7_02(cfg: TargetConfig) -> None:
    tr, _, _ = _run_fail_fx(cfg, "c7_quorum_early_fail.json")
    assert tr.get("status") == "error" and "Late b4" not in str(_slots(tr).get("b4_done", ""))


def t2_c7_03(cfg: TargetConfig) -> None:
    tr, _, _ = _run_fail_fx(cfg, "c7_all_required_abort.json")
    assert tr.get("status") == "error" and _slots(tr).get("merged_out") is None


def t2_c7_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp = write_phase2_graph(wp, "c7_q_to.json", load_phase2_fixture(FX, "c7_queue_saturation_timeout.json"))
        insp = parse_json_stdout(assert_cli_ok(run_orch(cfg, ["inspect", str(gp), "--json"], cwd=wp)))
        assert '"queueWaitMs": 1' in json.dumps(insp, sort_keys=True), f"Missing queueWaitMs in inspect: {insp}"
    tr, evs, err = _run_fail_fx(cfg, "c7_queue_saturation_timeout.json", events=True)
    assert (tr.get("error") or {}).get("kind") == "channel"
    blob = json.dumps({"err": tr.get("error"), "events": evs, "stderr": err}, sort_keys=True).lower()
    assert any(k in blob for k in ("timeout", "timed out", "queuewait", "waitms", "bounded", "deadline", "queue_wait")), (
        f"Expected bounded-wait timeout evidence (not instant errChannelFull): {blob}"
    )


def t2_c7_05(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        roles = make_phase2_roles_dir(wp / "roles")
        base = load_phase2_fixture(FX, "c7_all_required_3branch.json")
        for nm, jc in (
            ("bad_pol.json", {"joinPolicy": "majority", "mergeMode": "object", "outputSlot": "merged_out"}),
            ("q_zero.json", {"joinPolicy": "quorum", "quorum": 0, "mergeMode": "object", "outputSlot": "merged_out"}),
            ("q_neg.json", {"joinPolicy": "quorum", "quorum": -2, "mergeMode": "object", "outputSlot": "merged_out"}),
            ("q_gt.json", {"joinPolicy": "quorum", "quorum": 5, "mergeMode": "object", "outputSlot": "merged_out"}),
        ):
            g = copy.deepcopy(base)
            g["nodes"][4]["config"] = jc
            _val_fail(cfg, wp, roles, nm, g)


def t1_c8_01(cfg: TargetConfig) -> None:
    bsrc = REPO_ROOT / "src" / "core" / "builder.nim"
    assert bsrc.is_file(), f"Missing {bsrc}"
    with make_temp_workspace() as ws:
        wp = Path(ws)
        rp = write_phase2_graph(wp, "c8_builder_ref.json", load_phase2_fixture(FX, "c8_builder_ref.json"))
        doc = parse_json_stdout(assert_cli_ok(run_orch(cfg, ["inspect", str(rp), "--json"], cwd=wp)))
        gcanon = doc["graph"] if isinstance(doc, dict) and "graph" in doc else doc
        assert isinstance(gcanon, dict) and "nodes" in gcanon and "edges" in gcanon, f"No GraphDef: {doc}"
        exp = json.dumps(gcanon, indent=2, sort_keys=True).encode("utf-8")
        hnim = wp / "builder_harness.nim"
        hnim.write_text(read_phase2_text(FX, "builder_harness.nim"), encoding="utf-8")
        comp = subprocess.run(
            ["nim", "c", "-r", "--threads:on", f"--nimcache:{wp / 'nimcache'}", f"-o:{wp / 'bh'}", f"--path:{REPO_ROOT / 'src' / 'core'}", str(hnim)],
            cwd=str(wp), env=sanitized_env(include_web_fixtures=False), capture_output=True, text=True, timeout=60.0,
        )
        assert comp.returncode == 0, f"Harness failed: {comp.stdout}\n{comp.stderr}"
        act = json.dumps(json.loads(comp.stdout), indent=2, sort_keys=True).encode("utf-8")
        assert act == exp, f"Mismatch:\n{act!r}\n!=\n{exp!r}"


def t1_c8_02(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp, roles = _prep(ws, "c8_subgraph_isolated.json")
        assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", str(roles)], cwd=wp))
        tp = wp / "trace.json"
        assert_cli_ok(run_orch(cfg, ["run", str(gp), "--roles", str(roles), "--mode", "mock", "--trace", str(tp)], cwd=wp))
        sl = _slots(json.loads(tp.read_text(encoding="utf-8")))
        assert sl.get("parent_out") not in (None, "") and sl.get("parent_secret") == "must_not_leak" and "internal_tmp" not in sl


def t1_c8_03(cfg: TargetConfig) -> None:
    tr, _ = _run_fx(cfg, "c8_subgraph_first_success.json")
    assert tr.get("status") == "ok"
    dump = json.dumps(tr, sort_keys=True)
    assert "errUnknownSubgraph" not in dump, f"Vacuous errUnknownSubgraph: {dump}"
    assert "missing_subgraph_file.txt" in dump, f"Expected real subgraph error in trace: {dump}"
    sl = _slots(tr)
    assert sl.get("parent_guard") == "intact_value" and sl.get("merged_out") not in (None, "") and "child_err" not in sl


def t1_c8_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp, roles = _prep(ws, "c8_subgraph_budget_scope.json")
        tp, ep = wp / "trace.json", wp / "events.ndjson"
        args = ["run", str(gp), "--roles", str(roles), "--mode", "mock", "--max-budget-eur", "1.0", "--trace", str(tp), _ev_flag(cfg), str(ep)]
        assert_cli_ok(run_orch(cfg, args, cwd=wp))
        tr = json.loads(tp.read_text(encoding="utf-8"))
        evs = parse_ndjson(ep)
        assert_ndjson_monotonic_seq(evs)
        assert tr.get("usage", {}).get("requestCount", 0) >= 3
        assert any("sub_scope_1" in json.dumps(e) for e in evs)


def t1_c8_05(cfg: TargetConfig) -> None:
    rflag = _resume_flag(cfg)
    with make_temp_workspace() as wsc, make_temp_workspace() as wsr:
        wc, wr = Path(wsc), Path(wsr)
        gc, rcd = _prep(wsc, "c8_subgraph_resume.json")
        gr, rrd = _prep(wsr, "c8_subgraph_resume.json")
        (wc / "gate_ready.txt").write_text("READY", encoding="utf-8")
        tc, cc = wc / "ct.json", wc / "cc.json"
        assert_cli_ok(run_orch(cfg, ["run", str(gc), "--roles", str(rcd), "--mode", "mock", "--workspace", str(wc), "--trace", str(tc), "--checkpoint", str(cc)], cwd=wc))
        ct = json.loads(tc.read_text(encoding="utf-8"))
        tm, cm = wr / "mt.json", wr / "mc.json"
        assert_cli_fail(run_orch(cfg, ["run", str(gr), "--roles", str(rrd), "--mode", "mock", "--workspace", str(wr), "--trace", str(tm), "--checkpoint", str(cm)], cwd=wr), expected_rc=1)
        mc = json.loads(cm.read_text(encoding="utf-8"))
        assert mc.get("schemaVersion") == "1.1" and ("sub_ckpt" in json.dumps(mc) or "sub_resume" in json.dumps(mc))
        (wr / "gate_ready.txt").write_text("READY", encoding="utf-8")
        tr, cr = wr / "rt.json", wr / "rc.json"
        assert_cli_ok(run_orch(cfg, ["run", str(gr), "--roles", str(rrd), "--mode", "mock", "--workspace", str(wr), rflag, str(cm), "--trace", str(tr), "--checkpoint", str(cr)], cwd=wr))
        assert _slots(json.loads(tr.read_text(encoding="utf-8"))).get("final_out") == _slots(ct).get("final_out")


def t2_c8_01(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        roles = make_phase2_roles_dir(wp / "roles")
        g1 = copy.deepcopy(load_phase2_fixture(FX, "c8_subgraph_isolated.json"))
        g1["nodes"][1]["config"]["graph"]["nodes"][1]["reads"] = ["parent_secret"]
        _val_fail(cfg, wp, roles, "bad_cross_child.json", g1)
        g2 = copy.deepcopy(load_phase2_fixture(FX, "c8_subgraph_isolated.json"))
        g2["nodes"].insert(2, {"id": "sneaky", "category": "ncLlm", "roleId": "developer", "reads": ["sub_iso::internal_tmp"], "promptTemplate": "{{prompt}}", "outputSlot": "parent_out", "meta": {}})
        g2["edges"] = [_edge("e1", "start", "sub_node"), _edge("e2", "sub_node", "sneaky", "mkData"), _edge("e3", "sneaky", "end", "mkData")]
        _val_fail(cfg, wp, roles, "bad_cross_parent.json", g2)


def t2_c8_02(cfg: TargetConfig) -> None:
    tr, _, err = _run_fail_fx(cfg, "c8_subgraph_all_required_fail.json")
    dump = json.dumps(tr, sort_keys=True)
    assert "errUnknownSubgraph" not in dump and "errUnknownSubgraph" not in err, f"Vacuous errUnknownSubgraph: {dump} / {err}"
    assert "missing_req_sub.txt" in dump, f"Expected real subgraph failure in trace: {dump}"
    sl = _slots(tr)
    assert tr.get("status") == "error" and sl.get("parent_guard") == "clean_parent_state" and sl.get("merged_out") is None and "child_err" not in sl


def t2_c8_03(cfg: TargetConfig) -> None:
    tr, _, _ = _run_fail_fx(cfg, "c8_subgraph_budget_scope.json", extra=["--max-budget-eur", "0.015"])
    assert (tr.get("error") or {}).get("kind") == "budget" and _slots(tr).get("parent_guard") == "intact_budget_guard"


def t2_c8_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        roles = make_phase2_roles_dir(wp / "roles")
        sn, en = {"id": "s", "category": "ncStart", "meta": {}}, {"id": "e", "category": "ncEnd", "meta": {}}
        wrap = lambda gid, sid, ch: make_phase2_graph(gid, nodes=[sn, make_subgraph_node("sub", sid, ch), en], edges=[_edge("e1", "s", "sub"), _edge("e2", "sub", "e", "mkData")])
        _val_fail(cfg, wp, roles, "bad_no_start.json", wrap("p_ns", "sub_ns", make_phase2_graph("c_ns", nodes=[{"id": "only", "category": "ncEnd", "meta": {}}], edges=[])))
        c_cyc = make_phase2_graph("c_cyc", nodes=[{"id": "cs", "category": "ncStart", "meta": {}}, {"id": "rec", "category": "ncSubgraph", "config": {"subgraphId": "cyc_id", "reads": [], "writes": []}, "meta": {}}, {"id": "ce", "category": "ncEnd", "meta": {}}], edges=[_edge("c1", "cs", "rec"), _edge("c2", "rec", "ce", "mkData")])
        _val_fail(cfg, wp, roles, "bad_cyclic.json", wrap("p_cyc", "cyc_id", c_cyc))


def t2_c8_05(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        roles = make_phase2_roles_dir(wp / "roles")
        g1 = copy.deepcopy(load_phase2_fixture(FX, "c8_subgraph_isolated.json"))
        g1["nodes"][1]["config"]["subgraphId"] = ""
        _val_fail(cfg, wp, roles, "bad_empty_id.json", g1)
        g2 = copy.deepcopy(load_phase2_fixture(FX, "c8_subgraph_isolated.json"))
        g2["slots"]["sub_iso::collide"] = "bad"
        _val_fail(cfg, wp, roles, "bad_collide.json", g2)


def get_cases() -> list[TestCase]:
    return [
        TestCase("T1-P2-C7-01", 1, "C7 Joins", "all_required waits for 3 branches", t1_c7_01),
        TestCase("T1-P2-C7-02", 1, "C7 Joins", "first_success 4-branch cancel receipts", t1_c7_02),
        TestCase("T1-P2-C7-03", 1, "C7 Joins", "quorum(2) succeeds at 2 of 4 branches", t1_c7_03),
        TestCase("T1-P2-C7-04", 1, "C7 Joins", "csQueue bounded wait drains cleanly", t1_c7_04),
        TestCase("T1-P2-C7-05", 1, "C7 Joins", "Canonical JoinPolicy & queueWaitMs inspect", t1_c7_05),
        TestCase("T2-P2-C7-01", 2, "C7 Joins", "first_success late arrival rejected", t2_c7_01),
        TestCase("T2-P2-C7-02", 2, "C7 Joins", "quorum(2) fails early on 3 of 4 failures", t2_c7_02),
        TestCase("T2-P2-C7-03", 2, "C7 Joins", "all_required aborts on 1 branch failure", t2_c7_03),
        TestCase("T2-P2-C7-04", 2, "C7 Joins", "csQueue saturation timeout ekChannel", t2_c7_04),
        TestCase("T2-P2-C7-05", 2, "C7 Joins", "Invalid joinPolicy or quorum rejected", t2_c7_05),
        TestCase("T1-P2-C8-01", 1, "C8 Subgraphs", "Builder byte-identical canonical JSON", t1_c8_01),
        TestCase("T1-P2-C8-02", 1, "C8 Subgraphs", "ncSubgraph reads/writes & namespacing", t1_c8_02),
        TestCase("T1-P2-C8-03", 1, "C8 Subgraphs", "ncSubgraph failure under first_success", t1_c8_03),
        TestCase("T1-P2-C8-04", 1, "C8 Subgraphs", "Nested AccountingScope budget rollup", t1_c8_04),
        TestCase("T1-P2-C8-05", 1, "C8 Subgraphs", "ncSubgraph embedded checkpoint resumes", t1_c8_05),
        TestCase("T2-P2-C8-01", 2, "C8 Subgraphs", "Undeclared cross-namespace read rejected", t2_c8_01),
        TestCase("T2-P2-C8-02", 2, "C8 Subgraphs", "Failing ncSubgraph all_required clean fail", t2_c8_02),
        TestCase("T2-P2-C8-03", 2, "C8 Subgraphs", "ncSubgraph parent budget overrun ekBudget", t2_c8_03),
        TestCase("T2-P2-C8-04", 2, "C8 Subgraphs", "Cyclic subgraph or missing start/end", t2_c8_04),
        TestCase("T2-P2-C8-05", 2, "C8 Subgraphs", "Empty subgraphId or prefix collision", t2_c8_05),
    ]
