"""Tier 1: Feature Coverage (50 tests across 10 feature areas)."""

from __future__ import annotations

import json
from pathlib import Path

from harness import (
    GRAPHS_DIR,
    ROLES_DIR,
    TRACES_DIR,
    TargetConfig,
    TestCase,
    assert_juxtaposed_layout,
    assert_no_ansi,
    assert_stream_layout,
    build_tool_graph,
    copy_roles,
    extract_non_reset_colors,
    load_json,
    make_temp_workspace,
    run_cli,
    seed_docs_workspace,
    seed_git_repo,
    seed_sqlite_db,
    strip_ansi,
    write_json,
)

CANONICAL_NODE_CATEGORIES = (
    "ncStart",
    "ncEnd",
    "ncLlm",
    "ncTool",
    "ncRouter",
    "ncMerge",
    "ncSubgraph",
)
CANONICAL_TOOLS = (
    "dev_file_read",
    "dev_file_write",
    "dev_file_list",
    "dev_text_search",
    "dev_git_status",
    "dev_git_diff",
    "dev_git_log",
    "dev_shell",
    "web_search",
    "web_fetch",
    "doc_index",
    "doc_search",
    "doc_extract",
    "doc_check",
    "sql_query",
    "sql_schema",
    "sql_check",
)
CANONICAL_MOTIFS = (
    "sequential",
    "router",
    "fanOutFanIn",
    "critiqueLoop",
    "toolLoop",
    "supervisor",
    "concurrentPanel",
    "debate",
)


# ---------------------------------------------------------------------------
# Area 1: CLI Surface (T1-CLI-01..05)
# ---------------------------------------------------------------------------

