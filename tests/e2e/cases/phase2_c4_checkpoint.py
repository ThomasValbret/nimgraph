"""Phase 2 E2E tests for C4 Multi-Run Checkpoint 1.1 & Resume (docs/SPEC2.md §9)."""

from __future__ import annotations

import json
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

from harness import ROLES_DIR, TargetConfig, TestCase, make_temp_workspace
from phase2_helpers import (
    PHASE2_SCHEMA_VERSION,
    V1_SCHEMA_VERSION,
    assert_cli_fail,
    assert_cli_ok,
    detect_cli_flag,
    extract_error_records,
    load_phase2_fixture,
    make_payload_contract,
    make_phase2_role,
    make_phase2_roles_dir,
    parse_json_stdout,
    parse_ndjson,
    run_orch,
    write_phase2_graph,
)

AREA = "C4 Checkpoint"
C4_KEYS = ("activations", "inTransitEnvelopes", "completedAttempts", "unknownEffects")
FRAGILITY = ("pre_barrier", "post_barrier", "pre_checkpoint", "post_checkpoint", "pre_publish", "post_publish")
_HELP: dict[tuple[str, ...], str] = {}


def _rj(p: Path) -> dict:
    return json.loads(p.read_text(encoding="utf-8"))


def _lf(name: str) -> dict:
    return load_phase2_fixture("c4_checkpoint", name)


def _roles11(ws: Path) -> Path:
    c = make_payload_contract(kind="object", required=["content", "roleId"], properties={"content": {"type": "string"}, "roleId": {"type": "string"}})
    return make_phase2_roles_dir(ws / "roles_11", roles=[make_phase2_role(r, color=col, output_contract=c) for r, col in (("architect", "cyan"), ("developer", "green"), ("reviewer", "yellow"), ("moderator", "magenta"))])


def _resume_cmd(cfg: TargetConfig, gp: Path, cp: Path, extra: list[str]) -> list[str]:
    ht = _HELP.get(cfg.primary_cmd)
    if ht is None:
        r = assert_cli_ok(run_orch(cfg, ["--help"]), "orch --help")
        ht = f"{r.stdout}\n{r.stderr}"
        _HELP[cfg.primary_cmd] = ht
    if re.search(r"(?<![A-Za-z0-9_-])resume(?![A-Za-z0-9_-])", ht):
        hr = assert_cli_ok(run_orch(cfg, ["resume", "--help"]), "orch resume --help")
        return (["resume", str(cp), "--graph", str(gp)] if "--graph" in f"{hr.stdout}\n{hr.stderr}" else ["resume", str(gp), str(cp)]) + extra
    return ["run", str(gp), detect_cli_flag(cfg, "run", ["--resume", "--resume-from"]), str(cp)] + extra


def _int_flag(cfg: TargetConfig) -> str:
    return detect_cli_flag(cfg, "run", ["--interrupt-at", "--fault-inject", "--stop-at"])


def _ev_flag(cfg: TargetConfig) -> str | None:
    r = run_orch(cfg, ["run", "--help"])
    txt = f"{r.stdout}\n{r.stderr}" if r.returncode == 0 else ""
    for f in ("--events", "--event-sink"):
        if re.search(rf"(?<![A-Za-z0-9_-]){re.escape(f)}(?![A-Za-z0-9_-])", txt):
            return f
    return None


def _base(cfg: TargetConfig, ws: Path, fx: str, roles: Path, tag: str) -> tuple[Path, dict, dict, Path]:
    gp = write_phase2_graph(ws, f"{tag}_g.json", _lf(fx))
    tp, cp = ws / f"{tag}_tr.json", ws / f"{tag}_cp.json"
    assert_cli_ok(run_orch(cfg, ["run", str(gp), "--roles", str(roles), "--mode", "mock", "--trace", str(tp), "--checkpoint", str(cp)], cwd=ws), tag)
    return gp, _rj(tp), _rj(cp), cp


