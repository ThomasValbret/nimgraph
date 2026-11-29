"""Tier 2: Boundary & Corner Cases (50 tests across 10 feature areas)."""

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
    assert_valid_utf8,
    build_tool_graph,
    load_json,
    make_temp_workspace,
    run_cli,
    seed_docs_workspace,
    seed_dummy_keys,
    seed_sqlite_db,
    visible_width,
    write_json,
)


# ---------------------------------------------------------------------------
# Area 1: CLI Surface (T2-CLI-01..05)
# ---------------------------------------------------------------------------

def t2_cli_01_missing_positional_arg(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        for sub in ("run", "replay", "validate", "inspect"):
            res = run_cli(cfg.primary_cmd, [sub], cwd=ws)
            assert res.returncode == 2, f"{sub} missing arg exited {res.returncode}"
            assert res.stderr.strip()


def t2_cli_02_extra_positional_args(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r1 = run_cli(cfg.primary_cmd, ["nodes", "extra"], cwd=ws)
        r2 = run_cli(cfg.primary_cmd, ["motifs", "extra"], cwd=ws)
        r3 = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "valid_basic.json"), "extra.json"], cwd=ws)
        for r in (r1, r2, r3):
            assert r.returncode == 2 and r.stderr.strip()


def t2_cli_03_invalid_enum_flags(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r1 = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "invalid"], cwd=ws)
        r2 = run_cli(cfg.primary_cmd, ["demo", "--layout", "grid"], cwd=ws)
        r3 = run_cli(cfg.primary_cmd, ["demo", "--motif", "unknown"], cwd=ws)
        for r in (r1, r2, r3):
            assert r.returncode == 2 and r.stderr.strip()


def t2_cli_04_invalid_numeric_flags(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        cases = [
            ["demo", "--width", "0"],
            ["demo", "--width", "-10"],
            ["demo", "--width", "abc"],
            ["demo", "--concurrency", "0"],
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--max-budget-eur", "-0.5"],
        ]
        for argv in cases:
            res = run_cli(cfg.primary_cmd, argv, cwd=ws)
            assert res.returncode == 2, f"{argv} exited {res.returncode}, expected 2"
            assert res.stderr.strip()


def t2_cli_05_subcommand_help_isolation(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        for sub in ("run", "replay", "demo"):
            res = run_cli(cfg.primary_cmd, [sub, "--help"], cwd=ws)
            assert res.returncode == 0, f"{sub} --help exited {res.returncode}"
            assert "Usage:" in res.stdout


# ---------------------------------------------------------------------------
# Area 2: Schemas & Replay (T2-SCH-01..05)
# ---------------------------------------------------------------------------

def t2_sch_01_missing_schema_version(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r1 = run_cli(cfg.primary_cmd, ["validate", str(GRAPHS_DIR / "bad_missing_schema.json")], cwd=ws)
        r2 = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "bad_missing_schema.json"), "--mode", "mock"], cwd=ws)
        for r in (r1, r2):
            assert r.returncode == 1
            assert "schemaVersion" in r.stderr


