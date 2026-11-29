"""Phase 2 E2E tests for C-VER-1: closed enums and schema versioning 1.0 <-> 1.1."""
from __future__ import annotations

import copy
from pathlib import Path
import sys

sys.dont_write_bytecode = True

from harness import (
    GRAPHS_DIR, REPO_ROOT, ROLES_DIR, TRACES_DIR,
    TargetConfig, TestCase, load_json, make_temp_workspace, write_json,
)
from phase2_helpers import (
    PHASE2_FIXTURES_DIR, PHASE2_SCHEMA_VERSION, V1_SCHEMA_VERSION,
    assert_cli_fail, assert_cli_ok, load_phase2_fixture, make_phase2_graph,
    parse_json_stdout, run_orch, write_phase2_graph,
)

VD = PHASE2_FIXTURES_DIR / "ver"
R11 = VD / "roles_1_1"
ARCH_1_0 = REPO_ROOT / "examples" / "spec" / "results" / "traces" / "01_sequential.json"
V1_CATS = ("ncStart", "ncEnd", "ncLlm", "ncTool", "ncRouter", "ncMerge", "ncSubgraph")
MK_4 = ("mkControl", "mkData", "mkInfo", "mkError")
CS_5 = ("csDirect", "csBroadcast", "csQueue", "csLatest", "csBarrier")
MC, NC = "--mode", "mock"
NCOL = "--no-color"


def _ver_err(stderr: str, ctx: str = "") -> None:
    low = stderr.lower()
    assert "schemaversion" in low or "version" in low, f"{ctx}: {stderr!r}"


def _ok(cfg: TargetConfig, args: list[str], ws: str, msg: str = ""):
    return assert_cli_ok(run_orch(cfg, args, cwd=ws), msg)


def _fail(cfg: TargetConfig, args: list[str], ws: str, msg: str = ""):
    return assert_cli_fail(run_orch(cfg, args, cwd=ws), 1, msg)


def t1_p2_ver_01_load_validate_1_1(cfg: TargetConfig) -> None:
    """Validate 1.1 GraphDef & RoleSpec catalog (SI-13)."""
    gp = VD / "graph_1_1.json"
    with make_temp_workspace() as ws:
        d = parse_json_stdout(_ok(cfg, ["validate", str(gp), "--roles", str(R11), "--json"], ws, "val 1.1"))
        assert d.get("valid") is True and d.get("schemaVersion") == PHASE2_SCHEMA_VERSION, d
        assert PHASE2_SCHEMA_VERSION in _ok(cfg, ["validate", str(gp), "--roles", str(R11)], ws, "val txt").stdout
        ins = parse_json_stdout(_ok(cfg, ["inspect", str(gp), "--json"], ws, "ins 1.1"))
        assert ins.get("artifact") == "GraphDef" and ins.get("schemaVersion") == PHASE2_SCHEMA_VERSION


def t1_p2_ver_02_backward_read_1_0(cfg: TargetConfig) -> None:
    """1.1 binary backward-reads 1.0 GraphDef & RoleSpec (SI-12, SI-13)."""
    gp = GRAPHS_DIR / "valid_basic.json"
    with make_temp_workspace() as ws:
        vd = parse_json_stdout(_ok(cfg, ["validate", str(gp), "--roles", str(ROLES_DIR), "--json"], ws, "val 1.0"))
        assert vd.get("valid") is True and vd.get("schemaVersion") == V1_SCHEMA_VERSION
        tp = Path(ws) / "compat_trace.json"
        _ok(cfg, ["run", str(gp), "--roles", str(ROLES_DIR), MC, NC, NCOL, "--trace", str(tp)], ws, "run 1.0")
        assert load_json(tp).get("finalState", {}).get("slots", {}).get("analysis")