def t1_cli_01_help_flags(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        for flag in (["--help"], ["-h"], ["help"]):
            res = run_cli(cfg.primary_cmd, flag, cwd=ws)
            assert res.returncode == 0, f"{flag} exited {res.returncode}: {res.stderr}"
            for sub in ("run", "replay", "validate", "inspect", "nodes", "motifs", "demo"):
                assert sub in res.stdout, f"Missing subcommand {sub!r} in {flag} help"


def t1_cli_02_dual_binary_parity(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        p_help = run_cli(cfg.primary_cmd, ["--help"], cwd=ws)
        p_nodes = run_cli(cfg.primary_cmd, ["nodes"], cwd=ws)
        assert p_help.returncode == 0 and p_nodes.returncode == 0
        if cfg.secondary_cmd is not None:
            s_help = run_cli(cfg.secondary_cmd, ["--help"], cwd=ws)
            s_nodes = run_cli(cfg.secondary_cmd, ["nodes"], cwd=ws)
            assert s_help.returncode == 0 and s_nodes.returncode == 0
            assert s_help.stdout == p_help.stdout, "nimgraph --help differs from orch --help"
            assert s_nodes.stdout == p_nodes.stdout, "nimgraph nodes differs from orch nodes"


def t1_cli_03_nodes_discovery(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(cfg.primary_cmd, ["nodes"], cwd=ws)
        assert res.returncode == 0, res.stderr
        for cat in CANONICAL_NODE_CATEGORIES:
            assert cat in res.stdout, f"Missing NodeCategory {cat!r}"
        for tool in CANONICAL_TOOLS:
            assert tool in res.stdout, f"Missing canonical tool {tool!r}"


def t1_cli_04_motifs_discovery(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(cfg.primary_cmd, ["motifs"], cwd=ws)
        assert res.returncode == 0, res.stderr
        for motif in CANONICAL_MOTIFS:
            assert motif in res.stdout, f"Missing motif {motif!r}"


def t1_cli_05_validate_inspect_happy(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        gpath = GRAPHS_DIR / "valid_basic.json"
        v_res = run_cli(cfg.primary_cmd, ["validate", str(gpath), "--roles", str(ROLES_DIR)], cwd=ws)
        assert v_res.returncode == 0, v_res.stderr
        assert "1.0" in v_res.stdout
        i_res = run_cli(cfg.primary_cmd, ["inspect", str(gpath)], cwd=ws)
        assert i_res.returncode == 0, i_res.stderr
        assert "1.0" in i_res.stdout and "graph" in i_res.stdout.lower()


# ---------------------------------------------------------------------------
# Area 2: Schemas & Replay (T1-SCH-01..05)
# ---------------------------------------------------------------------------

def t1_sch_01_emit_trace_schema(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "out_trace.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--trace", str(tpath)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert tpath.is_file(), "Trace file was not written"
        trace = load_json(tpath)
        assert trace.get("schemaVersion") == "1.0"
        assert isinstance(trace.get("events"), list) and len(trace["events"]) >= 1


def t1_sch_02_emit_checkpoint_schema(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        cpath = Path(ws) / "out_ckpt.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--checkpoint", str(cpath)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert cpath.is_file(), "Checkpoint file was not written"
        ckpt = load_json(cpath)
        assert ckpt.get("schemaVersion") == "1.0"
        assert "state" in ckpt and isinstance(ckpt.get("completedNodes"), list)


def t1_sch_03_replay_reproduces_output(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "trace.json"
        r_res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "multi_interlocutor.json"), "--mode", "mock", "--no-color", "--trace", str(tpath)],
            cwd=ws,
        )
        assert r_res.returncode == 0, r_res.stderr
        rep_res = run_cli(cfg.primary_cmd, ["replay", str(tpath), "--no-color"], cwd=ws)
        assert rep_res.returncode == 0, rep_res.stderr
        assert rep_res.stdout == r_res.stdout, "Replay stdout did not match original run"


def t1_sch_04_inspect_trace_and_checkpoint(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "t.json"
        cpath = Path(ws) / "c.json"
        run_res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--trace", str(tpath), "--checkpoint", str(cpath)],
            cwd=ws,
        )
        assert run_res.returncode == 0, run_res.stderr
        ti = run_cli(cfg.primary_cmd, ["inspect", str(tpath)], cwd=ws)
        ci = run_cli(cfg.primary_cmd, ["inspect", str(cpath)], cwd=ws)
        assert ti.returncode == 0 and "trace" in ti.stdout.lower() and "1.0" in ti.stdout
        assert ci.returncode == 0 and "checkpoint" in ci.stdout.lower() and "1.0" in ci.stdout


def t1_sch_05_deterministic_trace_generation(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        t1 = Path(ws) / "t1.json"
        t2 = Path(ws) / "t2.json"
        args_base = ["run", str(GRAPHS_DIR / "multi_interlocutor.json"), "--mode", "mock", "--prompt", "Determinism check"]
        r1 = run_cli(cfg.primary_cmd, args_base + ["--trace", str(t1)], cwd=ws)
        r2 = run_cli(cfg.primary_cmd, args_base + ["--trace", str(t2)], cwd=ws)
        assert r1.returncode == 0 and r2.returncode == 0
        assert t1.read_text(encoding="utf-8") == t2.read_text(encoding="utf-8"), "Traces not deterministic"


# ---------------------------------------------------------------------------
# Area 3: ANSI Renderer (T1-REN-01..05)
# ---------------------------------------------------------------------------

def t1_ren_01_distinct_ansi_colors_pty(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["demo", "--motif", "panel", "--mode", "mock", "--width", "100"],
            cwd=ws,
            use_pty=True,
        )
        assert res.returncode == 0, res.stderr
        colors = set(extract_non_reset_colors(res.stdout))
        assert len(colors) >= 2, f"Expected >=2 distinct ANSI colors, got {colors}"


def t1_ren_02_juxtaposed_columns(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["demo", "--motif", "panel", "--mode", "mock", "--layout", "juxtaposed", "--width", "100"],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert_juxtaposed_layout(res.stdout, max_width=100, expected_interlocutors=["architect", "reviewer", "sql_auditor"], require_color=True)


def t1_ren_03_stream_layout(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["demo", "--motif", "debate", "--mode", "mock", "--layout", "stream"],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert_stream_layout(res.stdout, expected_interlocutors=["architect", "reviewer"], require_color=True)


def t1_ren_04_no_color_strips_ansi(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["demo", "--motif", "panel", "--mode", "mock", "--layout", "juxtaposed", "--width", "100", "--no-color"],
            cwd=ws,
            use_pty=True,
        )
        assert res.returncode == 0, res.stderr
        assert_no_ansi(res.stdout)
        assert_juxtaposed_layout(res.stdout, max_width=100, require_color=False)


def t1_ren_05_replay_honors_layout_width_nocolor(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["replay", str(TRACES_DIR / "valid_trace.json"), "--layout", "juxtaposed", "--width", "80", "--no-color"],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert_juxtaposed_layout(res.stdout, max_width=80, expected_interlocutors=["architect", "reviewer"], require_color=False)


# ---------------------------------------------------------------------------
# Area 4: LLM & Budget (T1-LLM-01..05)
# ---------------------------------------------------------------------------

def t1_llm_01_mock_llm_prompt(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--prompt", "Analyze architecture", "--no-color"],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert "Analyze architecture" in res.stdout


def t1_llm_02_role_driven_injection(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        roles_dir = copy_roles(Path(ws) / "roles")
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "role_graph.json"), "--roles", str(roles_dir), "--mode", "mock", "--no-color"],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert "System Architect" in res.stdout or "architect" in res.stdout
        assert "SQL Integrity Auditor" in res.stdout or "sql_auditor" in res.stdout


def t1_llm_03_usage_tracking_in_trace(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "llm_trace.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--trace", str(tpath)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        usage = load_json(tpath).get("usage", {})
        for k in ("inputTokens", "outputTokens", "requestCount", "spentEur"):
            assert k in usage, f"Missing usage field {k!r}"
        assert usage["requestCount"] >= 1 and usage["inputTokens"] > 0 and usage["outputTokens"] > 0


def t1_llm_04_budget_within_limit(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "budget_ok.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--max-budget-eur", "1.0", "--trace", str(tpath)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert res.stdout.strip(), "Expected non-empty stdout under valid budget"
        usage = load_json(tpath)["usage"]
        assert usage["requestCount"] >= 1, f"Expected >= 1 LLM request, got {usage}"
        assert 0.0 < usage["spentEur"] <= 1.0, f"Unexpected spentEur: {usage}"


def t1_llm_05_replay_uses_recorded_responses(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["replay", str(TRACES_DIR / "valid_trace.json"), "--no-color"],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert "Modular boundaries verified" in res.stdout


# ---------------------------------------------------------------------------
# Area 5: Dev Tools (T1-DEV-01..05)
# ---------------------------------------------------------------------------

def t1_dev_01_file_write_read_roundtrip(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        graph = build_tool_graph(
            "dev_rw",
            [
                ("w", "dev_file_write", {"path": "tmp_note.txt", "content": "hello_nimgraph_rw"}, "w_out"),
                ("r", "dev_file_read", {"path": "tmp_note.txt"}, "r_out"),
            ],
        )
        gpath = write_json(ws_p / "g.json", graph)
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        assert (ws_p / "tmp_note.txt").read_text(encoding="utf-8") == "hello_nimgraph_rw"
        slots = load_json(tpath)["finalState"]["slots"]
        assert slots["r_out"]["ok"] is True
        assert slots["r_out"]["data"]["content"] == "hello_nimgraph_rw"


def t1_dev_02_file_list(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        (ws_p / "alpha.txt").write_text("a", encoding="utf-8")
        (ws_p / "sub").mkdir()
        (ws_p / "sub" / "beta.nim").write_text("b", encoding="utf-8")
        gpath = write_json(ws_p / "g.json", build_tool_graph("dev_ls", [("ls", "dev_file_list", {"path": "."}, "ls_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        files = load_json(tpath)["finalState"]["slots"]["ls_out"]["data"]["files"]
        assert "alpha.txt" in files and "sub/beta.nim" in files


def t1_dev_03_text_search(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        (ws_p / "notes.txt").write_text("line1\nline2 TARGET_TOKEN here\n", encoding="utf-8")
        gpath = write_json(ws_p / "g.json", build_tool_graph("dev_grep", [("s", "dev_text_search", {"query": "TARGET_TOKEN", "path": "."}, "s_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        matches = load_json(tpath)["finalState"]["slots"]["s_out"]["data"]["matches"]
        assert any(m["file"] == "notes.txt" and m["line"] == 2 for m in matches)


def t1_dev_04_git_status_diff_log(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_git_repo(ws_p, with_dirty_file=True)
        graph = build_tool_graph(
            "dev_git",
            [
                ("gs", "dev_git_status", {}, "gs_out"),
                ("gd", "dev_git_diff", {}, "gd_out"),
                ("gl", "dev_git_log", {}, "gl_out"),
            ],
        )
        gpath = write_json(ws_p / "g.json", graph)
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        slots = load_json(tpath)["finalState"]["slots"]
        assert "sample.nim" in slots["gs_out"]["data"]["output"]
        assert "TARGET_TOKEN" in slots["gd_out"]["data"]["output"]
        assert "initial commit" in slots["gl_out"]["data"]["output"]


def t1_dev_05_shell_exec(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("dev_sh", [("sh", "dev_shell", {"command": "echo hello_nimgraph"}, "sh_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        data = load_json(tpath)["finalState"]["slots"]["sh_out"]["data"]
        assert data["exitCode"] == 0 and "hello_nimgraph" in data["stdout"]


# ---------------------------------------------------------------------------
# Area 6: Web Tools (T1-WEB-01..05)
# ---------------------------------------------------------------------------

def t1_web_01_search_offline_fixture(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("web_s", [("ws", "web_search", {"query": "nim"}, "ws_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        results = load_json(tpath)["finalState"]["slots"]["ws_out"]["data"]["results"]
        assert len(results) >= 1 and "url" in results[0] and "title" in results[0]


def t1_web_02_search_limit(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("web_lim", [("ws", "web_search", {"query": "nim", "limit": 2}, "ws_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        results = load_json(tpath)["finalState"]["slots"]["ws_out"]["data"]["results"]
        assert len(results) <= 2 and len(results) == 2


def t1_web_03_fetch_offline_fixture(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("web_f", [("wf", "web_fetch", {"url": "https://example.test/doc"}, "wf_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        data = load_json(tpath)["finalState"]["slots"]["wf_out"]["data"]
        assert data["status"] == 200 and "Delta commits" in data["text"]


def t1_web_04_fetch_strips_script_style(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("web_strip", [("wf", "web_fetch", {"url": "https://example.test/doc"}, "wf_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        txt = load_json(tpath)["finalState"]["slots"]["wf_out"]["data"]["text"]
        assert "Hello from offline fixture doc" in txt
        assert "<script>" not in txt and "alert('xss')" not in txt and "<style>" not in txt


def t1_web_05_tool_loop_web_integration(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "t.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "motif_tool_loop.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--trace", str(tpath)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        trace = load_json(tpath)
        kinds = [ev["kind"] for ev in trace["events"]]
        assert "tool" in kinds and "utterance" in kinds


# ---------------------------------------------------------------------------
# Area 7: Doc Tools (T1-DOC-01..05)
# ---------------------------------------------------------------------------

def t1_doc_01_index_markdown_and_nim(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        gpath = write_json(ws_p / "g.json", build_tool_graph("doc_i", [("di", "doc_index", {"path": "."}, "di_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        entries = load_json(tpath)["finalState"]["slots"]["di_out"]["data"]["entries"]
        files = {e["file"] for e in entries}
        assert "docs/spec_sample.md" in files and "src/sample_mod.nim" in files


def t1_doc_02_search_docs(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        gpath = write_json(ws_p / "g.json", build_tool_graph("doc_s", [("ds", "doc_search", {"path": ".", "query": "schemaVersion"}, "ds_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        hits = load_json(tpath)["finalState"]["slots"]["ds_out"]["data"]["hits"]
        assert any("spec_sample.md" in h["file"] for h in hits)


def t1_doc_03_extract_section(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        gpath = write_json(ws_p / "g.json", build_tool_graph("doc_e", [("de", "doc_extract", {"path": "docs/spec_sample.md", "target": "## Section Two"}, "de_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        body = load_json(tpath)["finalState"]["slots"]["de_out"]["data"]["content"]
        assert "R9:" in body and "R8:" not in body


def t1_doc_04_check_valid_docs(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p, include_broken_link=False)
        gpath = write_json(ws_p / "g.json", build_tool_graph("doc_ok", [("dc", "doc_check", {"path": "."}, "dc_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        dc = load_json(tpath)["finalState"]["slots"]["dc_out"]["data"]
        assert dc["passed"] is True and dc["issues"] == []


def t1_doc_05_check_broken_link(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p, include_broken_link=True)
        gpath = write_json(ws_p / "g.json", build_tool_graph("doc_bad", [("dc", "doc_check", {"path": "."}, "dc_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        dc = load_json(tpath)["finalState"]["slots"]["dc_out"]["data"]
        assert dc["passed"] is False and any("nope.md" in iss["issue"] for iss in dc["issues"])


# ---------------------------------------------------------------------------
# Area 8: SQL Tools (T1-SQL-01..05)
# ---------------------------------------------------------------------------

def t1_sql_01_schema_inspection(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "app.db", "clean")
        gpath = write_json(ws_p / "g.json", build_tool_graph("sql_sch", [("ss", "sql_schema", {"db": "app.db"}, "ss_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        tables = load_json(tpath)["finalState"]["slots"]["ss_out"]["data"]["tables"]
        tnames = {t["table"] for t in tables}
        assert "users" in tnames and "accounts" in tnames


def t1_sql_02_readonly_select(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "app.db", "clean")
        gpath = write_json(ws_p / "g.json", build_tool_graph("sql_q", [("sq", "sql_query", {"db": "app.db", "sql": "SELECT id, name FROM users ORDER BY id"}, "sq_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        data = load_json(tpath)["finalState"]["slots"]["sq_out"]["data"]
        assert data["rows"] == [[1, "Alice"], [2, "Bob"]]


def t1_sql_03_integrity_check_ok(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "app.db", "clean")
        gpath = write_json(ws_p / "g.json", build_tool_graph("sql_ic", [("sc", "sql_check", {"db": "app.db"}, "sc_out")]))
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        assert load_json(tpath)["finalState"]["slots"]["sc_out"]["data"]["integrity"] == "ok"


def t1_sql_04_invariant_assertions_pass(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "app.db", "clean")
        gpath = write_json(
            ws_p / "g.json",
            build_tool_graph(
                "sql_inv_ok",
                [("sc", "sql_check", {"db": "app.db", "assertions": ["SELECT count(*) = 0 FROM users WHERE name IS NULL"]}, "sc_out")],
            ),
        )
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        assert load_json(tpath)["finalState"]["slots"]["sc_out"]["ok"] is True


def t1_sql_05_invariant_assertions_fail(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "bad.db", "violating")
        gpath = write_json(
            ws_p / "g.json",
            build_tool_graph(
                "sql_inv_fail",
                [("sc", "sql_check", {"db": "bad.db", "assertions": ["SELECT count(*) = 0 FROM users WHERE name IS NULL"]}, "sc_out")],
            ),
        )
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1, "Expected fail-closed exit 1 on SQL invariant violation"
        sc_out = load_json(tpath)["finalState"]["slots"]["sc_out"]
        assert sc_out["ok"] is False and len(sc_out["data"]["failures"]) == 1


# ---------------------------------------------------------------------------
# Area 9: Motifs & Channels (T1-MOT-01..05)
# ---------------------------------------------------------------------------

def t1_mot_01_sequential_and_router(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        t_seq = Path(ws) / "seq.json"
        r1 = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "motif_sequential.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--trace", str(t_seq)], cwd=ws)
        assert r1.returncode == 0, r1.stderr
        assert [ev["nodeId"] for ev in load_json(t_seq)["events"]] == ["step_a", "step_b", "step_c"]

        t_rot = Path(ws) / "rot.json"
        r2 = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "motif_router.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--trace", str(t_rot)], cwd=ws)
        assert r2.returncode == 0, r2.stderr
        nodes_visited = [ev["nodeId"] for ev in load_json(t_rot)["events"]]
        assert "branch_alpha" in nodes_visited and "branch_beta" not in nodes_visited


def t1_mot_02_fanout_fanin_barrier(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "fan.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "motif_fanout_fanin.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--concurrency", "3", "--trace", str(tpath)],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        slots = load_json(tpath)["finalState"]["slots"]
        assert "branch_a" in slots and "branch_b" in slots and "branch_c" in slots
        merged = json.loads(slots["merged_branches"])
        assert "branch_a" in merged and "branch_b" in merged and "branch_c" in merged


def t1_mot_03_critique_and_tool_loops(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tc = Path(ws) / "crit.json"
        rc = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "motif_critique_loop.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--trace", str(tc)], cwd=ws)
        assert rc.returncode == 0, rc.stderr
        crit_events = [ev for ev in load_json(tc)["events"] if ev["nodeId"] == "critic"]
        assert len(crit_events) == 2

        tt = Path(ws) / "tool.json"
        rt = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "motif_tool_loop.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--trace", str(tt)], cwd=ws)
        assert rt.returncode == 0, rt.stderr
        assert "search_hits" in load_json(tt)["finalState"]["slots"]


def t1_mot_04_supervisor_delegation(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "sup.json"
        res = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "motif_supervisor.json"), "--roles", str(ROLES_DIR), "--mode", "mock", "--trace", str(tpath)], cwd=ws)
        assert res.returncode == 0, res.stderr
        nids = [ev["nodeId"] for ev in load_json(tpath)["events"]]
        assert nids[0] == "supervisor_plan" and nids[-1] == "supervisor_synth"


def t1_mot_05_concurrent_panel_and_debate(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r1 = run_cli(cfg.primary_cmd, ["demo", "--motif", "panel", "--mode", "mock", "--concurrency", "3", "--width", "100"], cwd=ws)
        r2 = run_cli(cfg.primary_cmd, ["demo", "--motif", "debate", "--mode", "mock", "--concurrency", "2", "--width", "100"], cwd=ws)
        assert r1.returncode == 0 and r2.returncode == 0
        assert_juxtaposed_layout(r1.stdout, max_width=100, require_color=True)
        assert_juxtaposed_layout(r2.stdout, max_width=100, require_color=True)


# ---------------------------------------------------------------------------
# Area 10: Fail-Closed & Security (T1-ERR-01..05)
# ---------------------------------------------------------------------------

def t1_err_01_unknown_cmd_and_flag(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r1 = run_cli(cfg.primary_cmd, ["boguscmd"], cwd=ws)
        r2 = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "valid_basic.json"), "--bogus-flag"], cwd=ws)
        assert r1.returncode == 2 and r1.stderr.strip()
        assert r2.returncode == 2 and r2.stderr.strip()


def t1_err_02_missing_input_file(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        for sub in ("run", "replay", "validate", "inspect"):
            res = run_cli(cfg.primary_cmd, [sub, "/nonexistent_nimgraph_e2e/missing.json"], cwd=ws)
            assert res.returncode == 1, f"{sub} missing file exited {res.returncode}"
            assert res.stderr.strip()


def t1_err_03_invalid_json_syntax(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        bad_p = Path(ws) / "malformed.json"
        bad_p.write_text("{broken json", encoding="utf-8")
        for sub in ("validate", "run", "replay", "inspect"):
            res = run_cli(cfg.primary_cmd, [sub, str(bad_p)], cwd=ws)
            assert res.returncode == 1, f"{sub} malformed JSON exited {res.returncode}"
            assert res.stderr.strip()


def t1_err_04_declared_error_routing_d6(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        tpath = ws_p / "err_trace.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "error_edge_graph.json"), "--mode", "mock", "--trace", str(tpath)],
            cwd=ws_p,
        )
        assert res.returncode == 0, f"Expected D6 recovery exit 0, got {res.returncode}: {res.stderr}"
        assert (ws_p / "error_recovery.log").is_file()
        events = load_json(tpath)["events"]
        assert any(ev["kind"] == "error" for ev in events)


def t1_err_05_noninteractive_term_dumb(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["demo", "--motif", "panel", "--mode", "mock", "--width", "80"],
            cwd=ws,
            term="dumb",
            timeout=10.0,
        )
        assert res.returncode == 0, res.stderr
        assert not res.timed_out
        assert res.stdout.strip(), "Expected non-empty output under TERM=dumb"
        plain = strip_ansi(res.stdout).lower()
        for iid in ("architect", "reviewer", "sql_auditor"):
            assert iid in plain, f"Expected interlocutor {iid!r} in TERM=dumb output:\n{plain}"


def get_cases() -> list[TestCase]:
    return [
        TestCase("T1-CLI-01", 1, "CLI Surface", "Help flags (--help, -h, help)", t1_cli_01_help_flags),
        TestCase("T1-CLI-02", 1, "CLI Surface", "Dual binary parity (orch vs nimgraph)", t1_cli_02_dual_binary_parity),
        TestCase("T1-CLI-03", 1, "CLI Surface", "nodes lists closed NodeCategories and 17 tools", t1_cli_03_nodes_discovery),
        TestCase("T1-CLI-04", 1, "CLI Surface", "motifs lists all 8 motifs", t1_cli_04_motifs_discovery),
        TestCase("T1-CLI-05", 1, "CLI Surface", "validate & inspect happy path", t1_cli_05_validate_inspect_happy),
        TestCase("T1-SCH-01", 1, "Schemas & Replay", "run emits TraceFile with schemaVersion 1.0", t1_sch_01_emit_trace_schema),
        TestCase("T1-SCH-02", 1, "Schemas & Replay", "run emits Checkpoint with schemaVersion 1.0", t1_sch_02_emit_checkpoint_schema),
        TestCase("T1-SCH-03", 1, "Schemas & Replay", "replay reproduces trace output offline", t1_sch_03_replay_reproduces_output),
        TestCase("T1-SCH-04", 1, "Schemas & Replay", "inspect works on TraceFile and Checkpoint", t1_sch_04_inspect_trace_and_checkpoint),
        TestCase("T1-SCH-05", 1, "Schemas & Replay", "Deterministic trace generation (R12)", t1_sch_05_deterministic_trace_generation),
        TestCase("T1-REN-01", 1, "ANSI Renderer", "Distinct ANSI colors per interlocutor via PTY", t1_ren_01_distinct_ansi_colors_pty),
        TestCase("T1-REN-02", 1, "ANSI Renderer", "Side-by-side juxtaposed column layout", t1_ren_02_juxtaposed_columns),
        TestCase("T1-REN-03", 1, "ANSI Renderer", "Stream layout rendering", t1_ren_03_stream_layout),
        TestCase("T1-REN-04", 1, "ANSI Renderer", "--no-color strips all ANSI escapes", t1_ren_04_no_color_strips_ansi),
        TestCase("T1-REN-05", 1, "ANSI Renderer", "replay honors --layout, --width, --no-color", t1_ren_05_replay_honors_layout_width_nocolor),
        TestCase("T1-LLM-01", 1, "LLM & Budget", "Mock LLM execution with --prompt", t1_llm_01_mock_llm_prompt),
        TestCase("T1-LLM-02", 1, "LLM & Budget", "Role-driven prompt injection (roles/*.json)", t1_llm_02_role_driven_injection),
        TestCase("T1-LLM-03", 1, "LLM & Budget", "Token & EUR usage tracking in trace", t1_llm_03_usage_tracking_in_trace),
        TestCase("T1-LLM-04", 1, "LLM & Budget", "Budget cap accepted within limit", t1_llm_04_budget_within_limit),
        TestCase("T1-LLM-05", 1, "LLM & Budget", "Replay mode uses recorded LLM responses", t1_llm_05_replay_uses_recorded_responses),
        TestCase("T1-DEV-01", 1, "Dev Tools", "dev_file_write + dev_file_read round-trip", t1_dev_01_file_write_read_roundtrip),
        TestCase("T1-DEV-02", 1, "Dev Tools", "dev_file_list enumerates workspace files", t1_dev_02_file_list),
        TestCase("T1-DEV-03", 1, "Dev Tools", "dev_text_search finds pattern matches", t1_dev_03_text_search),
        TestCase("T1-DEV-04", 1, "Dev Tools", "dev_git_status, dev_git_diff, dev_git_log", t1_dev_04_git_status_diff_log),
        TestCase("T1-DEV-05", 1, "Dev Tools", "dev_shell executes allowed command", t1_dev_05_shell_exec),
        TestCase("T1-WEB-01", 1, "Web Tools", "web_search offline fixture query", t1_web_01_search_offline_fixture),
        TestCase("T1-WEB-02", 1, "Web Tools", "web_search result limit enforcement", t1_web_02_search_limit),
        TestCase("T1-WEB-03", 1, "Web Tools", "web_fetch offline mock URL fetch", t1_web_03_fetch_offline_fixture),
        TestCase("T1-WEB-04", 1, "Web Tools", "web_fetch strips script and style tags", t1_web_04_fetch_strips_script_style),
        TestCase("T1-WEB-05", 1, "Web Tools", "web tool inside toolLoop / ncTool node", t1_web_05_tool_loop_web_integration),
        TestCase("T1-DOC-01", 1, "Doc Tools", "doc_index indexes Markdown and Nim files", t1_doc_01_index_markdown_and_nim),
        TestCase("T1-DOC-02", 1, "Doc Tools", "doc_search finds documentation matches", t1_doc_02_search_docs),
        TestCase("T1-DOC-03", 1, "Doc Tools", "doc_extract extracts section by heading", t1_doc_03_extract_section),
        TestCase("T1-DOC-04", 1, "Doc Tools", "doc_check passes on valid doc links", t1_doc_04_check_valid_docs),
        TestCase("T1-DOC-05", 1, "Doc Tools", "doc_check flags broken relative links", t1_doc_05_check_broken_link),
        TestCase("T1-SQL-01", 1, "SQL Tools", "sql_schema inspects SQLite tables and columns", t1_sql_01_schema_inspection),
        TestCase("T1-SQL-02", 1, "SQL Tools", "sql_query executes read-only SELECT", t1_sql_02_readonly_select),
        TestCase("T1-SQL-03", 1, "SQL Tools", "sql_check runs PRAGMA integrity_check", t1_sql_03_integrity_check_ok),
        TestCase("T1-SQL-04", 1, "SQL Tools", "sql_check evaluates passing invariant assertions", t1_sql_04_invariant_assertions_pass),
        TestCase("T1-SQL-05", 1, "SQL Tools", "sql_check reports invariant assertion failure", t1_sql_05_invariant_assertions_fail),
        TestCase("T1-MOT-01", 1, "Motifs & Channels", "sequential and router motifs", t1_mot_01_sequential_and_router),
        TestCase("T1-MOT-02", 1, "Motifs & Channels", "fanOutFanIn with csBarrier merge", t1_mot_02_fanout_fanin_barrier),
        TestCase("T1-MOT-03", 1, "Motifs & Channels", "critiqueLoop and toolLoop bounded iteration", t1_mot_03_critique_and_tool_loops),
        TestCase("T1-MOT-04", 1, "Motifs & Channels", "supervisor delegation motif", t1_mot_04_supervisor_delegation),
        TestCase("T1-MOT-05", 1, "Motifs & Channels", "concurrentPanel and debate motifs", t1_mot_05_concurrent_panel_and_debate),
        TestCase("T1-ERR-01", 1, "Fail-Closed & Security", "Unknown CLI subcommand and flag exit 2", t1_err_01_unknown_cmd_and_flag),
        TestCase("T1-ERR-02", 1, "Fail-Closed & Security", "Missing input file exits 1", t1_err_02_missing_input_file),
        TestCase("T1-ERR-03", 1, "Fail-Closed & Security", "Invalid JSON syntax exits 1", t1_err_03_invalid_json_syntax),
        TestCase("T1-ERR-04", 1, "Fail-Closed & Security", "Declared error path routing (D6)", t1_err_04_declared_error_routing_d6),
        TestCase("T1-ERR-05", 1, "Fail-Closed & Security", "Non-interactive closed stdin with TERM=dumb", t1_err_05_noninteractive_term_dumb),
    ]