def t2_sch_02_unsupported_schema_version(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r_g = run_cli(cfg.primary_cmd, ["validate", str(GRAPHS_DIR / "bad_wrong_schema.json")], cwd=ws)
        r_t = run_cli(cfg.primary_cmd, ["replay", str(TRACES_DIR / "bad_schema_trace.json")], cwd=ws)
        r_i = run_cli(cfg.primary_cmd, ["inspect", str(TRACES_DIR / "bad_schema_trace.json")], cwd=ws)
        for r in (r_g, r_t, r_i):
            assert r.returncode == 1
            assert "schemaVersion" in r.stderr


def t2_sch_03_unknown_closed_enum(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(cfg.primary_cmd, ["validate", str(GRAPHS_DIR / "bad_unknown_enum.json")], cwd=ws)
        assert res.returncode == 1 and res.stderr.strip()


def t2_sch_04_dangling_edge_and_missing_role(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r_edge = run_cli(cfg.primary_cmd, ["validate", str(GRAPHS_DIR / "bad_dangling_edge.json")], cwd=ws)
        assert r_edge.returncode == 1 and r_edge.stderr.strip()

        g = load_json(GRAPHS_DIR / "valid_basic.json")
        g["nodes"][1]["roleId"] = "nonexistent_role_xyz"
        gp = write_json(Path(ws) / "bad_role_ref.json", g)
        r_role = run_cli(cfg.primary_cmd, ["validate", str(gp), "--roles", str(ROLES_DIR)], cwd=ws)
        assert r_role.returncode == 1 and r_role.stderr.strip()


def t2_sch_05_mkinfo_routing_rejected(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r1 = run_cli(cfg.primary_cmd, ["validate", str(GRAPHS_DIR / "bad_mkinfo_routing.json")], cwd=ws)
        r2 = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "bad_mkinfo_routing.json"), "--mode", "mock"], cwd=ws)
        assert r1.returncode == 1 and r2.returncode == 1
        assert "mkInfo" in r1.stderr


# ---------------------------------------------------------------------------
# Area 3: ANSI Renderer (T2-REN-01..05)
# ---------------------------------------------------------------------------

def t2_ren_01_narrow_width_boundary(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r40 = run_cli(cfg.primary_cmd, ["demo", "--motif", "panel", "--mode", "mock", "--layout", "juxtaposed", "--width", "40"], cwd=ws)
        r39 = run_cli(cfg.primary_cmd, ["demo", "--motif", "panel", "--mode", "mock", "--layout", "juxtaposed", "--width", "39"], cwd=ws)
        assert r40.returncode == 0 and r39.returncode == 0
        assert_juxtaposed_layout(r40.stdout, max_width=40, require_color=True)
        assert_stream_layout(r39.stdout, require_color=True)


def t2_ren_02_utf8_and_emoji_wrapping(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        trace = {
            "schemaVersion": "1.0",
            "graphId": "utf8_wrap",
            "mode": "mock",
            "prompt": "utf8",
            "usage": {"inputTokens": 10, "outputTokens": 10, "requestCount": 1, "spentEur": 0.0001},
            "events": [
                {"seq": 1, "timestampMs": 1, "nodeId": "n1", "interlocutorId": "architect", "kind": "utterance", "text": "éàü日本語テスト — 🚀✨ verification payload", "meta": {}},
                {"seq": 2, "timestampMs": 2, "nodeId": "n2", "interlocutorId": "reviewer", "kind": "utterance", "text": "Contrôle qualité café naïve — 🔒✅ confirmed", "meta": {}},
            ],
            "deltas": [],
            "finalState": {"version": 0, "slots": {}},
            "status": "ok",
        }
        tp = write_json(Path(ws) / "utf8_trace.json", trace)
        res = run_cli(cfg.primary_cmd, ["replay", str(tp), "--layout", "juxtaposed", "--width", "60"], use_pty=True, cwd=ws)
        assert res.returncode == 0, res.stderr
        assert_valid_utf8(res.stdout_bytes)
        assert_juxtaposed_layout(res.stdout, max_width=60, require_color=True)


def t2_ren_03_unbroken_long_token(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        long_url = "https://example.test/" + ("x" * 110)
        trace = {
            "schemaVersion": "1.0",
            "graphId": "long_tok",
            "mode": "mock",
            "prompt": "url",
            "usage": {"inputTokens": 10, "outputTokens": 10, "requestCount": 1, "spentEur": 0.0001},
            "events": [
                {"seq": 1, "timestampMs": 1, "nodeId": "n1", "interlocutorId": "architect", "kind": "utterance", "text": long_url, "meta": {}},
                {"seq": 2, "timestampMs": 2, "nodeId": "n2", "interlocutorId": "reviewer", "kind": "utterance", "text": "Checked " + ("y" * 90), "meta": {}},
            ],
            "deltas": [],
            "finalState": {"version": 0, "slots": {}},
            "status": "ok",
        }
        tp = write_json(Path(ws) / "long_trace.json", trace)
        res = run_cli(cfg.primary_cmd, ["replay", str(tp), "--layout", "juxtaposed", "--width", "60", "--no-color"], cwd=ws)
        assert res.returncode == 0, res.stderr
        assert_juxtaposed_layout(res.stdout, max_width=60, require_color=False)


def t2_ren_04_embedded_newlines_and_empty(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        trace = {
            "schemaVersion": "1.0",
            "graphId": "nl_empty",
            "mode": "mock",
            "prompt": "nl",
            "usage": {"inputTokens": 10, "outputTokens": 10, "requestCount": 1, "spentEur": 0.0001},
            "events": [
                {"seq": 1, "timestampMs": 1, "nodeId": "n1", "interlocutorId": "architect", "kind": "utterance", "text": "", "meta": {}},
                {"seq": 2, "timestampMs": 2, "nodeId": "n2", "interlocutorId": "reviewer", "kind": "utterance", "text": "line1\n\nline3", "meta": {}},
            ],
            "deltas": [],
            "finalState": {"version": 0, "slots": {}},
            "status": "ok",
        }
        tp = write_json(Path(ws) / "nl_trace.json", trace)
        res = run_cli(cfg.primary_cmd, ["replay", str(tp), "--layout", "juxtaposed", "--width", "80", "--no-color"], cwd=ws)
        assert res.returncode == 0, res.stderr
        assert "line1" in res.stdout and "line3" in res.stdout
        for ln in res.stdout.splitlines():
            assert visible_width(ln) <= 80


def t2_ren_05_single_interlocutor_juxtaposed(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--layout", "juxtaposed", "--width", "80"],
            cwd=ws,
        )
        assert res.returncode == 0, res.stderr
        assert res.stdout.strip(), "Expected non-empty output for single interlocutor"
        for idx, ln in enumerate(res.stdout.splitlines()):
            w = visible_width(ln)
            assert w <= 80, f"Line {idx + 1} visible width {w} exceeds 80: {ln!r}"
        assert_stream_layout(res.stdout, expected_interlocutors=["architect"])


# ---------------------------------------------------------------------------
# Area 4: LLM & Budget (T2-LLM-01..05)
# ---------------------------------------------------------------------------

def t2_llm_01_zero_budget_blocks_llm(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--max-budget-eur", "0.0"],
            cwd=ws,
        )
        assert res.returncode == 1
        assert "budget" in res.stderr.lower()


def t2_llm_02_tiny_budget_stops_mid_graph(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "budget_trace.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "motif_sequential.json"), "--mode", "mock", "--max-budget-eur", "0.00003", "--trace", str(tpath)],
            cwd=ws,
        )
        assert res.returncode == 1
        trace = load_json(tpath)
        assert trace["usage"]["spentEur"] <= 0.00003


def t2_llm_03_empty_and_large_prompt(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r_empty = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--prompt", ""], cwd=ws)
        assert r_empty.returncode == 0, r_empty.stderr
        assert r_empty.stdout.strip(), "Expected non-empty stdout for empty prompt"
        big_prompt = "P" * 16384
        tpath = Path(ws) / "big_prompt_trace.json"
        r_big = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--prompt", big_prompt, "--trace", str(tpath)],
            cwd=ws,
        )
        assert r_big.returncode == 0, r_big.stderr
        assert r_big.stdout.strip(), "Expected non-empty stdout for 16KB prompt"
        trace = load_json(tpath)
        assert trace["usage"]["requestCount"] >= 1, f"Expected >= 1 LLM request, got {trace['usage']}"
        assert ("P" * 32) in trace.get("prompt", ""), "Trace did not record 16KB prompt"
        analysis = str(trace["finalState"]["slots"].get("analysis", ""))
        assert ("P" * 32) in analysis or "mock" in analysis.lower(), (
            f"Unexpected mock analysis response for 16KB prompt: {analysis[:120]!r}"
        )
        assert ("P" * 32) in r_big.stdout or "mock" in r_big.stdout.lower(), (
            f"Expected mock response or prompt echo in stdout, got: {r_big.stdout[:120]!r}"
        )


def t2_llm_04_gemini_missing_keys_fails_closed(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "gemini"],
            cwd=ws,
        )
        assert res.returncode == 1
        assert res.stderr.strip()


def t2_llm_05_special_chars_prompt_json_escape(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tpath = Path(ws) / "special_trace.json"
        special = 'Test "quotes" \\n \\t <> & café'
        r_run = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--prompt", special, "--trace", str(tpath)],
            cwd=ws,
        )
        assert r_run.returncode == 0, r_run.stderr
        trace = load_json(tpath)
        assert trace["schemaVersion"] == "1.1"
        assert special in trace["prompt"]
        r_rep = run_cli(cfg.primary_cmd, ["replay", str(tpath), "--no-color"], cwd=ws)
        assert r_rep.returncode == 0, r_rep.stderr
        assert_no_ansi(r_rep.stdout)


# ---------------------------------------------------------------------------
# Area 5: Dev Tools (T2-DEV-01..05)
# ---------------------------------------------------------------------------

def t2_dev_01_path_traversal_blocked(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(
            ws_p / "g.json",
            build_tool_graph("dev_trav", [("r", "dev_file_read", {"path": "../../etc/passwd"}, "r_out")]),
        )
        tpath = ws_p / "trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1
        out = load_json(tpath)["finalState"]["slots"]["r_out"]
        err_low = str(out.get("error", "")).lower()
        assert out["ok"] is False and err_low.strip()
        assert any(kw in err_low for kw in ("jail", "sandbox", "outside", "traversal", "forbidden")), (
            f"Expected workspace jail/traversal error message, got: {out.get('error')!r}"
        )


def t2_dev_02_read_missing_and_directory(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        for idx, target in enumerate(("missing.txt", ".")):
            gpath = write_json(ws_p / f"g{idx}.json", build_tool_graph(f"dev_bad_{idx}", [("r", "dev_file_read", {"path": target}, "r_out")]))
            tpath = ws_p / f"t{idx}.json"
            res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
            assert res.returncode == 1
            assert load_json(tpath)["finalState"]["slots"]["r_out"]["ok"] is False


def t2_dev_03_text_search_empty_and_no_match(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        work_dir = ws_p / "work"
        work_dir.mkdir()
        (work_dir / "a.txt").write_text("hello", encoding="utf-8")
        g_nomatch = write_json(ws_p / "g1.json", build_tool_graph("s1", [("s", "dev_text_search", {"query": "ZZZ_NO_MATCH_999", "path": "work"}, "s_out")]))
        t1 = ws_p / "t1.json"
        r1 = run_cli(cfg.primary_cmd, ["run", str(g_nomatch), "--mode", "mock", "--trace", str(t1)], cwd=ws_p)
        assert r1.returncode == 0
        assert load_json(t1)["finalState"]["slots"]["s_out"]["data"]["matches"] == []

        g_empty = write_json(ws_p / "g2.json", build_tool_graph("s2", [("s", "dev_text_search", {"query": "", "path": "work"}, "s_out")]))
        t2 = ws_p / "t2.json"
        r2 = run_cli(cfg.primary_cmd, ["run", str(g_empty), "--mode", "mock", "--trace", str(t2)], cwd=ws_p)
        assert r2.returncode == 1
        assert load_json(t2)["finalState"]["slots"]["s_out"]["ok"] is False


def t2_dev_04_git_in_nongit_dir(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("ng", [("gs", "dev_git_status", {}, "gs_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1
        assert load_json(tpath)["finalState"]["slots"]["gs_out"]["ok"] is False


def t2_dev_05_shell_nonzero_exit_and_stderr(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("sh_err", [("sh", "dev_shell", {"command": "echo err_msg >&2; exit 42"}, "sh_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1
        sh_out = load_json(tpath)["finalState"]["slots"]["sh_out"]
        assert sh_out["ok"] is False and sh_out["data"]["exitCode"] == 42 and "err_msg" in sh_out["data"]["stderr"]


# ---------------------------------------------------------------------------
# Area 6: Web Tools (T2-WEB-01..05)
# ---------------------------------------------------------------------------

def t2_web_01_ssrf_loopback_blocked(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        for idx, url in enumerate(("http://127.0.0.1:80/", "http://localhost:8080/", "http://[::1]/")):
            gpath = write_json(ws_p / f"g{idx}.json", build_tool_graph(f"ssrf_{idx}", [("wf", "web_fetch", {"url": url}, "wf_out")]))
            tpath = ws_p / f"t{idx}.json"
            res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
            assert res.returncode == 1
            out = load_json(tpath)["finalState"]["slots"]["wf_out"]
            err_low = str(out.get("error", "")).lower()
            assert out["ok"] is False and err_low.strip()
            assert any(kw in err_low for kw in ("ssrf", "private", "loopback", "blocked", "forbidden")), (
                f"Expected SSRF/loopback error message, got: {out.get('error')!r}"
            )


def t2_web_02_ssrf_rfc1918_and_metadata_blocked(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        for idx, url in enumerate(("http://10.0.0.1/", "http://192.168.1.1/", "http://169.254.169.254/latest/meta-data/")):
            gpath = write_json(ws_p / f"g{idx}.json", build_tool_graph(f"priv_{idx}", [("wf", "web_fetch", {"url": url}, "wf_out")]))
            tpath = ws_p / f"t{idx}.json"
            res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
            assert res.returncode == 1
            assert load_json(tpath)["finalState"]["slots"]["wf_out"]["ok"] is False


def t2_web_03_disallowed_url_schemes(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        for idx, url in enumerate(("file:///etc/passwd", "ftp://example.com/a", "")):
            gpath = write_json(ws_p / f"g{idx}.json", build_tool_graph(f"sch_{idx}", [("wf", "web_fetch", {"url": url}, "wf_out")]))
            tpath = ws_p / f"t{idx}.json"
            res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
            assert res.returncode == 1
            assert load_json(tpath)["finalState"]["slots"]["wf_out"]["ok"] is False


def t2_web_04_web_search_empty_and_zero_limit(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        for idx, args in enumerate(({"query": ""}, {"query": "nim", "limit": 0})):
            gpath = write_json(ws_p / f"g{idx}.json", build_tool_graph(f"wsb_{idx}", [("ws", "web_search", args, "ws_out")]))
            tpath = ws_p / f"t{idx}.json"
            res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
            assert res.returncode == 1
            assert load_json(tpath)["finalState"]["slots"]["ws_out"]["ok"] is False


def t2_web_05_web_fetch_http_error_fixture(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("wf404", [("wf", "web_fetch", {"url": "https://docs.example.test/notfound"}, "wf_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1
        out = load_json(tpath)["finalState"]["slots"]["wf_out"]
        assert out["ok"] is False and "404" in out["error"]


# ---------------------------------------------------------------------------
# Area 7: Doc Tools (T2-DOC-01..05)
# ---------------------------------------------------------------------------

def t2_doc_01_index_empty_directory(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("d_empty", [("di", "doc_index", {"path": "."}, "di_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        assert load_json(tpath)["finalState"]["slots"]["di_out"]["data"]["entries"] == []


def t2_doc_02_extract_nonexistent_section(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        gpath = write_json(ws_p / "g.json", build_tool_graph("d_miss", [("de", "doc_extract", {"path": "docs/spec_sample.md", "target": "## Nonexistent"}, "de_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1
        assert load_json(tpath)["finalState"]["slots"]["de_out"]["ok"] is False


def t2_doc_03_doc_path_traversal_blocked(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("d_trav", [("di", "doc_index", {"path": "../../etc"}, "di_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1
        assert load_json(tpath)["finalState"]["slots"]["di_out"]["ok"] is False


def t2_doc_04_search_regex_punctuation_safe(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_docs_workspace(ws_p)
        gpath = write_json(ws_p / "g.json", build_tool_graph("d_punct", [("ds", "doc_search", {"path": ".", "query": "[a-z]+(foo"}, "ds_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        assert load_json(tpath)["finalState"]["slots"]["ds_out"]["data"]["hits"] == []


def t2_doc_05_check_empty_and_unclosed_fence(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        (ws_p / "empty.md").write_text("", encoding="utf-8")
        (ws_p / "unclosed.md").write_text("# Title\n```nim\nproc x() = discard\n", encoding="utf-8")
        gpath = write_json(ws_p / "g.json", build_tool_graph("d_mal", [("dc", "doc_check", {"path": "."}, "dc_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 0, res.stderr
        dc_out = load_json(tpath)["finalState"]["slots"]["dc_out"]
        assert dc_out["ok"] is True
        assert isinstance(dc_out["data"]["passed"], bool)


# ---------------------------------------------------------------------------
# Area 8: SQL Tools (T2-SQL-01..05)
# ---------------------------------------------------------------------------

def t2_sql_01_write_ddl_rejected(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "app.db", "clean")
        for idx, stmt in enumerate(("INSERT INTO users VALUES (9, 'X', 'dev')", "DROP TABLE users", "UPDATE users SET name='Z'")):
            gpath = write_json(ws_p / f"g{idx}.json", build_tool_graph(f"sql_w_{idx}", [("sq", "sql_query", {"db": "app.db", "sql": stmt}, "sq_out")]))
            tpath = ws_p / f"t{idx}.json"
            res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
            assert res.returncode == 1
            assert load_json(tpath)["finalState"]["slots"]["sq_out"]["ok"] is False


def t2_sql_02_multistatement_injection_rejected(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "app.db", "clean")
        gpath = write_json(ws_p / "g.json", build_tool_graph("sql_inj", [("sq", "sql_query", {"db": "app.db", "sql": "SELECT 1; DROP TABLE users;"}, "sq_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1
        assert load_json(tpath)["finalState"]["slots"]["sq_out"]["ok"] is False


def t2_sql_03_syntax_error_and_missing_table(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "app.db", "clean")
        for idx, stmt in enumerate(("SELEC * FORM nope", "SELECT * FROM nonexistent_table")):
            gpath = write_json(ws_p / f"g{idx}.json", build_tool_graph(f"sql_syn_{idx}", [("sq", "sql_query", {"db": "app.db", "sql": stmt}, "sq_out")]))
            tpath = ws_p / f"t{idx}.json"
            res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
            assert res.returncode == 1
            assert load_json(tpath)["finalState"]["slots"]["sq_out"]["ok"] is False


def t2_sql_04_outside_workspace_db_blocked(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        gpath = write_json(ws_p / "g.json", build_tool_graph("sql_jail", [("ss", "sql_schema", {"db": "../../outside.db"}, "ss_out")]))
        tpath = ws_p / "t.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gpath), "--mode", "mock", "--trace", str(tpath)], cwd=ws_p)
        assert res.returncode == 1
        assert load_json(tpath)["finalState"]["slots"]["ss_out"]["ok"] is False


def t2_sql_05_empty_db_and_corrupt_file(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_sqlite_db(ws_p / "empty.db", "empty")
        seed_sqlite_db(ws_p / "corrupt.db", "corrupt")
        g_empty = write_json(ws_p / "ge.json", build_tool_graph("sql_e", [("ss", "sql_schema", {"db": "empty.db"}, "ss_out")]))
        te = ws_p / "te.json"
        re_res = run_cli(cfg.primary_cmd, ["run", str(g_empty), "--mode", "mock", "--trace", str(te)], cwd=ws_p)
        assert re_res.returncode == 0
        assert load_json(te)["finalState"]["slots"]["ss_out"]["data"]["tables"] == []

        g_cor = write_json(ws_p / "gc.json", build_tool_graph("sql_c", [("sc", "sql_check", {"db": "corrupt.db"}, "sc_out")]))
        tc = ws_p / "tc.json"
        rc_res = run_cli(cfg.primary_cmd, ["run", str(g_cor), "--mode", "mock", "--trace", str(tc)], cwd=ws_p)
        assert rc_res.returncode == 1
        assert load_json(tc)["finalState"]["slots"]["sc_out"]["ok"] is False


# ---------------------------------------------------------------------------
# Area 9: Motifs & Channels (T2-MOT-01..05)
# ---------------------------------------------------------------------------

def t2_mot_01_router_nomatch_fails_closed(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        g = load_json(GRAPHS_DIR / "motif_router.json")
        g["slots"]["route_choice"] = "unmatched_value"
        gp = write_json(Path(ws) / "nomatch_router.json", g)
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock"], cwd=ws)
        assert res.returncode == 1
        assert res.stderr.strip()


def t2_mot_02_critique_loop_max_iterations_guard(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        g = load_json(GRAPHS_DIR / "motif_critique_loop.json")
        g["nodes"][2]["maxIterations"] = 3
        gp = write_json(Path(ws) / "crit3.json", g)
        tp = Path(ws) / "crit3_trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--trace", str(tp)], cwd=ws, timeout=10.0)
        assert res.returncode == 0, res.stderr
        crit_events = [ev for ev in load_json(tp)["events"] if ev["nodeId"] == "critic"]
        assert len(crit_events) == 3


def t2_mot_03_fanout_partial_branch_failure(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        graph = {
            "schemaVersion": "1.0",
            "id": "fanout_fail",
            "name": "Partial Fanout Failure",
            "motif": "fanOutFanIn",
            "maxSteps": 16,
            "slots": {},
            "nodes": [
                {"id": "start", "category": "ncStart", "meta": {}},
                {"id": "ok_branch", "category": "ncLlm", "roleId": "architect", "interlocutorId": "architect", "promptTemplate": "OK", "outputSlot": "ok_s", "meta": {}},
                {"id": "bad_branch", "category": "ncTool", "toolName": "dev_file_read", "toolArgs": {"path": "missing.txt"}, "outputSlot": "bad_s", "meta": {}},
                {"id": "merge", "category": "ncMerge", "outputSlot": "merged", "meta": {}},
                {"id": "end", "category": "ncEnd", "meta": {}},
            ],
            "edges": [
                {"id": "e1", "from": "start", "to": "ok_branch", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
                {"id": "e2", "from": "start", "to": "bad_branch", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
                {"id": "e3", "from": "ok_branch", "to": "merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e4", "from": "bad_branch", "to": "merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e5", "from": "merge", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
            ],
            "meta": {},
        }
        gp = write_json(ws_p / "fanfail.json", graph)
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock"], cwd=ws_p, timeout=10.0)
        assert res.returncode == 1 and not res.timed_out


def t2_mot_04_concurrent_delta_determinism(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        outputs: list[str] = []
        for idx in range(5):
            tp = Path(ws) / f"det_{idx}.json"
            res = run_cli(
                cfg.primary_cmd,
                ["run", str(GRAPHS_DIR / "motif_fanout_fanin.json"), "--mode", "mock", "--concurrency", "4", "--trace", str(tp)],
                cwd=ws,
            )
            assert res.returncode == 0, res.stderr
            outputs.append(tp.read_text(encoding="utf-8"))
        assert all(o == outputs[0] for o in outputs), "Concurrent barrier trace differed across 5 runs"


def t2_mot_05_channel_semantics_accepted(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        graph = {
            "schemaVersion": "1.0",
            "id": "all_channels",
            "name": "All 5 Channel Semantics",
            "motif": "fanOutFanIn",
            "maxSteps": 16,
            "slots": {},
            "nodes": [
                {"id": "start", "category": "ncStart", "meta": {}},
                {"id": "n1", "category": "ncLlm", "roleId": "architect", "interlocutorId": "architect", "promptTemplate": "N1", "outputSlot": "s1", "meta": {}},
                {"id": "n2", "category": "ncLlm", "roleId": "developer", "interlocutorId": "developer", "promptTemplate": "N2", "outputSlot": "s2", "meta": {}},
                {"id": "n3", "category": "ncLlm", "roleId": "reviewer", "interlocutorId": "reviewer", "promptTemplate": "N3", "outputSlot": "s3", "meta": {}},
                {"id": "merge", "category": "ncMerge", "outputSlot": "merged", "meta": {}},
                {"id": "end", "category": "ncEnd", "meta": {}},
            ],
            "edges": [
                {"id": "e1", "from": "start", "to": "n1", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
                {"id": "e2", "from": "start", "to": "n2", "kind": "mkControl", "semantics": "csQueue", "meta": {}},
                {"id": "e3", "from": "start", "to": "n3", "kind": "mkControl", "semantics": "csLatest", "meta": {}},
                {"id": "e4", "from": "n1", "to": "merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e5", "from": "n2", "to": "merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e6", "from": "n3", "to": "merge", "kind": "mkData", "semantics": "csBarrier", "meta": {}},
                {"id": "e7", "from": "merge", "to": "end", "kind": "mkControl", "semantics": "csBroadcast", "meta": {}},
            ],
            "meta": {},
        }
        gp = write_json(Path(ws) / "ch.json", graph)
        tp = Path(ws) / "ch_trace.json"
        res = run_cli(cfg.primary_cmd, ["run", str(gp), "--mode", "mock", "--trace", str(tp)], cwd=ws)
        assert res.returncode == 0, res.stderr
        trace = load_json(tp)
        executed = {ev["nodeId"] for ev in trace.get("events", [])} | {
            d["nodeId"] for d in trace.get("deltas", [])
        }
        for expected_nid in ("n1", "n2", "n3", "merge"):
            assert expected_nid in executed, f"Expected node {expected_nid!r} to execute, got {sorted(executed)}"
        slots = trace["finalState"]["slots"]
        for slot_name in ("s1", "s2", "s3", "merged"):
            assert slot_name in slots, f"Expected slot {slot_name!r} in finalState, got {sorted(slots)}"


# ---------------------------------------------------------------------------
# Area 10: Fail-Closed & Security (T2-ERR-01..05)
# ---------------------------------------------------------------------------

def t2_err_01_undeclared_error_aborts(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tp = Path(ws) / "err.json"
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "undeclared_error_graph.json"), "--mode", "mock", "--trace", str(tp)],
            cwd=ws,
        )
        assert res.returncode == 1
        trace = load_json(tp)
        assert trace["status"] == "error" and any(ev["kind"] == "error" for ev in trace["events"])


def t2_err_02_unwritable_trace_path(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(GRAPHS_DIR / "valid_basic.json"), "--mode", "mock", "--trace", "/nonexistent_dir_e2e_xyz/t.json"],
            cwd=ws,
        )
        assert res.returncode == 1 and res.stderr.strip()


def t2_err_03_secret_redaction_probe(cfg: TargetConfig) -> None:
    sentinel = "DUMMY_SECRET_E2E_987654"
    with make_temp_workspace() as ws:
        ws_p = Path(ws)
        seed_dummy_keys(ws_p, sentinel=sentinel)
        tp = ws_p / "trace.json"
        cp = ws_p / "ckpt.json"
        gpath = write_json(
            ws_p / "g.json",
            build_tool_graph("sec_read", [("r", "dev_file_read", {"path": ".keys"}, "r_out")]),
        )
        res = run_cli(
            cfg.primary_cmd,
            ["run", str(gpath), "--mode", "mock", "--prompt", f"probe {sentinel}", "--trace", str(tp), "--checkpoint", str(cp)],
            cwd=ws_p,
        )
        assert res.returncode == 0, res.stderr
        for blob in (res.stdout, res.stderr, tp.read_text(encoding="utf-8"), cp.read_text(encoding="utf-8")):
            assert sentinel not in blob, "Dummy secret sentinel leaked into output or persisted artifact"


def t2_err_04_truncated_trace_replay(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        tp = Path(ws) / "trunc.json"
        tp.write_text('{"schemaVersion": "1.0", "events": [', encoding="utf-8")
        res = run_cli(cfg.primary_cmd, ["replay", str(tp)], cwd=ws)
        assert res.returncode == 1 and res.stderr.strip()


def t2_err_05_unbounded_cycle_rejected(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        r_val = run_cli(cfg.primary_cmd, ["validate", str(GRAPHS_DIR / "bad_unbounded_cycle.json")], cwd=ws)
        r_run = run_cli(cfg.primary_cmd, ["run", str(GRAPHS_DIR / "bad_unbounded_cycle.json"), "--mode", "mock"], cwd=ws, timeout=10.0)
        assert r_val.returncode == 1 and r_run.returncode == 1
        assert not r_run.timed_out


def get_cases() -> list[TestCase]:
    return [
        TestCase("T2-CLI-01", 2, "CLI Surface", "Missing required positional argument exits 2", t2_cli_01_missing_positional_arg),
        TestCase("T2-CLI-02", 2, "CLI Surface", "Extra unexpected positional args exit 2", t2_cli_02_extra_positional_args),
        TestCase("T2-CLI-03", 2, "CLI Surface", "Invalid enum flag values exit 2", t2_cli_03_invalid_enum_flags),
        TestCase("T2-CLI-04", 2, "CLI Surface", "Invalid numeric flags exit 2", t2_cli_04_invalid_numeric_flags),
        TestCase("T2-CLI-05", 2, "CLI Surface", "Subcommand --help isolation", t2_cli_05_subcommand_help_isolation),
        TestCase("T2-SCH-01", 2, "Schemas & Replay", "Missing schemaVersion fails closed", t2_sch_01_missing_schema_version),
        TestCase("T2-SCH-02", 2, "Schemas & Replay", "Unsupported schemaVersion fails closed", t2_sch_02_unsupported_schema_version),
        TestCase("T2-SCH-03", 2, "Schemas & Replay", "Unknown closed enum fails closed", t2_sch_03_unknown_closed_enum),
        TestCase("T2-SCH-04", 2, "Schemas & Replay", "Dangling edge and missing role fail closed", t2_sch_04_dangling_edge_and_missing_role),
        TestCase("T2-SCH-05", 2, "Schemas & Replay", "mkInfo connected to ncRouter rejected (SPEC 5.4)", t2_sch_05_mkinfo_routing_rejected),
        TestCase("T2-REN-01", 2, "ANSI Renderer", "Narrow width boundary 40 vs 39", t2_ren_01_narrow_width_boundary),
        TestCase("T2-REN-02", 2, "ANSI Renderer", "Multi-byte UTF-8 and emoji wrapping in PTY", t2_ren_02_utf8_and_emoji_wrapping),
        TestCase("T2-REN-03", 2, "ANSI Renderer", "Unbroken 120-char token hard-wraps within width", t2_ren_03_unbroken_long_token),
        TestCase("T2-REN-04", 2, "ANSI Renderer", "Embedded newlines and empty utterances", t2_ren_04_embedded_newlines_and_empty),
        TestCase("T2-REN-05", 2, "ANSI Renderer", "Single interlocutor under --layout juxtaposed", t2_ren_05_single_interlocutor_juxtaposed),
        TestCase("T2-LLM-01", 2, "LLM & Budget", "Zero budget cap blocks LLM call", t2_llm_01_zero_budget_blocks_llm),
        TestCase("T2-LLM-02", 2, "LLM & Budget", "Sub-cent budget ceiling stops mid-graph", t2_llm_02_tiny_budget_stops_mid_graph),
        TestCase("T2-LLM-03", 2, "LLM & Budget", "Empty prompt and 16KB prompt handled", t2_llm_03_empty_and_large_prompt),
        TestCase("T2-LLM-04", 2, "LLM & Budget", "Gemini mode without .keys fails closed", t2_llm_04_gemini_missing_keys_fails_closed),
        TestCase("T2-LLM-05", 2, "LLM & Budget", "Special characters in prompt safely JSON-escaped", t2_llm_05_special_chars_prompt_json_escape),
        TestCase("T2-DEV-01", 2, "Dev Tools", "Path traversal blocked by workspace jail", t2_dev_01_path_traversal_blocked),
        TestCase("T2-DEV-02", 2, "Dev Tools", "dev_file_read missing file and directory", t2_dev_02_read_missing_and_directory),
        TestCase("T2-DEV-03", 2, "Dev Tools", "dev_text_search empty query and zero matches", t2_dev_03_text_search_empty_and_no_match),
        TestCase("T2-DEV-04", 2, "Dev Tools", "dev_git_status in non-git directory", t2_dev_04_git_in_nongit_dir),
        TestCase("T2-DEV-05", 2, "Dev Tools", "dev_shell non-zero exit and stderr capture", t2_dev_05_shell_nonzero_exit_and_stderr),
        TestCase("T2-WEB-01", 2, "Web Tools", "SSRF loopback/localhost blocked", t2_web_01_ssrf_loopback_blocked),
        TestCase("T2-WEB-02", 2, "Web Tools", "SSRF RFC1918 and metadata IP blocked", t2_web_02_ssrf_rfc1918_and_metadata_blocked),
        TestCase("T2-WEB-03", 2, "Web Tools", "Disallowed URL schemes blocked", t2_web_03_disallowed_url_schemes),
        TestCase("T2-WEB-04", 2, "Web Tools", "web_search empty query and zero limit", t2_web_04_web_search_empty_and_zero_limit),
        TestCase("T2-WEB-05", 2, "Web Tools", "web_fetch HTTP 404 fixture fails closed", t2_web_05_web_fetch_http_error_fixture),
        TestCase("T2-DOC-01", 2, "Doc Tools", "doc_index on empty directory", t2_doc_01_index_empty_directory),
        TestCase("T2-DOC-02", 2, "Doc Tools", "doc_extract nonexistent section", t2_doc_02_extract_nonexistent_section),
        TestCase("T2-DOC-03", 2, "Doc Tools", "doc_index path traversal blocked", t2_doc_03_doc_path_traversal_blocked),
        TestCase("T2-DOC-04", 2, "Doc Tools", "doc_search punctuation/regex chars safe", t2_doc_04_search_regex_punctuation_safe),
        TestCase("T2-DOC-05", 2, "Doc Tools", "doc_check on empty and unclosed fence markdown", t2_doc_05_check_empty_and_unclosed_fence),
        TestCase("T2-SQL-01", 2, "SQL Tools", "Write/DDL SQL rejected by read-only guard", t2_sql_01_write_ddl_rejected),
        TestCase("T2-SQL-02", 2, "SQL Tools", "Multi-statement SQL injection rejected", t2_sql_02_multistatement_injection_rejected),
        TestCase("T2-SQL-03", 2, "SQL Tools", "SQL syntax error and nonexistent table", t2_sql_03_syntax_error_and_missing_table),
        TestCase("T2-SQL-04", 2, "SQL Tools", "Outside-workspace DB path traversal blocked", t2_sql_04_outside_workspace_db_blocked),
        TestCase("T2-SQL-05", 2, "SQL Tools", "Empty SQLite DB and corrupt non-DB file", t2_sql_05_empty_db_and_corrupt_file),
        TestCase("T2-MOT-01", 2, "Motifs & Channels", "router no-match fails closed (D6)", t2_mot_01_router_nomatch_fails_closed),
        TestCase("T2-MOT-02", 2, "Motifs & Channels", "critiqueLoop maxIterations guard terminates", t2_mot_02_critique_loop_max_iterations_guard),
        TestCase("T2-MOT-03", 2, "Motifs & Channels", "fanOutFanIn partial branch failure fails closed", t2_mot_03_fanout_partial_branch_failure),
        TestCase("T2-MOT-04", 2, "Motifs & Channels", "Concurrent delta commit determinism across 5 runs", t2_mot_04_concurrent_delta_determinism),
        TestCase("T2-MOT-05", 2, "Motifs & Channels", "All 5 closed ChannelSemantics accepted", t2_mot_05_channel_semantics_accepted),
        TestCase("T2-ERR-01", 2, "Fail-Closed & Security", "Undeclared error path aborts run (D6)", t2_err_01_undeclared_error_aborts),
        TestCase("T2-ERR-02", 2, "Fail-Closed & Security", "Unwritable trace path fails cleanly", t2_err_02_unwritable_trace_path),
        TestCase("T2-ERR-03", 2, "Fail-Closed & Security", "Dummy secret redaction on trace/checkpoint/stdout", t2_err_03_secret_redaction_probe),
        TestCase("T2-ERR-04", 2, "Fail-Closed & Security", "Truncated trace JSON replay fails closed", t2_err_04_truncated_trace_replay),
        TestCase("T2-ERR-05", 2, "Fail-Closed & Security", "Unbounded cycle rejected without hang", t2_err_05_unbounded_cycle_rejected),
    ]
