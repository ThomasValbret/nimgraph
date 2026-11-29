"""Phase 2 E2E tests for C1 Semantic Payload Contracts (AC1.1-AC1.4, SI-13)."""

from __future__ import annotations

import json
import shutil
from pathlib import Path
from typing import Any

from harness import CliResult, TargetConfig, TestCase, load_json, make_temp_workspace, write_json
from phase2_helpers import (
    PHASE2_FIXTURES_DIR,
    assert_cli_fail,
    assert_cli_ok,
    extract_error_records,
    make_phase2_graph,
    parse_json_stdout,
    run_orch,
    write_phase2_graph,
)

AREA = "C1 Payload"
C1_FX = PHASE2_FIXTURES_DIR / "c1_contracts"
C1_ROLES = C1_FX / "roles"
C1_G = C1_FX / "graphs"
MOTIFS = (
    "01_sequential.json", "02_router.json", "03_fan_out_fan_in.json", "04_critique_loop.json",
    "05_tool_loop.json", "06_supervisor.json", "07_concurrent_panel.json", "08_debate.json",
)


def _llm_c(args_n: dict[str, Any]) -> dict[str, Any]:
    return {"type": "object", "required": {
        "content": {"type": "string"},
        "finishReason": {"type": "string", "enum": ["content_filter", "length", "stop", "tool_calls"]},
        "model": {"type": "string"},
        "roleId": {"type": "string", "enum": ["architect"]},
        "slot": {"type": "string"},
        "toolCalls": {"type": "array", "items": {"type": "object", "required": {
            "arguments": args_n, "id": {"type": "string"}, "name": {"type": "string"},
        }}},
    }}


def _rp(ws: Path, fn: str, content: str = "ok", tcs: list[dict[str, Any]] | None = None) -> Path:
    return write_json(ws / fn, {"schemaVersion": "1.0", "entries": [{
        "requestKey": "k1", "model": "mock-model", "chunks": [], "error": None,
        "response": {"model": "mock-model", "content": content, "finishReason": "stop", "toolCalls": tcs or [],
                     "usage": {"inputTokens": 10, "outputTokens": 6, "totalTokens": 16, "estimatedCostEur": 0.0001},
                     "rawMeta": None},
    }]})


def _wn(nid: str, path: str, content: str = "RAN", slot: str = "wo") -> dict[str, Any]:
    return {"id": nid, "category": "tool", "toolName": "dev_file_write",
            "config": {"toolArgs": {"path": path, "content": content}, "outputSlot": slot}}


def _g(ws: Path, fn: str, gid: str, nodes: list[dict[str, Any]], edges: list[dict[str, Any]],
       slots: dict[str, Any] | None = None) -> Path:
    return write_phase2_graph(ws, fn, make_phase2_graph(
        gid, slots=slots or {}, channels=[{"id": "ch", "semantics": "direct"}], nodes=nodes, edges=edges,
    ))


def _run_rp(cfg: TargetConfig, ws: Path, gp: Path, rp: Path, tp: Path) -> CliResult:
    return run_orch(cfg, ["run", str(gp), "--roles", str(C1_ROLES), "--mode", "replay",
                          "--replay-file", str(rp), "--trace", str(tp)], cwd=ws)


