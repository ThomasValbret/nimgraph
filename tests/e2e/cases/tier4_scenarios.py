"""Tier 4: Real-World Application Scenarios (6 end-to-end user journeys: T4-01..T4-06)."""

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
    build_tool_graph,
    copy_roles,
    load_json,
    make_temp_workspace,
    run_cli,
    seed_docs_workspace,
    seed_dummy_keys,
    seed_git_repo,
    seed_sqlite_db,
    write_json,
)


def t4_01_architecture_review_panel(cfg: TargetConfig) -> None:
    """Multi-Interlocutor Architecture Review Panel -> inspect -> replay --no-color."""
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        roles_dir = copy_roles(ws_p / "roles")
        trace_path = ws_p / "panel_trace.json"

        run_res = run_cli(
            cfg.primary_cmd,
            [
                "run",
                str(GRAPHS_DIR / "motif_concurrent_panel.json"),
                "--roles",
                str(roles_dir),
                "--mode",
                "mock",
                "--layout",
                "juxtaposed",
                "--width",
                "100",
                "--concurrency",
                "3",
                "--prompt",
                "Evaluate nimgraph three-plane architecture",
                "--trace",
                str(trace_path),
            ],
            cwd=ws_p,
            use_pty=True,
        )
        assert run_res.returncode == 0, run_res.stderr
        assert_juxtaposed_layout(
            run_res.stdout,
            max_width=100,
            expected_interlocutors=["architect", "reviewer", "sql_auditor"],
            require_color=True,
            min_distinct_colors=3,
        )

        insp_res = run_cli(cfg.primary_cmd, ["inspect", str(trace_path)], cwd=ws_p)
        assert insp_res.returncode == 0 and "1.0" in insp_res.stdout and "trace" in insp_res.stdout.lower()

        rep_res = run_cli(
            cfg.primary_cmd,
            ["replay", str(trace_path), "--layout", "juxtaposed", "--width", "100", "--no-color"],
            cwd=ws_p,
        )
        assert rep_res.returncode == 0, rep_res.stderr
        assert_no_ansi(rep_res.stdout)
        assert_juxtaposed_layout(
            rep_res.stdout,
            max_width=100,
            expected_interlocutors=["architect", "reviewer", "sql_auditor"],
            require_color=False,
        )