def _akeys(items: list) -> list[str]:
    out: list[str] = []
    for it in items:
        if isinstance(it, dict):
            a = it.get("activationId", it)
            out.append(f"{a.get('runId','')}:{a.get('nodeId','')}:{a.get('branch','')}:{a.get('attempt','')}" if isinstance(a, dict) else json.dumps(it, sort_keys=True))
        else:
            out.append(str(it))
    return out


def t1_p2_c4_01(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        _, _, ck, cp = _base(cfg, ws, "sequential_3step.json", _roles11(ws), "c401")
        assert ck.get("schemaVersion") == PHASE2_SCHEMA_VERSION
        assert ck.get("graphId") == "c4_sequential_3step" and ck.get("status") == "completed"
        for k in C4_KEYS:
            assert k in ck, f"Missing C4.1 field {k!r}"
        assert isinstance(ck["activations"], (list, dict)) and isinstance(ck["inTransitEnvelopes"], list)
        assert isinstance(ck["completedAttempts"], list) and len(ck["completedAttempts"]) >= 3
        assert isinstance(ck["unknownEffects"], list) and len(ck["unknownEffects"]) == 0
        ins = assert_cli_ok(run_orch(cfg, ["inspect", str(cp)], cwd=ws), "inspect")
        assert PHASE2_SCHEMA_VERSION in ins.stdout and "checkpoint" in ins.stdout.lower()
        pj = parse_json_stdout(assert_cli_ok(run_orch(cfg, ["inspect", str(cp), "--json"], cwd=ws), "inspect --json"))
        assert pj.get("artifact") == "Checkpoint" and pj.get("schemaVersion") == PHASE2_SCHEMA_VERSION


def t1_p2_c4_02(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        roles = _roles11(ws)
        gp, btr, _, _ = _base(cfg, ws, "sequential_3step.json", roles, "c402")
        breqs = btr["usage"]["requestCount"]
        assert breqs >= 3
        iflag, mcp, mtp = _int_flag(cfg), ws / "mid_cp.json", ws / "mid_tr.json"
        mr = run_orch(cfg, ["run", str(gp), "--roles", str(roles), "--mode", "mock", iflag, "post_checkpoint", "--trace", str(mtp), "--checkpoint", str(mcp)], cwd=ws)
        assert not mr.timed_out and mcp.is_file()
        mreqs = _rj(mtp)["usage"]["requestCount"]
        assert mreqs < breqs
        rtp, rcp = ws / "res_tr.json", ws / "res_cp.json"
        assert_cli_ok(run_orch(cfg, _resume_cmd(cfg, gp, mcp, ["--roles", str(roles), "--mode", "mock", "--trace", str(rtp), "--checkpoint", str(rcp)]), cwd=ws), "resume")
        rtr = _rj(rtp)
        assert rtr["finalState"]["slots"] == btr["finalState"]["slots"]
        assert mreqs + rtr["usage"]["requestCount"] == breqs
        ks = _akeys(_rj(rcp).get("completedAttempts", []))
        assert len(ks) == len(set(ks)), f"Duplicate completedAttempts: {ks}"


def t1_p2_c4_03(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        roles = _roles11(ws)
        gp, btr, _, _ = _base(cfg, ws, "sequential_3step.json", roles, "c403")
        bslots, breqs = btr["finalState"]["slots"], btr["usage"]["requestCount"]
        iflag = _int_flag(cfg)
        _ = _resume_cmd(cfg, gp, ws / "x.json", [])
        for pt in FRAGILITY:
            cp, pt_tr, rt = ws / f"cp_{pt}.json", ws / f"pt_{pt}.json", ws / f"rt_{pt}.json"
            pr = run_orch(cfg, ["run", str(gp), "--roles", str(roles), "--mode", "mock", iflag, pt, "--trace", str(pt_tr), "--checkpoint", str(cp)], cwd=ws)
            assert not pr.timed_out and cp.is_file() and _rj(cp).get("schemaVersion") == PHASE2_SCHEMA_VERSION
            preqs = _rj(pt_tr)["usage"]["requestCount"] if pt_tr.is_file() else 0
            assert_cli_ok(run_orch(cfg, _resume_cmd(cfg, gp, cp, ["--roles", str(roles), "--mode", "mock", "--trace", str(rt)]), cwd=ws), pt)
            rtr = _rj(rt)
            assert rtr["finalState"]["slots"] == bslots and preqs + rtr["usage"]["requestCount"] == breqs


def t1_p2_c4_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        gp = write_phase2_graph(ws, "s1.json", _lf("sequential_3step_v1.json"))
        cp1 = write_phase2_graph(ws, "c1.json", _lf("ckpt_v1_valid.json"))
        rtp, rcp = ws / "rv1_tr.json", ws / "rv1_cp.json"
        assert_cli_ok(run_orch(cfg, _resume_cmd(cfg, gp, cp1, ["--roles", str(ROLES_DIR), "--mode", "mock", "--trace", str(rtp), "--checkpoint", str(rcp)]), cwd=ws), "v1 resume")
        rtr, rcp_d = _rj(rtp), _rj(rcp)
        sl = rtr["finalState"]["slots"]
        assert sl.get("slot_a") == "step_a_v1_output" and sl.get("slot_b") and sl.get("slot_c")
        assert rtr["usage"]["requestCount"] == 2 and rcp_d.get("schemaVersion") == PHASE2_SCHEMA_VERSION
        for k in C4_KEYS:
            assert k in rcp_d


def t1_p2_c4_05(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        roles = _roles11(ws)
        gp, btr, _, _ = _base(cfg, ws, "fanout_barrier.json", roles, "c405")
        iflag, mcp, mtp = _int_flag(cfg), ws / "fo_mcp.json", ws / "fo_mtr.json"
        mr = run_orch(cfg, ["run", str(gp), "--roles", str(roles), "--mode", "mock", iflag, "post_barrier", "--trace", str(mtp), "--checkpoint", str(mcp)], cwd=ws)
        assert not mr.timed_out and mcp.is_file()
        mc = _rj(mcp)
        assert mc.get("schemaVersion") == PHASE2_SCHEMA_VERSION and (bool(mc.get("inTransitEnvelopes")) or bool(mc.get("channelStates")))
        rtp = ws / "fo_rtr.json"
        assert_cli_ok(run_orch(cfg, _resume_cmd(cfg, gp, mcp, ["--roles", str(roles), "--mode", "mock", "--trace", str(rtp)]), cwd=ws), "resume fanout")
        assert _rj(rtp)["finalState"]["slots"] == btr["finalState"]["slots"]


def t2_p2_c4_01(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        roles = _roles11(ws)
        gp, btr, _, _ = _base(cfg, ws, "sequential_3step.json", roles, "j03")
        ck = _lf("ckpt_v1_1_unknown_effect.json")
        if btr.get("graphHash"):
            ck["graphHash"] = btr["graphHash"]
        cp, rtp, evp = write_phase2_graph(ws, "j03_cp.json", ck), ws / "j03_r.json", ws / "j03_e.ndjson"
        extra = ["--roles", str(roles), "--mode", "mock", "--trace", str(rtp)] + ([_ev_flag(cfg), str(evp)] if _ev_flag(cfg) else [])
        res = run_orch(cfg, _resume_cmd(cfg, gp, cp, extra), cwd=ws)
        assert not res.timed_out and rtp.is_file()
        rtr = _rj(rtp)
        assert rtr["usage"]["requestCount"] == 0 and rtr["finalState"]["slots"].get("slot_b") is None and rtr.get("status") != "ok"
        errs = extract_error_records(rtr) + (extract_error_records(parse_ndjson(evp)) if evp.is_file() else [])
        blob = json.dumps(rtr).lower() + (evp.read_text(encoding="utf-8").lower() if evp.is_file() else "")
        assert "unknown" in blob or any("unknown" in json.dumps(e).lower() for e in errs)


def t2_p2_c4_02(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        roles = _roles11(ws)
        gp, _, ck11, cp11 = _base(cfg, ws, "sequential_3step.json", roles, "ver")
        assert ck11.get("schemaVersion") == PHASE2_SCHEMA_VERSION and ck11.get("schemaVersion") != V1_SCHEMA_VERSION
        ins11 = parse_json_stdout(assert_cli_ok(run_orch(cfg, ["inspect", str(cp11), "--json"], cwd=ws), "inspect 1.1"))
        assert ins11.get("artifact") == "Checkpoint" and ins11.get("schemaVersion") == PHASE2_SCHEMA_VERSION

        bad_paths: list[tuple[object, Path]] = []
        for idx, bad in enumerate(("1.2", "0.9", "", None, "__MISSING__")):
            mut = dict(ck11)
            if bad == "__MISSING__":
                mut.pop("schemaVersion", None)
            else:
                mut["schemaVersion"] = bad
            mp = write_phase2_graph(ws, f"ck_bad_{idx}.json", mut)
            bad_paths.append((bad, mp))
            for argv in (["inspect", str(mp)], ["inspect", str(mp), "--json"]):
                res = assert_cli_fail(run_orch(cfg, argv, cwd=ws), 1, f"bad ver {bad!r} inspect")
                low = res.stderr.lower()
                assert ("version" in low or "schemaversion" in low) and not res.stdout.strip(), f"{bad!r}: out={res.stdout!r} err={res.stderr!r}"

        for bad, mp in bad_paths:
            res = assert_cli_fail(run_orch(cfg, _resume_cmd(cfg, gp, mp, ["--roles", str(roles), "--mode", "mock"]), cwd=ws), 1, f"bad ver {bad!r} resume")
            low = res.stderr.lower()
            assert ("version" in low or "schemaversion" in low) and not res.stdout.strip(), f"{bad!r}: out={res.stdout!r} err={res.stderr!r}"

        gp10 = write_phase2_graph(ws, "g10_strict.json", _lf("sequential_3step_v1.json"))
        ck10 = _lf("ckpt_v1_valid.json")
        bad_10_cases = (
            ("bad_act_type", gp10, dict(ck10, activations=123)),
            ("bad_unknown_type", gp10, dict(ck10, unknownEffects="bad")),
            ("v10_with_v11_unknowns", gp10, dict(ck10, unknownEffects=[{"activationId": {"runId": "cli-run", "nodeId": "step_b", "branch": "main", "attempt": 1}, "epoch": 1, "effectKind": "llm", "status": "unknown", "reason": "timeout"}])),
            ("state_ver_12", gp10, dict(ck10, state=dict(ck10["state"], schemaVersion="1.2"))),
            ("state_ver_11_on_10", gp10, dict(ck10, state=dict(ck10["state"], schemaVersion=PHASE2_SCHEMA_VERSION))),
            ("graph_ver_mismatch", gp, ck10),
        )
        for lbl, g_use, ck_obj in bad_10_cases:
            bp = write_phase2_graph(ws, f"ck10_{lbl}.json", ck_obj)
            res = assert_cli_fail(run_orch(cfg, _resume_cmd(cfg, g_use, bp, ["--roles", str(ROLES_DIR), "--mode", "mock"]), cwd=ws), 1, lbl)
            assert res.stderr.strip() and not res.stdout.strip(), f"{lbl}: out={res.stdout!r} err={res.stderr!r}"


def t2_p2_c4_03(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        roles = _roles11(ws)
        g = _lf("sequential_3step.json")
        gp, _, ck, _ = _base(cfg, ws, "sequential_3step.json", roles, "mm")
        for label, g_use, ck_obj in (
            ("id", gp, dict(ck, graphId="other_graph_id")),
            ("hash", write_phase2_graph(ws, "alt.json", dict(g, maxSteps=99)), dict(ck, graphHash="00000000deadbeef") if "graphHash" in ck else dict(ck)),
        ):
            cp, tr = write_phase2_graph(ws, f"{label}_cp.json", ck_obj), ws / f"{label}_tr.json"
            res = assert_cli_fail(run_orch(cfg, _resume_cmd(cfg, g_use, cp, ["--roles", str(roles), "--mode", "mock", "--trace", str(tr)]), cwd=ws), 1, label)
            assert res.stderr.strip() and (not tr.is_file() or _rj(tr)["usage"]["requestCount"] == 0)


def t2_p2_c4_04(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        roles = _roles11(ws)
        gp, _, ck, _ = _base(cfg, ws, "sequential_3step.json", roles, "cor")
        no_act = dict(ck)
        no_act.pop("activations", None)
        for lbl, obj in (("missing_act", no_act), ("bad_status", dict(ck, status="corrupt_status")), ("bad_act_type", dict(ck, activations=123))):
            bp = write_phase2_graph(ws, f"{lbl}.json", obj)
            res = assert_cli_fail(run_orch(cfg, _resume_cmd(cfg, gp, bp, ["--roles", str(roles), "--mode", "mock"]), cwd=ws), 1, lbl)
            assert res.stderr.strip()


def t2_p2_c4_05(cfg: TargetConfig) -> None:
    with make_temp_workspace() as w:
        ws = Path(w)
        roles = _roles11(ws)
        gp, btr, done, dp = _base(cfg, ws, "sequential_3step.json", roles, "term")
        assert done.get("status") == "completed"
        for cp, tp, check_eq in ((dp, ws / "rd.json", True), (write_phase2_graph(ws, "fail.json", dict(done, status="failed", readyNodes=[])), ws / "rf.json", False)):
            r = run_orch(cfg, _resume_cmd(cfg, gp, cp, ["--roles", str(roles), "--mode", "mock", "--trace", str(tp)]), cwd=ws)
            assert not r.timed_out and r.returncode in (0, 1)
            if tp.is_file():
                tr = _rj(tp)
                assert tr["usage"]["requestCount"] == 0
                if check_eq and r.returncode == 0:
                    assert tr["finalState"]["slots"] == btr["finalState"]["slots"]


def get_cases() -> list[TestCase]:
    return [
        TestCase("T1-P2-C4-01", 1, AREA, "1.1 checkpoint persists activations/envelopes/attempts/unknowns and inspects", t1_p2_c4_01),
        TestCase("T1-P2-C4-02", 1, AREA, "Resume skips already-completed LLM attempts with zero duplicates", t1_p2_c4_02),
        TestCase("T1-P2-C4-03", 1, AREA, "Interruption & resume across all 6 C4.4 fragility points matches continuous run", t1_p2_c4_03),
        TestCase("T1-P2-C4-04", 1, AREA, "Forward-read compatibility: 1.1 binary resumes 1.0 checkpoint cleanly", t1_p2_c4_04),
        TestCase("T1-P2-C4-05", 1, AREA, "Resume preserves in-transit csQueue and csBarrier envelopes across fanout/merge", t1_p2_c4_05),
        TestCase("T2-P2-C4-01", 2, AREA, "J03 unknown-outcome external effect exposed on resume without auto-retry", t2_p2_c4_01),
        TestCase("T2-P2-C4-02", 2, AREA, "1.1 checkpoint emission, unsupported version rejection, and 1.0 strictness", t2_p2_c4_02),
        TestCase("T2-P2-C4-03", 2, AREA, "Resume with mismatched graphId or graphHash fails closed with 0 nodes", t2_p2_c4_03),
        TestCase("T2-P2-C4-04", 2, AREA, "Corrupted 1.1 checkpoint missing activations or invalid status fails closed", t2_p2_c4_04),
        TestCase("T2-P2-C4-05", 2, AREA, "Resume on completed or failed checkpoint performs 0 duplicate provider calls", t2_p2_c4_05),
    ]