def t1_p2_c1_01_all_seven_constraints(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp, tp, rp = C1_G / "all7.json", wp / "t.json", C1_FX / "replay_structured.json"
        assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", str(C1_ROLES)], cwd=wp), "val")
        assert_cli_ok(_run_rp(cfg, wp, gp, rp, tp), "run")
        tr = load_json(tp)
        assert tr["status"] == "ok" and extract_error_records(tr) == []
        assert tr["finalState"]["slots"]["out_slot"] == '{"verdict":"pass","confidence":0.95}'


def t1_p2_c1_02_merge_router_consumer_pass(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp, tp = C1_G / "merge_router.json", wp / "t.json"
        assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", str(C1_ROLES)], cwd=wp), "val")
        assert_cli_ok(run_orch(cfg, ["run", str(gp), "--roles", str(C1_ROLES), "--mode", "mock", "--trace", str(tp)], cwd=wp), "run")
        tr = load_json(tp)
        assert tr["status"] == "ok" and extract_error_records(tr) == []
        merged = json.loads(tr["finalState"]["slots"]["merged"])
        assert "out_a" in merged and "out_b" in merged


def t1_p2_c1_03_role_output_contract_replay(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        gp, tp, rp = C1_G / "role_oc.json", wp / "t.json", C1_FX / "replay_structured.json"
        assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", str(C1_ROLES)], cwd=wp), "val")
        assert_cli_ok(_run_rp(cfg, wp, gp, rp, tp), "run")
        tr = load_json(tp)
        assert tr["status"] == "ok" and extract_error_records(tr) == []
        assert tr["finalState"]["slots"]["audit_result"] == '{"verdict":"pass","confidence":0.95}'


def t1_p2_c1_04_all_eight_motifs_contracted(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        (wp / "docs").mkdir(parents=True, exist_ok=True)
        (wp / "docs" / "spec.md").write_text("# Doc\n\ncsBarrier deterministic barrier.\n", encoding="utf-8")
        rp = C1_FX / "replay_motifs.json"
        for fn in MOTIFS:
            gp, tp = C1_FX / "motifs" / fn, wp / f"{Path(fn).stem}.json"
            assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", str(C1_ROLES)], cwd=wp), fn)
            assert_cli_ok(_run_rp(cfg, wp, gp, rp, tp), fn)
            tr = load_json(tp)
            assert tr["status"] == "ok" and extract_error_records(tr) == [], fn
            assert_cli_ok(run_orch(cfg, ["replay", str(tp), "--no-color"], cwd=wp), fn)
        for dm in ("panel", "debate", "devteam"):
            assert_cli_ok(run_orch(cfg, ["demo", "--motif", dm, "--mode", "mock", "--no-color"], cwd=wp), dm)


def t1_p2_c1_05_canonical_inspect_and_replay(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        ga, gb, rp = C1_G / "canon_a.json", C1_G / "canon_b.json", C1_FX / "replay_structured.json"
        assert ga.read_bytes() != gb.read_bytes()
        ra = assert_cli_ok(run_orch(cfg, ["inspect", str(ga), "--json"], cwd=wp))
        rb = assert_cli_ok(run_orch(cfg, ["inspect", str(gb), "--json"], cwd=wp))
        assert ra.stdout_bytes == rb.stdout_bytes
        ia, ib = parse_json_stdout(ra), parse_json_stdout(rb)
        assert ia == ib
        t1, t2, tb = wp / "t1.json", wp / "t2.json", wp / "tb.json"
        assert_cli_ok(_run_rp(cfg, wp, ga, rp, t1))
        assert_cli_ok(_run_rp(cfg, wp, ga, rp, t2))
        assert_cli_ok(_run_rp(cfg, wp, gb, rp, tb))
        assert t1.read_bytes() == t2.read_bytes()
        ta, trb = load_json(t1), load_json(tb)
        for k in ("events", "deltas", "finalState", "status"):
            assert ta[k] == trb[k], k
        r1 = assert_cli_ok(run_orch(cfg, ["replay", str(t1), "--no-color"], cwd=wp))
        r2 = assert_cli_ok(run_orch(cfg, ["replay", str(t1), "--no-color"], cwd=wp))
        assert r1.stdout_bytes == r2.stdout_bytes
        rj1 = parse_json_stdout(assert_cli_ok(run_orch(cfg, ["replay", str(t1), "--json"], cwd=wp)))
        rj2 = parse_json_stdout(assert_cli_ok(run_orch(cfg, ["replay", str(tb), "--json"], cwd=wp)))
        assert rj1["finalState"] == ta["finalState"] and rj1["finalState"] == rj2["finalState"]


def t2_p2_c1_01_unknown_constraint_rejected_at_load(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        bads = [{"type": "string", "pattern": "^[a-z]+$"}, {"type": "object", "additionalProperties": False},
                {"type": "string", "pckRegex": ".*"}, {"type": "int", "min": 10, "max": 5}, {}]
        for i, bc in enumerate(bads):
            mk = wp / f"ran_{i}.txt"
            gp = _g(wp, f"g_{i}.json", f"bad_{i}", [{"id": "s", "category": "start"}, _wn("w", mk.name), {"id": "e", "category": "end"}],
                    [{"id": "e1", "fromNode": "s", "toNode": "w", "kind": "control", "channelId": "ch", "payloadContract": bc},
                     {"id": "e2", "fromNode": "w", "toNode": "e", "kind": "data", "channelId": "ch"}])
            v = assert_cli_fail(run_orch(cfg, ["validate", str(gp)], cwd=wp), 1)
            r = assert_cli_fail(run_orch(cfg, ["run", str(gp), "--mode", "mock"], cwd=wp), 1)
            assert "payloadContract" in v.stderr and "payloadContract" in r.stderr and not mk.exists()

        broles = wp / "bad_roles"
        broles.mkdir(parents=True, exist_ok=True)
        for p in sorted(C1_ROLES.glob("*.json")):
            shutil.copy2(p, broles / p.name)
        arch = load_json(broles / "architect.json")
        arch["outputContract"] = {"type": "string", "pattern": "^ok$"}
        write_json(broles / "architect.json", arch)
        gr = _g(wp, "gr.json", "bad_role",
                [{"id": "s", "category": "start"}, {"id": "a", "category": "llm", "roleId": "architect"}, {"id": "e", "category": "end"}],
                [{"id": "e1", "fromNode": "s", "toNode": "a", "kind": "control", "channelId": "ch"},
                 {"id": "e2", "fromNode": "a", "toNode": "e", "kind": "data", "channelId": "ch"}], {"prompt": "hi"})
        rv = assert_cli_fail(run_orch(cfg, ["validate", str(gr), "--roles", str(broles)], cwd=wp), 1)
        assert "outputContract" in rv.stderr


def t2_p2_c1_02_type_and_required_violation_preserves_envelope(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        rp = _rp(wp, "rep.json", content="hello_str")
        g_req = _g(wp, "gr.json", "vreq",
                   [{"id": "s", "category": "start"}, {"id": "l", "category": "llm", "roleId": "architect"}, {"id": "e", "category": "end"}],
                   [{"id": "e1", "fromNode": "s", "toNode": "l", "kind": "control", "channelId": "ch",
                     "payloadContract": {"type": "object", "required": {"taskId": {"type": "string"}}}},
                    {"id": "e2", "fromNode": "l", "toNode": "e", "kind": "data", "channelId": "ch"}], {"prompt": "hi"})
        t_req = wp / "t_req.json"
        assert_cli_fail(_run_rp(cfg, wp, g_req, rp, t_req), 1)
        tr_req = load_json(t_req)
        assert tr_req["error"]["kind"] == "contract" and tr_req["error"]["code"] == "errPayloadContract"
        assert tr_req["error"]["meta"]["envelope"]["fromNode"] == "s"

        gt = make_phase2_graph(
            "vtype", slots={"prompt": "hi", "out": ""}, channels=[{"id": "ch", "semantics": "direct"}],
            nodes=[{"id": "s", "category": "start"}, {"id": "l", "category": "llm", "roleId": "architect", "writes": ["out"],
                   "config": {"outputSlot": "out"}}, {"id": "e", "category": "end"}],
            edges=[{"id": "e1", "fromNode": "s", "toNode": "l", "kind": "control", "channelId": "ch"},
                   {"id": "e2", "fromNode": "l", "toNode": "e", "kind": "data", "channelId": "ch",
                    "payloadContract": {"type": "object", "required": {"content": {"type": "int"}}}}],
        )
        t_type = wp / "t_type.json"
        assert_cli_fail(_run_rp(cfg, wp, write_phase2_graph(wp, "gt.json", gt), rp, t_type), 1)
        tr_type = load_json(t_type)
        assert tr_type["error"]["kind"] == "contract" and tr_type["error"]["code"] == "errPayloadContract"
        assert tr_type["error"]["meta"]["envelope"]["payload"]["content"] == "hello_str"

        gt["slots"]["err_log"] = {}
        gt["nodes"].append(_wn("err_sink", "err_inbox.txt", "{{inbox}}", "err_log"))
        gt["edges"].extend([
            {"id": "ee", "fromNode": "l", "toNode": "err_sink", "kind": "error", "channelId": "ch", "isErrorEdge": True},
            {"id": "ed", "fromNode": "err_sink", "toNode": "e", "kind": "control", "channelId": "ch"},
        ])
        t_err = wp / "t_err.json"
        assert_cli_ok(_run_rp(cfg, wp, write_phase2_graph(wp, "gte.json", gt), rp, t_err), "error route")
        assert load_json(t_err)["status"] == "ok"
        dump = (wp / "err_inbox.txt").read_text(encoding="utf-8")
        assert "errPayloadContract" in dump and "hello_str" in dump


def t2_p2_c1_03_enum_bounds_items_abort_before_consumer(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        args_c = {"type": "object", "required": {
            "mode": {"type": "string", "enum": ["fast", "safe"]},
            "score": {"type": "int", "min": 0, "max": 100},
            "tags": {"type": "array", "items": {"type": "string"}},
        }}
        cases = [("enum", {"mode": "turbo", "score": 50, "tags": ["a"]}),
                 ("min", {"mode": "fast", "score": -1, "tags": ["a"]}),
                 ("max", {"mode": "fast", "score": 101, "tags": ["a"]}),
                 ("items", {"mode": "fast", "score": 50, "tags": ["a", 99]})]
        for lbl, bad in cases:
            mk = wp / f"cons_{lbl}.txt"
            gp = _g(wp, f"g_{lbl}.json", f"v_{lbl}",
                    [{"id": "s", "category": "start"}, {"id": "p", "category": "llm", "roleId": "architect"},
                     _wn("c", mk.name), {"id": "e", "category": "end"}],
                    [{"id": "e1", "fromNode": "s", "toNode": "p", "kind": "control", "channelId": "ch"},
                     {"id": "e2", "fromNode": "p", "toNode": "c", "kind": "data", "channelId": "ch", "payloadContract": _llm_c(args_c)},
                     {"id": "e3", "fromNode": "c", "toNode": "e", "kind": "data", "channelId": "ch"}], {"prompt": "go"})
            rp = _rp(wp, f"rp_{lbl}.json", tcs=[{"id": "tc1", "name": "emit", "arguments": bad}])
            tp = wp / f"t_{lbl}.json"
            assert_cli_fail(_run_rp(cfg, wp, gp, rp, tp), 1, lbl)
            tr = load_json(tp)
            assert tr["error"]["kind"] == "contract" and tr["error"]["code"] == "errPayloadContract"
            assert tr["error"]["meta"]["envelope"]["payload"]["toolCalls"][0]["arguments"] == bad and not mk.exists()


def t2_p2_c1_04_role_output_contract_violation_pre_admission(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        mk = wp / "downstream_ran.txt"
        gp = _g(wp, "g.json", "viol_oc",
                [{"id": "s", "category": "start"},
                 {"id": "aud", "category": "llm", "roleId": "structured_auditor", "writes": ["ao"], "config": {"outputSlot": "ao"}},
                 _wn("after", mk.name), {"id": "e", "category": "end"}],
                [{"id": "e1", "fromNode": "s", "toNode": "aud", "kind": "control", "channelId": "ch"},
                 {"id": "e2", "fromNode": "aud", "toNode": "after", "kind": "data", "channelId": "ch"},
                 {"id": "e3", "fromNode": "after", "toNode": "e", "kind": "data", "channelId": "ch"}], {"prompt": "audit", "ao": ""})
        rp = _rp(wp, "bad_rp.json", content="plain", tcs=[{"id": "t1", "name": "emit", "arguments": {"verdict": "maybe", "confidence": 2.5}}])
        tp = wp / "t.json"
        assert_cli_fail(_run_rp(cfg, wp, gp, rp, tp), 1)
        tr = load_json(tp)
        assert tr["status"] == "error" and tr["error"]["kind"] == "contract" and tr["error"]["code"] == "errPayloadContract"
        errs = extract_error_records(tr)
        assert len(errs) == 1 and errs[0]["nodeId"] == "aud"
        assert errs[0]["meta"]["kind"] == "contract" and errs[0]["meta"]["code"] == "errPayloadContract"
        assert all(ev.get("kind") == "error" for ev in tr["events"])
        assert tr["finalState"]["slots"].get("ao", "") == "" and tr["deltas"] == [] and not mk.exists()


def t2_p2_c1_05_role_11_missing_output_contract(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        broles = wp / "r_missing"
        write_json(broles / "no_oc.json", {
            "schemaVersion": "1.1", "id": "no_oc", "name": "No OC", "interlocutorId": "no_oc",
            "color": "cyan", "systemPrompt": "Missing outputContract.", "model": "mock-model", "allowedTools": [], "meta": {},
        })
        mk = wp / "ran.txt"
        gp = _g(wp, "g.json", "missing_oc",
                [{"id": "s", "category": "start"}, {"id": "n", "category": "llm", "roleId": "no_oc"},
                 _wn("w", mk.name), {"id": "e", "category": "end"}],
                [{"id": "e1", "fromNode": "s", "toNode": "n", "kind": "control", "channelId": "ch"},
                 {"id": "e2", "fromNode": "n", "toNode": "w", "kind": "data", "channelId": "ch"},
                 {"id": "e3", "fromNode": "w", "toNode": "e", "kind": "data", "channelId": "ch"}], {"prompt": "hi"})
        v = assert_cli_fail(run_orch(cfg, ["validate", str(gp), "--roles", str(broles)], cwd=wp), 1)
        r = assert_cli_fail(run_orch(cfg, ["run", str(gp), "--roles", str(broles), "--mode", "mock"], cwd=wp), 1)
        assert "outputContract" in v.stderr and "outputContract" in r.stderr and not mk.exists()

        r10 = wp / "r_10"
        write_json(r10 / "no_oc.json", {
            "schemaVersion": "1.0", "id": "no_oc", "name": "Legacy 1.0", "interlocutorId": "no_oc",
            "color": "cyan", "systemPrompt": "Optional outputContract in 1.0.", "model": "mock-model", "allowedTools": [], "meta": {},
        })
        assert_cli_ok(run_orch(cfg, ["validate", str(gp), "--roles", str(r10)], cwd=wp), "1.0 role valid")


def get_cases() -> list[TestCase]:
    return [
        TestCase("T1-P2-C1-01", 1, AREA, "EdgeDef & NodeDef payloadContract cover all 7 constraints", t1_p2_c1_01_all_seven_constraints),
        TestCase("T1-P2-C1-02", 1, AREA, "ncMerge & ncRouter pass when incoming edge payloads conform", t1_p2_c1_02_merge_router_consumer_pass),
        TestCase("T1-P2-C1-03", 1, AREA, "1.1 RoleSpec.outputContract enforces structured output in replay", t1_p2_c1_03_role_output_contract_replay),
        TestCase("T1-P2-C1-04", 1, AREA, "All 8 motifs pass with PayloadContract in replay and mock demo", t1_p2_c1_04_all_eight_motifs_contracted),
        TestCase("T1-P2-C1-05", 1, AREA, "Canonical contract serialization and deterministic replay", t1_p2_c1_05_canonical_inspect_and_replay),
        TestCase("T2-P2-C1-01", 2, AREA, "Unknown or invalid PayloadConstraintKind rejected at load", t2_p2_c1_01_unknown_constraint_rejected_at_load),
        TestCase("T2-P2-C1-02", 2, AREA, "pckType/pckRequired violation yields ekContract & preserves envelope", t2_p2_c1_02_type_and_required_violation_preserves_envelope),
        TestCase("T2-P2-C1-03", 2, AREA, "pckEnum/pckMin/pckMax/pckItems violation aborts before consumer", t2_p2_c1_03_enum_bounds_items_abort_before_consumer),
        TestCase("T2-P2-C1-04", 2, AREA, "RoleSpec.outputContract violation rejected pre-admission", t2_p2_c1_04_role_output_contract_violation_pre_admission),
        TestCase("T2-P2-C1-05", 2, AREA, "1.1 RoleSpec missing outputContract fails closed at load", t2_p2_c1_05_role_11_missing_output_contract),
    ]