def t1_p2_ver_03_nodes_lists_nchuman_closed_enums(cfg: TargetConfig) -> None:
    """orch nodes --json lists ncHuman alongside 7 v1 categories; MessageKind/ChannelSemantics closed."""
    with make_temp_workspace() as ws:
        data = parse_json_stdout(_ok(cfg, ["nodes", "--json"], ws, "nodes --json"))
        cats = data.get("nodeCategories", [])
        for cat in V1_CATS:
            assert cat in cats, f"Missing {cat!r} in {cats}"
        assert "ncHuman" in cats or "human" in cats, f"Missing ncHuman in {cats}"
        assert len(cats) == 8, f"Expected 8 closed categories, got {cats}"
        if "messageKinds" in data:
            assert tuple(data["messageKinds"]) == MK_4
        if "channelSemantics" in data:
            assert tuple(data["channelSemantics"]) == CS_5
        txt = _ok(cfg, ["nodes"], ws, "nodes txt").stdout
        assert "ncHuman" in txt or "human" in txt

        nodes = [
            {"id": "start", "category": "ncStart", "meta": {}},
            {"id": "na", "category": "ncMerge", "outputSlot": "sa", "meta": {}},
            {"id": "nb", "category": "ncMerge", "outputSlot": "sb", "meta": {}},
            {"id": "nerr", "category": "ncMerge", "outputSlot": "serr", "meta": {}},
            {"id": "end", "category": "ncEnd", "meta": {}},
        ]
        edges = [
            {"id": "e1", "from": "start", "to": "na", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
            {"id": "e2", "from": "start", "to": "nb", "kind": "mkControl", "semantics": "csQueue", "meta": {}},
            {"id": "e3", "from": "na", "to": "nerr", "kind": "mkError", "semantics": "csLatest", "meta": {}},
            {"id": "e4", "from": "na", "to": "end", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
            {"id": "e5", "from": "nb", "to": "end", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
            {"id": "e6", "from": "nerr", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
        ]
        gp = write_phase2_graph(Path(ws), "all_enums.json", make_phase2_graph("all_enums", nodes=nodes, edges=edges))
        _ok(cfg, ["validate", str(gp)], ws, "val closed enums")


def t1_p2_ver_04_run_emits_1_1_trace_and_checkpoint(cfg: TargetConfig) -> None:
    """orch run emits schemaVersion 1.1 in trace and checkpoint (inspect exit 0)."""
    gp = VD / "graph_1_1.json"
    with make_temp_workspace() as ws:
        tp, cp = Path(ws) / "t11.json", Path(ws) / "c11.json"
        _ok(cfg, ["run", str(gp), "--roles", str(R11), MC, NC, NCOL, "--trace", str(tp), "--checkpoint", str(cp)], ws, "run 1.1")
        assert load_json(tp).get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert load_json(cp).get("schemaVersion") == PHASE2_SCHEMA_VERSION
        ti = parse_json_stdout(_ok(cfg, ["inspect", str(tp), "--json"], ws, "ins t"))
        ci = parse_json_stdout(_ok(cfg, ["inspect", str(cp), "--json"], ws, "ins c"))
        assert ti.get("artifact") == "TraceFile" and ti.get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert ci.get("artifact") == "Checkpoint" and ci.get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert PHASE2_SCHEMA_VERSION in _ok(cfg, ["inspect", str(tp)], ws).stdout
        assert PHASE2_SCHEMA_VERSION in _ok(cfg, ["inspect", str(cp)], ws).stdout


def t1_p2_ver_05_replay_1_0_and_1_1_traces(cfg: TargetConfig) -> None:
    """orch replay accepts both archived 1.0 trace and fresh 1.1 trace."""
    assert load_json(ARCH_1_0).get("schemaVersion") == V1_SCHEMA_VERSION
    gp = VD / "graph_1_1.json"
    with make_temp_workspace() as ws:
        assert _ok(cfg, ["replay", str(ARCH_1_0), NCOL], ws, "replay arch 1.0").stdout.strip()
        assert _ok(cfg, ["replay", str(TRACES_DIR / "valid_trace.json"), NCOL], ws, "replay v1").stdout.strip()
        t11 = Path(ws) / "fresh_1_1.json"
        rr = _ok(cfg, ["run", str(gp), "--roles", str(R11), MC, NC, NCOL, "--trace", str(t11)], ws, "gen 1.1")
        assert load_json(t11).get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert _ok(cfg, ["replay", str(t11), NCOL], ws, "replay 1.1").stdout == rr.stdout
        assert parse_json_stdout(_ok(cfg, ["replay", str(t11), "--json"], ws, "rep 1.1 json")).get("schemaVersion") == PHASE2_SCHEMA_VERSION


def t2_p2_ver_01_unknown_schema_versions_rejected(cfg: TargetConfig) -> None:
    """Reject unknown schemaVersion ('1.2', '2.0', '', 11) on GraphDef, Checkpoint, TraceFile."""
    bg, bt = load_phase2_fixture("ver", "graph_1_1.json"), load_json(TRACES_DIR / "valid_trace.json")
    bc = {
        "schemaVersion": PHASE2_SCHEMA_VERSION, "runId": "r1", "graphId": "g1", "step": 1, "nextSeq": 2,
        "state": {"schemaVersion": PHASE2_SCHEMA_VERSION, "version": 1, "slots": {}},
        "readyNodes": [], "completedNodes": ["start"], "channelStates": {}, "status": "completed",
    }
    with make_temp_workspace() as ws:
        for i, bad in enumerate(("1.2", "2.0", "", 11)):
            g = copy.deepcopy(bg); g["schemaVersion"] = bad
            gp = write_json(Path(ws) / f"g_{i}.json", g)
            for argv in (["validate", str(gp)], ["run", str(gp), MC, NC]):
                _ver_err(_fail(cfg, argv, ws, f"G {bad!r}").stderr, f"G {bad!r}")
            tr = copy.deepcopy(bt); tr["schemaVersion"] = bad
            tp = write_json(Path(ws) / f"t_{i}.json", tr)
            for argv in (["replay", str(tp)], ["inspect", str(tp)]):
                _ver_err(_fail(cfg, argv, ws, f"T {bad!r}").stderr, f"T {bad!r}")
            ck = copy.deepcopy(bc); ck["schemaVersion"] = bad
            cp = write_json(Path(ws) / f"c_{i}.json", ck)
            _ver_err(_fail(cfg, ["inspect", str(cp)], ws, f"C {bad!r}").stderr, f"C {bad!r}")


def _set_ver(obj: dict, val: object) -> dict:
    out = copy.deepcopy(obj)
    if val == "__MISSING__":
        out.pop("schemaVersion", None)
    else:
        out["schemaVersion"] = val
    return out


def t2_p2_ver_02_strict_version_gate_no_best_effort(cfg: TargetConfig) -> None:
    """C-VER-1.2: explicit 1.1 emission, unsupported/missing version fail-closed, 1.0 downgrade gate."""
    gp = VD / "graph_1_1.json"
    bg = load_phase2_fixture("ver", "graph_1_1.json")
    br = load_phase2_fixture("ver", "roles_1_1", "architect.json")
    assert bg.get("schemaVersion") == PHASE2_SCHEMA_VERSION
    assert br.get("schemaVersion") == PHASE2_SCHEMA_VERSION

    with make_temp_workspace() as ws:
        wp = Path(ws)
        t11, c11 = wp / "t11.json", wp / "c11.json"
        rr = parse_json_stdout(_ok(cfg, [
            "run", str(gp), "--roles", str(R11), MC, NC, NCOL, "--json",
            "--trace", str(t11), "--checkpoint", str(c11),
        ], ws, "emit 1.1"))
        assert rr.get("schemaVersion") == PHASE2_SCHEMA_VERSION and rr.get("schemaVersion") != V1_SCHEMA_VERSION
        bt, bc = load_json(t11), load_json(c11)
        assert bt.get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert bc.get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert parse_json_stdout(_ok(cfg, ["inspect", str(t11), "--json"], ws)).get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert parse_json_stdout(_ok(cfg, ["inspect", str(c11), "--json"], ws)).get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert parse_json_stdout(_ok(cfg, ["replay", str(t11), "--json"], ws)).get("schemaVersion") == PHASE2_SCHEMA_VERSION

        tv1, cv1 = wp / "tv1.json", wp / "cv1.json"
        _ok(cfg, ["run", str(GRAPHS_DIR / "valid_basic.json"), "--roles", str(ROLES_DIR), MC, NC, NCOL, "--trace", str(tv1), "--checkpoint", str(cv1)], ws, "run v1 emits 1.1")
        assert load_json(tv1).get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert load_json(cv1).get("schemaVersion") == PHASE2_SCHEMA_VERSION

        dt, dc = wp / "dt.json", wp / "dc.json"
        _ok(cfg, ["demo", "--motif", "panel", MC, NC, NCOL, "--trace", str(dt), "--checkpoint", str(dc)], ws, "demo emits 1.1")
        assert load_json(dt).get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert load_json(dc).get("schemaVersion") == PHASE2_SCHEMA_VERSION

        for idx, bad in enumerate(("1.2", "0.9", "2.0", "", None, "__MISSING__")):
            bgp = write_json(wp / f"bg_{idx}.json", _set_ver(bg, bad))
            for argv in (["validate", str(bgp)], ["validate", str(bgp), "--json"], ["inspect", str(bgp)], ["inspect", str(bgp), "--json"], ["run", str(bgp), MC, NC]):
                res = _fail(cfg, argv, ws, f"G {bad!r} {argv[0]}")
                _ver_err(res.stderr, f"G {bad!r}")
                assert not res.stdout.strip(), f"zero best-effort on G {bad!r}: {res.stdout!r}"

            btp = write_json(wp / f"bt_{idx}.json", _set_ver(bt, bad))
            for argv in (["replay", str(btp)], ["replay", str(btp), "--json"], ["inspect", str(btp)], ["inspect", str(btp), "--json"]):
                res = _fail(cfg, argv, ws, f"T {bad!r} {argv[0]}")
                _ver_err(res.stderr, f"T {bad!r}")
                assert not res.stdout.strip(), f"zero best-effort on T {bad!r}: {res.stdout!r}"

            bcp = write_json(wp / f"bc_{idx}.json", _set_ver(bc, bad))
            for argv in (["inspect", str(bcp)], ["inspect", str(bcp), "--json"]):
                res = _fail(cfg, argv, ws, f"C {bad!r} {argv[0]}")
                _ver_err(res.stderr, f"C {bad!r}")
                assert not res.stdout.strip(), f"zero best-effort on C {bad!r}: {res.stdout!r}"

            rdir = wp / f"bad_roles_{idx}"
            write_json(rdir / "architect.json", _set_ver(br, bad))
            rres = _fail(cfg, ["validate", str(GRAPHS_DIR / "valid_basic.json"), "--roles", str(rdir)], ws, f"R {bad!r}")
            _ver_err(rres.stderr, f"R {bad!r}")
            assert not rres.stdout.strip(), f"zero best-effort on R {bad!r}: {rres.stdout!r}"

        hum_10 = make_phase2_graph(
            "downgraded_human_1_0",
            schema_version=V1_SCHEMA_VERSION,
            nodes=[
                {"id": "start", "category": "ncStart", "meta": {}},
                {"id": "gate", "category": "ncHuman", "outputSlot": "ans", "meta": {}},
                {"id": "end", "category": "ncEnd", "meta": {}},
            ],
            edges=[
                {"id": "e1", "from": "start", "to": "gate", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
                {"id": "e2", "from": "gate", "to": "end", "kind": "mkData", "semantics": "csDirect", "meta": {}},
            ],
        )
        hgp = write_json(wp / "downgraded_human.json", hum_10)
        for argv in (["validate", str(hgp)], ["run", str(hgp), MC, NC]):
            hres = _fail(cfg, argv, ws, "1.0 ncHuman rejected")
            assert hres.stderr.strip() and not hres.stdout.strip(), hres

        stale_10 = {
            "schemaVersion": V1_SCHEMA_VERSION, "runId": "r-stale-10", "graphId": "g-stale-10", "graphHash": "0000",
            "initialState": {"schemaVersion": V1_SCHEMA_VERSION, "version": 0, "slots": {}},
            "finalState": {"schemaVersion": V1_SCHEMA_VERSION, "version": 0, "slots": {}},
            "records": [], "infoEvents": [], "status": "failed",
            "error": {"kind": "stale", "code": "errStaleEpoch", "message": "stale in 1.0", "nodeId": "n1", "step": 1, "recoverable": False, "meta": {}},
            "meta": {},
        }
        stp = write_json(wp / "downgraded_stale.json", stale_10)
        sres = _fail(cfg, ["replay", str(stp)], ws, "1.0 ekStale rejected")
        assert sres.stderr.strip() and not sres.stdout.strip(), sres


def t2_p2_ver_03_unknown_node_category_and_error_kind(cfg: TargetConfig) -> None:
    """Reject unknown NodeCategory ('agent', 'custom') and ErrorKind ('retry') in 1.1."""
    bad_agent, bad_ek = VD / "bad_node_category_graph.json", VD / "bad_error_kind_trace.json"
    with make_temp_workspace() as ws:
        cg = load_phase2_fixture("ver", "bad_node_category_graph.json")
        cg["nodes"][1]["category"] = "custom"
        cgp = write_json(Path(ws) / "bad_custom.json", cg)
        for p, lbl in ((bad_agent, "agent"), (cgp, "custom")):
            for argv in (["validate", str(p)], ["run", str(p), MC, NC]):
                err = _fail(cfg, argv, ws, lbl).stderr
                assert err.strip() and "schemaversion" not in err.lower(), f"{lbl}: {err!r}"
        rek = _fail(cfg, ["replay", str(bad_ek)], ws, "ErrorKind retry").stderr
        assert "schemaversion" not in rek.lower() and ("errorkind" in rek.lower() or "kind" in rek.lower()), rek


def t2_p2_ver_04_closed_message_kind_and_channel_semantics(cfg: TargetConfig) -> None:
    """Reject non-ratified values on closed MessageKind ('signal') and ChannelSemantics ('pubsub')."""
    with make_temp_workspace() as ws:
        for path, lbl in ((VD / "bad_message_kind_graph.json", "signal"), (VD / "bad_channel_semantics_graph.json", "pubsub")):
            for argv in (["validate", str(path)], ["run", str(path), MC, NC]):
                err = _fail(cfg, argv, ws, lbl).stderr
                assert err.strip() and "schemaversion" not in err.lower(), f"{lbl}: {err!r}"
        ch_mk = make_phase2_graph("ch_mk", channels=[{"id": "c1", "semantics": "direct", "allowedKinds": ["signal"], "meta": {}}], edges=[{"id": "e1", "from": "start", "to": "end", "kind": "mkControl", "channelId": "c1", "meta": {}}])
        ch_cs = make_phase2_graph("ch_cs", channels=[{"id": "c1", "semantics": "pubsub", "meta": {}}], edges=[{"id": "e1", "from": "start", "to": "end", "kind": "mkControl", "channelId": "c1", "meta": {}}])
        for idx, doc in enumerate((ch_mk, ch_cs)):
            gp = write_json(Path(ws) / f"ch_{idx}.json", doc)
            err = _fail(cfg, ["validate", str(gp)], ws, f"ch_{idx}").stderr
            assert err.strip() and "schemaversion" not in err.lower(), err


def t2_p2_ver_05_payload_bad_schema_version_in_1_1_run(cfg: TargetConfig) -> None:
    """Reject envelope payload schemaVersion '1.2' in 1.1 run (ekVersion / routed mkError)."""
    gp, rp = VD / "payload_bad_schema_graph.json", VD / "payload_bad_schema_routed_graph.json"
    with make_temp_workspace() as ws:
        tp = Path(ws) / "bad_payload_ver.json"
        _ver_err(_fail(cfg, ["run", str(gp), MC, NC, NCOL, "--trace", str(tp)], ws, "payload 1.2").stderr, "payload 1.2")
        assert tp.is_file(), f"Expected error trace file {tp}"
        trace = load_json(tp)
        assert trace.get("status") == "error" and (trace.get("error") or {}).get("kind") == "version", trace.get("error")

        _ok(cfg, ["run", str(rp), MC, NC, NCOL, "--workspace", str(ws)], ws, "routed mkError")
        assert not (Path(ws) / "blocked.txt").exists()
        assert (Path(ws) / "errored.txt").is_file()


def get_cases() -> list[TestCase]:
    """Return all 10 C-VER-1 Phase 2 E2E test cases."""
    return [
        TestCase("T1-P2-VER-01", 1, "C-VER-1", "1.1 GraphDef & RoleSpec load and validate", t1_p2_ver_01_load_validate_1_1),
        TestCase("T1-P2-VER-02", 1, "C-VER-1", "1.1 binary backward-reads 1.0 GraphDef & RoleSpec", t1_p2_ver_02_backward_read_1_0),
        TestCase("T1-P2-VER-03", 1, "C-VER-1", "orch nodes lists ncHuman; MessageKind & ChannelSemantics closed", t1_p2_ver_03_nodes_lists_nchuman_closed_enums),
        TestCase("T1-P2-VER-04", 1, "C-VER-1", "orch run emits 1.1 trace & checkpoint (inspect exit 0)", t1_p2_ver_04_run_emits_1_1_trace_and_checkpoint),
        TestCase("T1-P2-VER-05", 1, "C-VER-1", "orch replay accepts archived 1.0 and 1.1 traces", t1_p2_ver_05_replay_1_0_and_1_1_traces),
        TestCase("T2-P2-VER-01", 2, "C-VER-1", "Unknown schemaVersion rejected on GraphDef/Checkpoint/TraceFile", t2_p2_ver_01_unknown_schema_versions_rejected),
        TestCase("T2-P2-VER-02", 2, "C-VER-1", "Strict 1.1 emission, unsupported version fail-closed, 1.0 downgrade gate", t2_p2_ver_02_strict_version_gate_no_best_effort),
        TestCase("T2-P2-VER-03", 2, "C-VER-1", "Unknown NodeCategory or ErrorKind rejected in 1.1", t2_p2_ver_03_unknown_node_category_and_error_kind),
        TestCase("T2-P2-VER-04", 2, "C-VER-1", "Non-ratified MessageKind or ChannelSemantics rejected", t2_p2_ver_04_closed_message_kind_and_channel_semantics),
        TestCase("T2-P2-VER-05", 2, "C-VER-1", "Envelope payload schemaVersion 1.2 in 1.1 run fails closed ekVersion", t2_p2_ver_05_payload_bad_schema_version_in_1_1_run),
    ]