def t4_02_devteam_feature_and_doc_audit(cfg: TargetConfig) -> None:
    """Automated Dev-Team Feature & Doc Audit Pipeline."""
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_git_repo(ws_p, with_dirty_file=True)
        seed_docs_workspace(ws_p, include_broken_link=True)
        roles_dir = copy_roles(ws_p / "roles")

        graph = {
            "schemaVersion": "1.0",
            "id": "devteam_audit_pipeline",
            "name": "Dev-Team Feature & Doc Audit",
            "motif": "supervisor",
            "maxSteps": 32,
            "slots": {},
            "nodes": [
                {"id": "start", "category": "ncStart", "meta": {}},
                {"id": "flist", "category": "ncTool", "toolName": "dev_file_list", "toolArgs": {"path": "."}, "outputSlot": "files_out", "meta": {}},
                {"id": "tsearch", "category": "ncTool", "toolName": "dev_text_search", "toolArgs": {"query": "TARGET_TOKEN", "path": "."}, "outputSlot": "search_out", "meta": {}},
                {"id": "gstatus", "category": "ncTool", "toolName": "dev_git_status", "toolArgs": {}, "outputSlot": "git_status", "meta": {}},
                {"id": "glog", "category": "ncTool", "toolName": "dev_git_log", "toolArgs": {}, "outputSlot": "git_log", "meta": {}},
                {"id": "didx", "category": "ncTool", "toolName": "doc_index", "toolArgs": {"path": "."}, "outputSlot": "doc_index", "meta": {}},
                {"id": "dchk", "category": "ncTool", "toolName": "doc_check", "toolArgs": {"path": "."}, "outputSlot": "doc_check", "meta": {}},
                {"id": "synth", "category": "ncLlm", "roleId": "developer", "interlocutorId": "developer", "promptTemplate": "Audit summary: git={{slot:git_status}} docs={{slot:doc_check}}", "outputSlot": "audit_summary", "meta": {}},
                {"id": "write_rpt", "category": "ncTool", "toolName": "dev_file_write", "toolArgs": {"path": "audit_report.md", "content": "# Audit Report\n\n{{slot:audit_summary}}\n"}, "outputSlot": "write_out", "meta": {}},
                {"id": "end", "category": "ncEnd", "meta": {}},
            ],
            "edges": [
                {"id": "e1", "from": "start", "to": "flist", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
                {"id": "e2", "from": "flist", "to": "tsearch", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e3", "from": "tsearch", "to": "gstatus", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e4", "from": "gstatus", "to": "glog", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e5", "from": "glog", "to": "didx", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e6", "from": "didx", "to": "dchk", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e7", "from": "dchk", "to": "synth", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e8", "from": "synth", "to": "write_rpt", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e9", "from": "write_rpt", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
            ],
            "meta": {},
        }
        gpath = write_json(ws_p / "audit_graph.json", graph)
        v_res = run_cli(cfg.primary_cmd, ["validate", str(gpath), "--roles", str(roles_dir)], cwd=ws_p)
        assert v_res.returncode == 0, v_res.stderr

        tpath = ws_p / "audit_trace.json"
        r_res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--roles", str(roles_dir), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert r_res.returncode == 0, r_res.stderr
        report_file = ws_p / "audit_report.md"
        assert report_file.is_file()
        rpt_txt = report_file.read_text(encoding="utf-8")
        assert "sample.nim" in rpt_txt and "nope.md" in rpt_txt


def t4_03_database_integrity_audit_gate(cfg: TargetConfig) -> None:
    """Database Integrity & Invariant Audit Gate: clean DB passes, violating DB routes D6 report."""
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "clean.db", "clean")
        seed_sqlite_db(ws_p / "violating.db", "violating")

        def _make_gate_graph(db_name: str, report_name: str) -> dict:
            return {
                "schemaVersion": "1.0",
                "id": f"sql_gate_{db_name}",
                "name": "SQL Integrity Gate",
                "motif": "router",
                "maxSteps": 16,
                "slots": {},
                "nodes": [
                    {"id": "start", "category": "ncStart", "meta": {}},
                    {"id": "sch", "category": "ncTool", "toolName": "sql_schema", "toolArgs": {"db": db_name}, "outputSlot": "schema_out", "meta": {}},
                    {
                        "id": "chk",
                        "category": "ncTool",
                        "toolName": "sql_check",
                        "toolArgs": {
                            "db": db_name,
                            "assertions": [
                                "SELECT count(*) = 0 FROM accounts WHERE balance < 0",
                                "SELECT count(*) = 0 FROM users WHERE name IS NULL",
                            ],
                        },
                        "outputSlot": "check_out",
                        "meta": {},
                    },
                    {"id": "err_rpt", "category": "ncTool", "toolName": "dev_file_write", "toolArgs": {"path": report_name, "content": "SQL gate failed: {{slot:check_out}}"}, "outputSlot": "err_write", "meta": {}},
                    {"id": "end", "category": "ncEnd", "meta": {}},
                ],
                "edges": [
                    {"id": "e1", "from": "start", "to": "sch", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
                    {"id": "e2", "from": "sch", "to": "chk", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                    {"id": "e3", "from": "chk", "to": "end", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                    {"id": "e_err", "from": "chk", "to": "err_rpt", "kind": "mkError", "semantics": "csDirect", "meta": {}},
                    {"id": "e4", "from": "err_rpt", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
                ],
                "meta": {},
            }

        g_clean = write_json(ws_p / "g_clean.json", _make_gate_graph("clean.db", "clean_err.md"))
        r_clean = run_cli(cfg.primary_cmd, ["run", str(g_clean), "--mode", "mock"], cwd=ws_p)
        assert r_clean.returncode == 0, r_clean.stderr
        assert not (ws_p / "clean_err.md").exists()

        g_viol = write_json(ws_p / "g_viol.json", _make_gate_graph("violating.db", "viol_err.md"))
        t_viol = ws_p / "viol_trace.json"
        r_viol = run_cli(cfg.primary_cmd, ["run", str(g_viol), "--mode", "mock", "--trace", str(t_viol)], cwd=ws_p)
        assert r_viol.returncode == 0, r_viol.stderr
        assert (ws_p / "viol_err.md").is_file()
        assert any(ev["kind"] == "error" for ev in load_json(t_viol)["events"])


def t4_04_offline_research_to_spec_synthesis(cfg: TargetConfig) -> None:
    """Offline Research-to-Spec Synthesis: fanOutFanIn (web + doc) -> debate -> checkpoint -> inspect."""
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        roles_dir = copy_roles(ws_p / "roles")
        cpath = ws_p / "synthesis_ckpt.json"

        graph = {
            "schemaVersion": "1.0",
            "id": "research_to_spec",
            "name": "Offline Research-to-Spec Synthesis",
            "motif": "debate",
            "maxSteps": 32,
            "slots": {},
            "nodes": [
                {"id": "start", "category": "ncStart", "meta": {}},
                {"id": "w_search", "category": "ncTool", "toolName": "web_search", "toolArgs": {"query": "barrier", "limit": 2}, "outputSlot": "web_res", "meta": {}},
                {"id": "w_fetch", "category": "ncTool", "toolName": "web_fetch", "toolArgs": {"url": "https://docs.example.test/barrier"}, "outputSlot": "web_page", "meta": {}},
                {"id": "d_extract", "category": "ncTool", "toolName": "doc_extract", "toolArgs": {"path": "docs/spec_sample.md", "target": "## Section Two"}, "outputSlot": "doc_sec", "meta": {}},
                {"id": "research_barrier", "category": "ncMerge", "outputSlot": "evidence_pack", "meta": {}},
                {"id": "deb_res", "category": "ncLlm", "roleId": "researcher", "interlocutorId": "researcher", "promptTemplate": "Propose spec from: {{slot:evidence_pack}}", "outputSlot": "res_view", "meta": {}},
                {"id": "deb_arch", "category": "ncLlm", "roleId": "architect", "interlocutorId": "architect", "promptTemplate": "Critique spec against R9: {{slot:evidence_pack}}", "outputSlot": "arch_view", "meta": {}},
                {"id": "final_merge", "category": "ncMerge", "outputSlot": "final_synthesis", "meta": {}},
                {"id": "end", "category": "ncEnd", "meta": {}},
            ],
            "edges": [
                {"id": "e1", "from": "start", "to": "w_search", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
                {"id": "e2", "from": "start", "to": "d_extract", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
                {"id": "e3", "from": "w_search", "to": "w_fetch", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                {"id": "e4", "from": "w_fetch", "to": "research_barrier", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e5", "from": "d_extract", "to": "research_barrier", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e6", "from": "research_barrier", "to": "deb_res", "kind": "mkData", "semantics": "csBroadcast", "meta": {}},
                {"id": "e7", "from": "research_barrier", "to": "deb_arch", "kind": "mkData", "semantics": "csBroadcast", "meta": {}},
                {"id": "e8", "from": "deb_res", "to": "final_merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e9", "from": "deb_arch", "to": "final_merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e10", "from": "final_merge", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
            ],
            "meta": {},
        }
        gpath = write_json(ws_p / "synth.json", graph)
        res = run_cli(
            cfg.primary_cmd,
            [
                "run",
                str(gpath),
                "--roles",
                str(roles_dir),
                "--mode",
                "mock",
                "--layout",
                "juxtaposed",
                "--width",
                "110",
                "--concurrency",
                "2",
                "--checkpoint",
                str(cpath),
            ],
            cwd=ws_p,
        )
        assert res.returncode == 0, res.stderr
        assert_juxtaposed_layout(res.stdout, max_width=110, expected_interlocutors=["researcher", "architect"], require_color=True)
        ckpt = load_json(cpath)
        assert ckpt["schemaVersion"] == "1.0" and "final_synthesis" in ckpt["state"]["slots"]
        insp = run_cli(cfg.primary_cmd, ["inspect", str(cpath)], cwd=ws_p)
        assert insp.returncode == 0 and "checkpoint" in insp.stdout.lower()


def t4_05_budgeted_debate_and_replay_determinism(cfg: TargetConfig) -> None:
    """Multi-Round Budgeted Debate & Replay Determinism Audit (100% offline mock/replay)."""
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        roles_dir = copy_roles(ws_p / "roles")
        t1 = ws_p / "debate1.json"
        t2 = ws_p / "debate2.json"

        common_args = [
            "run",
            str(GRAPHS_DIR / "motif_debate.json"),
            "--roles",
            str(roles_dir),
            "--mode",
            "mock",
            "--max-budget-eur",
            "0.10",
            "--layout",
            "juxtaposed",
            "--width",
            "96",
            "--prompt",
            "Debate offline determinism",
        ]
        r1 = run_cli(cfg.primary_cmd, common_args + ["--trace", str(t1)], cwd=ws_p)
        r2 = run_cli(cfg.primary_cmd, common_args + ["--trace", str(t2)], cwd=ws_p)
        assert r1.returncode == 0 and r2.returncode == 0
        assert t1.read_text(encoding="utf-8") == t2.read_text(encoding="utf-8")

        trace = load_json(t1)
        assert 0.0 < trace["usage"]["spentEur"] < 0.10
        assert trace["usage"]["requestCount"] == 5

        rep = run_cli(cfg.primary_cmd, ["replay", str(t1), "--layout", "juxtaposed", "--width", "96", "--no-color"], cwd=ws_p)
        assert rep.returncode == 0, rep.stderr
        assert_no_ansi(rep.stdout)
        assert_juxtaposed_layout(rep.stdout, max_width=96, expected_interlocutors=["architect", "reviewer", "moderator"], require_color=False)


def t4_06_security_and_fail_closed_hardening(cfg: TargetConfig) -> None:
    """Security & Fail-Closed Hardening Audit across schema, SSRF, jail, SQL, budget, secrets."""
    sentinel = "DUMMY_SECRET_E2E_987654"
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_dummy_keys(ws_p, sentinel=sentinel)
        seed_sqlite_db(ws_p / "prod.db", "clean")

        # 1. Bad schemaVersion fails closed
        r_sv = run_cli(cfg.primary_cmd, ["validate", str(GRAPHS_DIR / "bad_wrong_schema.json")], cwd=ws_p)
        assert r_sv.returncode == 1

        # 2. SSRF metadata IP blocked
        g_ssrf = write_json(ws_p / "ssrf.json", build_tool_graph("sec_ssrf", [("wf", "web_fetch", {"url": "http://169.254.169.254/latest/meta-data/"}, "wf_out")]))
        r_ssrf = run_cli(cfg.primary_cmd, ["run", str(g_ssrf), "--mode", "mock"], cwd=ws_p)
        assert r_ssrf.returncode == 1

        # 3. Path traversal blocked
        g_trav = write_json(ws_p / "trav.json", build_tool_graph("sec_trav", [("rd", "dev_file_read", {"path": "../../etc/passwd"}, "rd_out")]))
        r_trav = run_cli(cfg.primary_cmd, ["run", str(g_trav), "--mode", "mock"], cwd=ws_p)
        assert r_trav.returncode == 1

        # 4. SQL DROP rejected
        g_sql = write_json(ws_p / "sql.json", build_tool_graph("sec_sql", [("sq", "sql_query", {"db": "prod.db", "sql": "DROP TABLE users"}, "sq_out")]))
        r_sql = run_cli(cfg.primary_cmd, ["run", str(g_sql), "--mode", "mock"], cwd=ws_p)
        assert r_sql.returncode == 1

        # 5. Zero budget blocks LLM
        r_bud = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--max-budget-eur", "0.0"], cwd=ws_p)
        assert r_bud.returncode == 1

        # 6. Dummy secret redaction check
        t_sec = ws_p / "sec_trace.json"
        c_sec = ws_p / "sec_ckpt.json"
        g_sec = write_json(ws_p / "sec_read.json", build_tool_graph("sec_k", [("rd", "dev_file_read", {"path": ".keys"}, "rd_out")]))
        r_sec = run_cli(
            cfg.primary_cmd,
            ["run", str(g_sec), "--mode", "mock", "--prompt", f"Audit {sentinel}", "--trace", str(t_sec), "--checkpoint", str(c_sec)],
            cwd=ws_p,
        )
        assert r_sec.returncode == 0
        for text_blob in (r_sec.stdout, r_sec.stderr, t_sec.read_text(encoding="utf-8"), c_sec.read_text(encoding="utf-8")):
            assert sentinel not in text_blob


def get_cases() -> list[TestCase]:
    return [
        TestCase("T4-01", 4, "Scenario", "Multi-Interlocutor Architecture Review Panel", t4_01_architecture_review_panel),
        TestCase("T4-02", 4, "Scenario", "Automated Dev-Team Feature & Doc Audit Pipeline", t4_02_devteam_feature_and_doc_audit),
        TestCase("T4-03", 4, "Scenario", "Database Integrity & Invariant Audit Gate", t4_03_database_integrity_audit_gate),
        TestCase("T4-04", 4, "Scenario", "Offline Research-to-Spec Synthesis", t4_04_offline_research_to_spec_synthesis),
        TestCase("T4-05", 4, "Scenario", "Multi-Round Budgeted Debate & Replay Determinism Audit", t4_05_budgeted_debate_and_replay_determinism),
        TestCase("T4-06", 4, "Scenario", "Security & Fail-Closed Hardening Audit", t4_06_security_and_fail_closed_hardening),
    ]
