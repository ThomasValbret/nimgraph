"""Tier 3: Cross-Feature Pairwise Combinations (16 tests: T3-01..T3-16)."""

from __future__ import annotations

import json
from pathlib import Path

from harness import (
    GRAPHS_DIR,
    ROLES_DIR,
    TargetConfig,
    TestCase,
    assert_juxtaposed_layout,
    assert_no_ansi,
    assert_stream_layout,
    build_tool_graph,
    copy_roles,
    load_json,
    make_temp_workspace,
    run_cli,
    seed_docs_workspace,
    seed_git_repo,
    seed_sqlite_db,
    write_json,
)


def t3_01_panel_juxtaposed_width90_ansi(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "motif_concurrent_panel.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--layout", "juxtaposed", "--width", "90", "--prompt", "Review plan"],
            cwd=ws,
            use_pty=True,
        )
        assert res.returncode == 0, res.stderr
        assert_juxtaposed_layout(res.stdout, max_width=90, expected_interlocutors=["architect", "reviewer", "sql_auditor"], require_color=True, min_distinct_colors=3)


def t3_02_panel_trace_then_replay_stream_nocolor(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tp = Path(ws) / "panel.json"
        r1 = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "motif_concurrent_panel.json"), "--mode", "mock", "--layout", "juxtaposed", "--width", "90", "--trace", str(tp)],
            cwd=ws,
        )
        assert r1.returncode == 0, r1.stderr
        r2 = run_cli(cfg.primary_cmd, ["replay", str(tp), "--layout", "stream", "--no-color"], cwd=ws)
        assert r2.returncode == 0, r2.stderr
        assert_no_ansi(r2.stdout)
        assert_stream_layout(r2.stdout, expected_interlocutors=["architect", "reviewer", "sql_auditor"], require_color=False)


def t3_03_debate_roles_and_slot_memory(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        roles_dir = copy_roles(Path(ws) / "roles")
        tp = Path(ws) / "debate.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "motif_debate.json"), "--roles", str(roles_dir), "--mode", "mock", "--prompt", "Memory slots", "--trace", str(tp)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        slots = load_json(tp)["finalState"]["slots"]
        assert "arch_r1" in slots and "rev_r1" in slots and "arch_r2" in slots and "consensus" in slots
        assert "Round 1" in slots["arch_r2"]


def t3_04_toolloop_dev_write_read_search(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        graph = build_tool_graph(
            "dev_chain",
            [
                ("w", "dev_file_write", {"path": "code.nim", "content": "let token = \"PAIRWISE_HIT\"\n"}, "w_out"),
                ("r", "dev_file_read", {"path": "code.nim"}, "r_out"),
                ("s", "dev_text_search", {"query": "PAIRWISE_HIT", "path": "."}, "s_out"),
            ],
        )
        gp = write_json(ws_p / "g.json", graph)
        tp = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--trace", str(tp)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        slots = load_json(tp)["finalState"]["slots"]
        assert slots["r_out"]["ok"] and slots["s_out"]["data"]["matches"][0]["file"] == "code.nim"


def t3_05_sql_plus_doc_extract_interop(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        seed_sqlite_db(ws_p / "db.sqlite", "clean")
        graph = build_tool_graph(
            "sql_doc",
            [
                ("de", "doc_extract", {"path": "docs/spec_sample.md", "target": "## Section Two"}, "doc_out"),
                ("ss", "sql_schema", {"db": "db.sqlite"}, "sch_out"),
                ("sc", "sql_check", {"db": "db.sqlite", "assertions": ["SELECT count(*) >= 2 FROM users"]}, "chk_out"),
            ],
        )
        gp = write_json(ws_p / "g.json", graph)
        tp = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--trace", str(tp)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        slots = load_json(tp)["finalState"]["slots"]
        assert "R9:" in slots["doc_out"]["data"]["content"]
        assert slots["chk_out"]["data"]["integrity"] == "ok"


def t3_06_fanout_web_and_doc_barrier(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        graph = {
            "schemaVersion": "1.0",
            "id": "fan_web_doc",
            "name": "Parallel Web + Doc Research",
            "motif": "fanOutFanIn",
            "maxSteps": 16,
            "slots": {},
            "nodes": [
                {"id": "start", "category": "ncStart", "meta": {}},
                {"id": "web_b", "category": "ncTool", "toolName": "web_search", "toolArgs": {"query": "barrier", "limit": 2}, "outputSlot": "web_hits", "meta": {}},
                {"id": "doc_b", "category": "ncTool", "toolName": "doc_search", "toolArgs": {"path": ".", "query": "schemaVersion"}, "outputSlot": "doc_hits", "meta": {}},
                {"id": "merge", "category": "ncMerge", "outputSlot": "combined", "meta": {}},
                {"id": "end", "category": "ncEnd", "meta": {}},
            ],
            "edges": [
                {"id": "e1", "from": "start", "to": "web_b", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
                {"id": "e2", "from": "start", "to": "doc_b", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
                {"id": "e3", "from": "web_b", "to": "merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e4", "from": "doc_b", "to": "merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e5", "from": "merge", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
            ],
            "meta": {},
        }
        gp = write_json(ws_p / "g.json", graph)
        tp = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--concurrency", "2", "--trace", str(tp)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        combined = json.loads(load_json(tp)["finalState"]["slots"]["combined"])
        assert "web_hits" in combined and "doc_hits" in combined


def t3_07_sql_check_failure_d6_fallback_write(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "bad.db", "violating")
        graph = build_tool_graph(
            "sql_d6",
            [("sc", "sql_check", {"db": "bad.db", "assertions": ["SELECT count(*) = 0 FROM accounts WHERE balance < 0"]}, "sc_out")],
            error_recovery_path="sql_audit_failure.md",
        )
        gp = write_json(ws_p / "g.json", graph)
        tp = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--trace", str(tp)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        assert (ws_p / "sql_audit_failure.md").is_file()
        assert any(ev["kind"] == "error" for ev in load_json(tp)["events"])


def t3_08_critique_loop_with_tight_budget(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tp = Path(ws) / "crit_b.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "motif_critique_loop.json"), "--mode", "mock", "--max-budget-eur", "0.00004", "--trace", str(tp)],
            cwd=ws,
        )
        assert res.returncode in (0, 1)
        trace = load_json(tp)
        usage = trace["usage"]
        assert usage["spentEur"] <= 0.00004
        if usage["requestCount"] >= 1:
            assert usage["spentEur"] > 0.0, f"Expected positive spentEur with requestCount={usage['requestCount']}"
        else:
            assert res.returncode == 1 and "budget" in res.stderr.lower(), (
                f"Expected pre-flight budget fail-closed diagnostic when requestCount == 0, got rc={res.returncode}, stderr={res.stderr!r}"
            )
            assert trace.get("status") == "error" and any(
                ev.get("kind") == "error" and "budget" in ev.get("text", "").lower()
                for ev in trace.get("events", [])
            ), "Expected budget error event in trace when blocked pre-flight"


def t3_09_supervisor_concurrency_checkpoint_inspect(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        cp = Path(ws) / "sup_ckpt.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "motif_supervisor.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--concurrency", "4", "--checkpoint", str(cp)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        insp = run_cli(cfg.primary_cmd, ["inspect", str(cp)], cwd=ws)
        assert insp.returncode == 0 and "checkpoint" in insp.stdout.lower() and "1.1" in insp.stdout


def t3_10_validate_roles_bad_schema_fails_closed(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        roles_dir = copy_roles(Path(ws) / "roles", include_bad=True)
        res = run_cli(
            cfg.primary_cmd,
            ["validate", str(GRAPHS_DIR / "valid_basic.json"), "--roles", str(roles_dir)],
            cwd=ws,
        )
        assert res.returncode == 1
        assert "schemaVersion" in res.stderr


def t3_11_demo_devteam_nocolor_trace_inspect(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tp = Path(ws) / "devteam.json"
        res = run_cli(
            cfg.primary_cmd,
            ["demo", "--motif", "devteam", "--mode", "mock", "--no-color", "--trace", str(tp)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert_no_ansi(res.stdout)
        insp = run_cli(cfg.primary_cmd, ["inspect", str(tp)], cwd=ws)
        assert insp.returncode == 0 and "trace" in insp.stdout.lower()


def t3_12_git_plus_doc_check_sequential(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_git_repo(ws_p, with_dirty_file=True)
        seed_docs_workspace(ws_p, include_broken_link=False)
        graph = build_tool_graph(
            "git_doc",
            [
                ("gs", "dev_git_status", {}, "gs_out"),
                ("gd", "dev_git_diff", {}, "gd_out"),
                ("dc", "doc_check", {"path": "."}, "dc_out"),
            ],
        )
        gp = write_json(ws_p / "g.json", graph)
        tp = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--trace", str(tp)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        slots = load_json(tp)["finalState"]["slots"]
        assert "sample.nim" in slots["gs_out"]["data"]["output"]
        assert slots["dc_out"]["data"]["passed"] is True


def t3_13_web_ssrf_recovery_d6_toolloop(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        graph = {
            "schemaVersion": "1.0",
            "id": "ssrf_recover",
            "name": "SSRF Error Recovery",
            "motif": "toolLoop",
            "maxSteps": 16,
            "slots": {},
            "nodes": [
                {"id": "start", "category": "ncStart", "meta": {}},
                {"id": "fetch_bad", "category": "ncTool", "toolName": "web_fetch", "toolArgs": {"url": "http://127.0.0.1/admin"}, "outputSlot": "fetch_out", "meta": {}},
                {"id": "safe_reply", "category": "ncLlm", "roleId": "researcher", "interlocutorId": "researcher", "promptTemplate": "Handled SSRF safely", "outputSlot": "final_msg", "meta": {}},
                {"id": "end", "category": "ncEnd", "meta": {}},
            ],
            "edges": [
                {"id": "e1", "from": "start", "to": "fetch_bad", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
                {"id": "e2", "from": "fetch_bad", "to": "end", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e_err", "from": "fetch_bad", "to": "safe_reply", "kind": "mkError", "semantics": "csDirect", "meta": {}},
                {"id": "e3", "from": "safe_reply", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
            ],
            "meta": {},
        }
        gp = write_json(ws_p / "g.json", graph)
        tp = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--trace", str(tp)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        trace = load_json(tp)
        assert trace["finalState"]["slots"]["fetch_out"]["ok"] is False
        assert "Handled SSRF safely" in trace["finalState"]["slots"]["final_msg"]


def t3_14_panel_trace_replay_two_widths(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tp = Path(ws) / "panel_w.json"
        r0 = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "motif_concurrent_panel.json"), "--mode", "mock", "--trace", str(tp)], cwd=ws)
        assert r0.returncode == 0, r0.stderr
        r72 = run_cli(cfg.primary_cmd, ["replay", str(tp), "--layout", "juxtaposed", "--width", "72", "--no-color"], cwd=ws)
        r120 = run_cli(cfg.primary_cmd, ["replay", str(tp), "--layout", "juxtaposed", "--width", "120", "--no-color"], cwd=ws)
        assert r72.returncode == 0 and r120.returncode == 0
        assert_juxtaposed_layout(r72.stdout, max_width=72, require_color=False)
        assert_juxtaposed_layout(r120.stdout, max_width=120, require_color=False)


def t3_15_cross_binary_run_and_replay(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tp = Path(ws) / "cross.json"
        runner_cmd = cfg.secondary_cmd or cfg.primary_cmd
        r_run = run_cli(runner_cmd, ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--no-color", "--trace", str(tp)], cwd=ws)
        assert r_run.returncode == 0, r_run.stderr
        r_rep = run_cli(cfg.primary_cmd, ["replay", str(tp), "--no-color"], cwd=ws)
        assert r_rep.returncode == 0, r_rep.stderr
        assert r_rep.stdout == r_run.stdout


def t3_16_parallel_failing_tools_no_exception_leak(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "app.db", "clean")
        graph = {
            "schemaVersion": "1.0",
            "id": "par_fail",
            "name": "Parallel Tool Failures",
            "motif": "fanOutFanIn",
            "maxSteps": 16,
            "slots": {},
            "nodes": [
                {"id": "start", "category": "ncStart", "meta": {}},
                {"id": "bad_sql", "category": "ncTool", "toolName": "sql_query", "toolArgs": {"db": "app.db", "sql": "DROP TABLE users"}, "outputSlot": "sql_out", "meta": {}},
                {"id": "bad_sh", "category": "ncTool", "toolName": "dev_shell", "toolArgs": {"command": "exit 7"}, "outputSlot": "sh_out", "meta": {}},
                {"id": "end", "category": "ncEnd", "meta": {}},
            ],
            "edges": [
                {"id": "e1", "from": "start", "to": "bad_sql", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
                {"id": "e2", "from": "start", "to": "bad_sh", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
                {"id": "e3", "from": "bad_sql", "to": "end", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e4", "from": "bad_sh", "to": "end", "kind": "mkData", "semantics": "csDirect", "meta": {}},
            ],
            "meta": {},
        }
        gp = write_json(ws_p / "g.json", graph)
        tp = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--concurrency", "2", "--trace", str(tp)], cwd=ws_p)
        assert res.returncode == 1
        assert "Traceback" not in res.stderr
        slots = load_json(tp)["finalState"]["slots"]
        assert slots["sql_out"]["ok"] is False


def get_cases() -> list[TestCase]:
    return [
        TestCase("T3-01", 3, "Pairwise", "concurrentPanel + juxtaposed width 90 + ANSI", t3_01_panel_juxtaposed_width90_ansi),
        TestCase("T3-02", 3, "Pairwise", "concurrentPanel trace -> replay stream --no-color", t3_02_panel_trace_then_replay_stream_nocolor),
        TestCase("T3-03", 3, "Pairwise", "debate + RoleSpec JSON + slot inter-turn memory", t3_03_debate_roles_and_slot_memory),
        TestCase("T3-04", 3, "Pairwise", "toolLoop dev_file_write -> read -> text_search", t3_04_toolloop_dev_write_read_search),
        TestCase("T3-05", 3, "Pairwise", "doc_extract + sql_schema + sql_check interop", t3_05_sql_plus_doc_extract_interop),
        TestCase("T3-06", 3, "Pairwise", "fanOutFanIn web_search + doc_search + csBarrier", t3_06_fanout_web_and_doc_barrier),
        TestCase("T3-07", 3, "Pairwise", "sql_check fail -> D6 mkError -> dev_file_write report", t3_07_sql_check_failure_d6_fallback_write),
        TestCase("T3-08", 3, "Pairwise", "critiqueLoop + --max-budget-eur guard", t3_08_critique_loop_with_tight_budget),
        TestCase("T3-09", 3, "Pairwise", "supervisor + concurrency 4 + checkpoint + inspect", t3_09_supervisor_concurrency_checkpoint_inspect),
        TestCase("T3-10", 3, "Pairwise", "validate --roles rejects RoleSpec bad schemaVersion", t3_10_validate_roles_bad_schema_fails_closed),
        TestCase("T3-11", 3, "Pairwise", "demo devteam --no-color + trace + inspect", t3_11_demo_devteam_nocolor_trace_inspect),
        TestCase("T3-12", 3, "Pairwise", "dev_git_status/diff + doc_check sequential", t3_12_git_plus_doc_check_sequential),
        TestCase("T3-13", 3, "Pairwise", "web_fetch SSRF error + D6 toolLoop recovery", t3_13_web_ssrf_recovery_d6_toolloop),
        TestCase("T3-14", 3, "Pairwise", "concurrentPanel trace replayed at width 72 & 120", t3_14_panel_trace_replay_two_widths),
        TestCase("T3-15", 3, "Pairwise", "cross-binary run (nimgraph) -> replay (orch)", t3_15_cross_binary_run_and_replay),
        TestCase("T3-16", 3, "Pairwise", "parallel sql_query write-block + dev_shell fail", t3_16_parallel_failing_tools_no_exception_leak),
    ]
