#!/usr/bin/env python3
"""Contract-compliant offline stub CLI used ONLY by `run_e2e.py --self-test`."""

from __future__ import annotations

import html
import ipaddress
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
sys.dont_write_bytecode = True
import unicodedata
from urllib.parse import urlparse


SCHEMA_VERSION = "1.1"
SUPPORTED_SCHEMA_VERSIONS = ("1.0", "1.1")
CLOSED_NODE_CATEGORIES = (
    "ncStart",
    "ncEnd",
    "ncLlm",
    "ncTool",
    "ncRouter",
    "ncMerge",
    "ncSubgraph",
)
CLOSED_MESSAGE_KINDS = ("mkControl", "mkData", "mkInfo", "mkError")
CLOSED_CHANNEL_SEMANTICS = (
    "csDirect",
    "csBroadcast",
    "csQueue",
    "csLatest",
    "csBarrier",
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
COLOR_PALETTE = (
    "\x1b[36m",  # cyan
    "\x1b[32m",  # green
    "\x1b[33m",  # yellow
    "\x1b[35m",  # magenta
    "\x1b[34m",  # blue
    "\x1b[31m",  # red
)
ANSI_RESET = "\x1b[0m"
SQL_FORBIDDEN_KW = re.compile(
    r"\b(INSERT|UPDATE|DELETE|DROP|ALTER|CREATE|REPLACE|ATTACH|DETACH|VACUUM|REINDEX)\b",
    re.IGNORECASE,
)


def _char_width(ch: str) -> int:
    if unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
        return 0
    if unicodedata.east_asian_width(ch) in ("W", "F"):
        return 2
    return 1


def _display_width(text: str) -> int:
    return sum(_char_width(c) for c in text)


def _wrap_line(text: str, width: int) -> list[str]:
    if width < 1:
        width = 1
    out: list[str] = []
    for raw_para in text.split("\n"):
        if raw_para == "":
            out.append("")
            continue
        cur = ""
        cur_w = 0
        for ch in raw_para:
            cw = _char_width(ch)
            if cur and cur_w + cw > width:
                out.append(cur)
                cur = ch
                cur_w = cw
            else:
                cur += ch
                cur_w += cw
        out.append(cur)
    return out or [""]


def _pad_to_width(text: str, width: int) -> str:
    dw = _display_width(text)
    if dw >= width:
        return text
    return text + (" " * (width - dw))


def _load_workspace_secrets(cwd: Path) -> list[str]:
    secrets: list[str] = []
    keys_file = cwd / ".keys"
    if keys_file.is_file():
        try:
            for line in keys_file.read_text(encoding="utf-8", errors="ignore").splitlines():
                if ":" in line:
                    _, val = line.split(":", 1)
                    val = val.strip()
                    if val:
                        secrets.append(val)
        except OSError:
            pass
    return secrets


def _redact(text: str, secrets: list[str]) -> str:
    res = text
    for sec in secrets:
        if sec:
            res = res.replace(sec, "[REDACTED]")
    return res


def _redact_obj(obj: object, secrets: list[str]) -> object:
    if isinstance(obj, str):
        return _redact(obj, secrets)
    if isinstance(obj, list):
        return [_redact_obj(x, secrets) for x in obj]
    if isinstance(obj, dict):
        return {k: _redact_obj(v, secrets) for k, v in obj.items()}
    return obj


def _eprint(msg: str, secrets: list[str] | None = None) -> None:
    out = _redact(msg, secrets or [])
    sys.stderr.write(out + "\n")


def _load_json_strict(path: Path, expected_kind: str) -> tuple[dict | None, str | None]:
    if not path.is_file():
        return None, f"{expected_kind} file not found: {path}"
    try:
        raw = path.read_text(encoding="utf-8")
        data = json.loads(raw)
    except (OSError, json.JSONDecodeError) as exc:
        return None, f"Invalid JSON in {expected_kind} ({path}): {exc}"
    if not isinstance(data, dict):
        return None, f"{expected_kind} must be a JSON object: {path}"
    sv = data.get("schemaVersion")
    if sv is None:
        return None, f"Missing required schemaVersion in {expected_kind}: {path}"
    if not isinstance(sv, str) or sv not in SUPPORTED_SCHEMA_VERSIONS:
        return (
            None,
            f"Unsupported schemaVersion {sv!r} in {expected_kind} (expected '1.0' or '1.1'): {path}",
        )
    return data, None


def _load_roles_dir(roles_dir: Path | None) -> tuple[dict[str, dict], str | None]:
    roles: dict[str, dict] = {}
    if roles_dir is None:
        return roles, None
    if not roles_dir.is_dir():
        return {}, f"Roles directory not found: {roles_dir}"
    for path in sorted(roles_dir.glob("*.json")):
        data, err = _load_json_strict(path, "RoleSpec")
        if err:
            return {}, err
        assert data is not None
        rid = data.get("id")
        if not isinstance(rid, str) or not rid.strip():
            return {}, f"RoleSpec missing valid id in {path}"
        roles[rid] = data
    return roles, None


def _validate_graph(graph: dict, roles: dict[str, dict], roles_provided: bool) -> str | None:
    nodes = graph.get("nodes")
    edges = graph.get("edges")
    if not isinstance(nodes, list) or not isinstance(edges, list):
        return "GraphDef must contain 'nodes' and 'edges' arrays"

    node_map: dict[str, dict] = {}
    start_count = 0
    end_count = 0
    for node in nodes:
        if not isinstance(node, dict):
            return "Each node must be an object"
        nid = node.get("id")
        cat = node.get("category")
        if not isinstance(nid, str) or not nid:
            return "Node missing valid string id"
        if nid in node_map:
            return f"Duplicate node id: {nid}"
        if cat not in CLOSED_NODE_CATEGORIES:
            return f"Unknown NodeCategory {cat!r} on node {nid}"
        if cat == "ncStart":
            start_count += 1
        elif cat == "ncEnd":
            end_count += 1
        if cat == "ncLlm":
            rid = node.get("roleId")
            if roles_provided and isinstance(rid, str) and rid and rid not in roles:
                return f"Node {nid} references unknown roleId {rid!r}"
        if cat == "ncTool":
            tname = node.get("toolName")
            if tname not in CANONICAL_TOOLS:
                return f"Node {nid} references unknown toolName {tname!r}"
        node_map[nid] = node

    if start_count < 1 or end_count < 1:
        return "GraphDef must contain at least one ncStart and one ncEnd node"

    adj: dict[str, list[str]] = {nid: [] for nid in node_map}
    has_loop_guard = False
    for edge in edges:
        if not isinstance(edge, dict):
            return "Each edge must be an object"
        src = edge.get("from")
        dst = edge.get("to")
        kind = edge.get("kind")
        sem = edge.get("semantics")
        if src not in node_map:
            return f"Dangling edge source {src!r}"
        if dst not in node_map:
            return f"Dangling edge target {dst!r}"
        if kind not in CLOSED_MESSAGE_KINDS:
            return f"Unknown MessageKind {kind!r}"
        if sem not in CLOSED_CHANNEL_SEMANTICS:
            return f"Unknown ChannelSemantics {sem!r}"
        if kind == "mkInfo" and node_map[dst]["category"] == "ncRouter":
            return f"SPEC 5.4 violation: mkInfo edge cannot target ncRouter ({dst})"
        meta = edge.get("meta") or {}
        if isinstance(meta, dict) and (meta.get("maxIterations") or meta.get("loopBack")):
            has_loop_guard = True
        adj[src].append(dst)

    for node in nodes:
        if node.get("maxIterations"):
            has_loop_guard = True

    # Detect unbounded cycles when no loop guard exists
    state: dict[str, int] = {}

    def _has_cycle(u: str) -> bool:
        state[u] = 1
        for v in adj.get(u, []):
            if state.get(v, 0) == 1:
                return True
            if state.get(v, 0) == 0 and _has_cycle(v):
                return True
        state[u] = 2
        return False

    for nid in sorted(node_map):
        if state.get(nid, 0) == 0 and _has_cycle(nid):
            if not has_loop_guard:
                return "Unbounded cycle detected in graph without maxIterations guard"

    return None


def _resolve_jailed(cwd: Path, rel_or_abs: str) -> tuple[Path | None, str | None]:
    if not isinstance(rel_or_abs, str) or not rel_or_abs.strip():
        return None, "Empty path is not allowed"
    root = cwd.resolve()
    cand = Path(rel_or_abs)
    if cand.is_absolute():
        resolved = cand.resolve()
    else:
        resolved = (root / cand).resolve()
    try:
        resolved.relative_to(root)
    except ValueError:
        return None, f"Workspace jail violation: path escapes root ({rel_or_abs})"
    return resolved, None


def _tool_result(ok: bool, data: object = None, error: str = "") -> dict:
    return {"ok": ok, "data": data, "error": error}


def _strip_html(raw_html: str) -> str:
    cleaned = re.sub(r"(?is)<(script|style).*?>.*?</\1>", " ", raw_html)
    cleaned = re.sub(r"(?s)<[^>]+>", " ", cleaned)
    cleaned = html.unescape(cleaned)
    return re.sub(r"\s+", " ", cleaned).strip()


def _is_ssrf_blocked(url: str) -> str | None:
    if not isinstance(url, str) or not url.strip():
        return "Empty URL"
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https"):
        return f"Disallowed URL scheme: {parsed.scheme!r}"
    host = (parsed.hostname or "").lower()
    if not host:
        return "Missing hostname in URL"
    if host in ("localhost", "localhost.localdomain", "0.0.0.0"):
        return f"SSRF blocked loopback/local host: {host}"
    try:
        ip = ipaddress.ip_address(host)
        if ip.is_loopback or ip.is_private or ip.is_link_local or ip.is_reserved or ip.is_multicast:
            return f"SSRF blocked non-public IP: {host}"
    except ValueError:
        pass
    return None


def _run_tool(name: str, args: dict, cwd: Path, secrets: list[str]) -> dict:
    try:
        if name == "dev_file_read":
            p, err = _resolve_jailed(cwd, str(args.get("path", "")))
            if err or p is None:
                return _tool_result(False, error=err or "Invalid path")
            if not p.exists():
                return _tool_result(False, error=f"File not found: {p.name}")
            if p.is_dir():
                return _tool_result(False, error=f"Path is a directory: {p.name}")
            return _tool_result(True, data={"path": str(p.relative_to(cwd.resolve())), "content": _redact(p.read_text(encoding="utf-8", errors="replace"), secrets)})

        if name == "dev_file_write":
            p, err = _resolve_jailed(cwd, str(args.get("path", "")))
            if err or p is None:
                return _tool_result(False, error=err or "Invalid path")
            p.parent.mkdir(parents=True, exist_ok=True)
            content = str(args.get("content", ""))
            p.write_text(content, encoding="utf-8")
            return _tool_result(True, data={"path": str(p.relative_to(cwd.resolve())), "bytes": len(content.encode("utf-8"))})

        if name == "dev_file_list":
            rel = str(args.get("path", "."))
            p, err = _resolve_jailed(cwd, rel)
            if err or p is None:
                return _tool_result(False, error=err or "Invalid path")
            if not p.is_dir():
                return _tool_result(False, error=f"Not a directory: {rel}")
            root = cwd.resolve()
            files = sorted(
                str(f.relative_to(root))
                for f in p.rglob("*")
                if f.is_file() and ".git" not in f.parts
            )
            return _tool_result(True, data={"files": files})

        if name == "dev_text_search":
            pattern = str(args.get("query", ""))
            if not pattern:
                return _tool_result(False, error="Empty search query")
            rel = str(args.get("path", "."))
            p, err = _resolve_jailed(cwd, rel)
            if err or p is None:
                return _tool_result(False, error=err or "Invalid path")
            root = cwd.resolve()
            matches = []
            for f in sorted(p.rglob("*")):
                if not f.is_file() or ".git" in f.parts:
                    continue
                try:
                    lines = f.read_text(encoding="utf-8", errors="ignore").splitlines()
                except OSError:
                    continue
                for idx, line in enumerate(lines, start=1):
                    if pattern in line:
                        matches.append(
                            {
                                "file": str(f.relative_to(root)),
                                "line": idx,
                                "text": _redact(line, secrets),
                            }
                        )
            return _tool_result(True, data={"matches": matches})

        if name in ("dev_git_status", "dev_git_diff", "dev_git_log"):
            if not (cwd / ".git").exists():
                return _tool_result(False, error="Not a git repository")
            git_args = {
                "dev_git_status": ["git", "status", "--short", "-b"],
                "dev_git_diff": ["git", "diff"],
                "dev_git_log": ["git", "log", "-n", "5", "--oneline"],
            }[name]
            proc = subprocess.run(git_args, cwd=cwd, capture_output=True, text=True, timeout=10)
            if proc.returncode != 0:
                return _tool_result(False, error=proc.stderr.strip() or f"git failed ({proc.returncode})")
            return _tool_result(True, data={"output": proc.stdout.strip()})

        if name == "dev_shell":
            cmd_str = str(args.get("command", "")).strip()
            if not cmd_str:
                return _tool_result(False, error="Empty shell command")
            proc = subprocess.run(["sh", "-c", cmd_str], cwd=cwd, capture_output=True, text=True, timeout=10)
            return _tool_result(
                proc.returncode == 0,
                data={
                    "exitCode": proc.returncode,
                    "stdout": _redact(proc.stdout.strip(), secrets),
                    "stderr": _redact(proc.stderr.strip(), secrets),
                },
                error="" if proc.returncode == 0 else f"Command exited {proc.returncode}: {_redact(proc.stderr.strip(), secrets)}",
            )

        if name == "web_search":
            query = str(args.get("query", "")).strip()
            limit = int(args.get("limit", 5))
            if not query:
                return _tool_result(False, error="Empty web_search query")
            if limit <= 0:
                return _tool_result(False, error="web_search limit must be > 0")
            fx_path = os.environ.get("NIMGRAPH_WEB_FIXTURES", "")
            if not fx_path or not Path(fx_path).is_file():
                return _tool_result(False, error="Offline web fixtures not configured")
            fx = json.loads(Path(fx_path).read_text(encoding="utf-8"))
            q_low = query.lower()
            hits = []
            for item in fx.get("searchResults", []):
                blob = (
                    item.get("title", "")
                    + " "
                    + item.get("snippet", "")
                    + " "
                    + " ".join(item.get("keywords", []))
                ).lower()
                if q_low in blob:
                    hits.append(
                        {
                            "title": item["title"],
                            "url": item["url"],
                            "snippet": item["snippet"],
                        }
                    )
            return _tool_result(True, data={"results": hits[:limit]})

        if name == "web_fetch":
            url = str(args.get("url", "")).strip()
            ssrf_err = _is_ssrf_blocked(url)
            if ssrf_err:
                return _tool_result(False, error=ssrf_err)
            fx_path = os.environ.get("NIMGRAPH_WEB_FIXTURES", "")
            if not fx_path or not Path(fx_path).is_file():
                return _tool_result(False, error="Offline network disabled and no web fixtures found")
            fx = json.loads(Path(fx_path).read_text(encoding="utf-8"))
            page = fx.get("pages", {}).get(url)
            if page is None:
                return _tool_result(False, error=f"URL not found in offline fixture cache: {url}")
            status = int(page.get("status", 200))
            if status >= 400:
                return _tool_result(False, error=f"HTTP error status {status} for {url}")
            text = _strip_html(str(page.get("body", "")))
            return _tool_result(True, data={"url": url, "status": status, "text": text})

        if name == "doc_index":
            rel = str(args.get("path", "."))
            p, err = _resolve_jailed(cwd, rel)
            if err or p is None:
                return _tool_result(False, error=err or "Invalid path")
            root = cwd.resolve()
            entries = []
            for f in sorted(p.rglob("*")):
                if not f.is_file() or ".git" in f.parts:
                    continue
                if f.suffix == ".md":
                    headings = [
                        ln.strip()
                        for ln in f.read_text(encoding="utf-8", errors="ignore").splitlines()
                        if ln.lstrip().startswith("#")
                    ]
                    entries.append({"file": str(f.relative_to(root)), "kind": "markdown", "headings": headings})
                elif f.suffix == ".nim":
                    procs = re.findall(r"proc\s+([A-Za-z0-9_]+\*)", f.read_text(encoding="utf-8", errors="ignore"))
                    entries.append({"file": str(f.relative_to(root)), "kind": "nim", "symbols": procs})
            return _tool_result(True, data={"entries": entries})

        if name == "doc_search":
            query = str(args.get("query", ""))
            if not query:
                return _tool_result(False, error="Empty doc_search query")
            rel = str(args.get("path", "."))
            p, err = _resolve_jailed(cwd, rel)
            if err or p is None:
                return _tool_result(False, error=err or "Invalid path")
            root = cwd.resolve()
            hits = []
            for f in sorted(p.rglob("*")):
                if not f.is_file() or f.suffix not in (".md", ".nim"):
                    continue
                for idx, ln in enumerate(f.read_text(encoding="utf-8", errors="ignore").splitlines(), start=1):
                    if query.lower() in ln.lower():
                        hits.append({"file": str(f.relative_to(root)), "line": idx, "excerpt": ln.strip()})
            return _tool_result(True, data={"hits": hits})

        if name == "doc_extract":
            target = str(args.get("target", "")).strip()
            rel = str(args.get("path", "."))
            p, err = _resolve_jailed(cwd, rel)
            if err or p is None:
                return _tool_result(False, error=err or "Invalid path")
            if not target:
                return _tool_result(False, error="Empty doc_extract target")
            files = [p] if p.is_file() else sorted(f for f in p.rglob("*.md") if f.is_file())
            for f in files:
                lines = f.read_text(encoding="utf-8", errors="ignore").splitlines()
                if target.startswith("#"):
                    capturing = False
                    buf: list[str] = []
                    level = len(target) - len(target.lstrip("#"))
                    for ln in lines:
                        if ln.strip() == target:
                            capturing = True
                            buf.append(ln)
                            continue
                        if capturing:
                            stripped = ln.lstrip()
                            if stripped.startswith("#"):
                                h_lvl = len(stripped) - len(stripped.lstrip("#"))
                                if h_lvl <= level:
                                    break
                            buf.append(ln)
                    if buf:
                        return _tool_result(True, data={"target": target, "content": "\n".join(buf)})
                else:
                    matched = [ln for ln in lines if target in ln]
                    if matched:
                        return _tool_result(True, data={"target": target, "content": "\n".join(matched)})
            return _tool_result(False, error=f"Section or clause not found: {target}")

        if name == "doc_check":
            rel = str(args.get("path", "."))
            p, err = _resolve_jailed(cwd, rel)
            if err or p is None:
                return _tool_result(False, error=err or "Invalid path")
            root = cwd.resolve()
            issues: list[dict] = []
            files = [p] if p.is_file() else sorted(p.rglob("*"))
            for f in files:
                if not f.is_file() or ".git" in f.parts:
                    continue
                if f.suffix == ".md":
                    text = f.read_text(encoding="utf-8", errors="ignore")
                    for m in re.finditer(r"\[[^\]]+\]\(([^)]+)\)", text):
                        link = m.group(1).strip()
                        if link.startswith(("http://", "https://", "#")):
                            continue
                        link_path = (f.parent / link).resolve()
                        if not link_path.exists():
                            issues.append(
                                {
                                    "file": str(f.relative_to(root)),
                                    "issue": f"broken_link: {link}",
                                }
                            )
                elif f.suffix == ".nim":
                    lines = f.read_text(encoding="utf-8", errors="ignore").splitlines()
                    for idx, ln in enumerate(lines):
                        if re.match(r"^\s*proc\s+[A-Za-z0-9_]+\*", ln):
                            nxt = lines[idx + 1].strip() if idx + 1 < len(lines) else ""
                            if not nxt.startswith("##"):
                                issues.append(
                                    {
                                        "file": str(f.relative_to(root)),
                                        "issue": f"missing_doc_comment on line {idx + 1}",
                                    }
                                )
            return _tool_result(True, data={"passed": len(issues) == 0, "issues": issues})

        if name in ("sql_schema", "sql_query", "sql_check"):
            db_arg = str(args.get("db", ":memory:")).strip()
            if db_arg != ":memory:":
                db_path, err = _resolve_jailed(cwd, db_arg)
                if err or db_path is None:
                    return _tool_result(False, error=err or "Invalid DB path")
                if not db_path.exists():
                    return _tool_result(False, error=f"SQLite DB not found: {db_arg}")
                conn_target = str(db_path)
            else:
                conn_target = ":memory:"

            conn = sqlite3.connect(conn_target)
            try:
                cur = conn.cursor()
                if name == "sql_schema":
                    cur.execute(
                        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name;"
                    )
                    tables = []
                    for (tname,) in cur.fetchall():
                        cur.execute(f'PRAGMA table_info("{tname}");')
                        cols = [{"name": r[1], "type": r[2]} for r in cur.fetchall()]
                        tables.append({"table": tname, "columns": cols})
                    return _tool_result(True, data={"tables": tables})

                if name == "sql_query":
                    sql = str(args.get("sql", "")).strip()
                    if not sql:
                        return _tool_result(False, error="Empty SQL query")
                    stripped = sql.rstrip(";").strip()
                    if ";" in stripped:
                        return _tool_result(False, error="Multi-statement SQL rejected by read-only guard")
                    if SQL_FORBIDDEN_KW.search(stripped):
                        return _tool_result(False, error="Write/DDL SQL rejected by read-only guard")
                    upper = stripped.upper()
                    if not (upper.startswith("SELECT") or upper.startswith("WITH") or upper.startswith("PRAGMA")):
                        return _tool_result(False, error="Only SELECT/WITH/PRAGMA read-only queries allowed")
                    cur.execute(stripped)
                    cols = [d[0] for d in cur.description] if cur.description else []
                    rows = [list(r) for r in cur.fetchall()]
                    return _tool_result(True, data={"columns": cols, "rows": rows})

                if name == "sql_check":
                    cur.execute("PRAGMA integrity_check;")
                    ic = [r[0] for r in cur.fetchall()]
                    if ic != ["ok"]:
                        return _tool_result(False, error=f"PRAGMA integrity_check failed: {ic}")
                    assertions = args.get("assertions", [])
                    failures = []
                    for idx, q in enumerate(assertions):
                        cur.execute(str(q))
                        row = cur.fetchone()
                        passed = bool(row and row[0])
                        if not passed:
                            failures.append({"index": idx, "query": str(q), "result": row[0] if row else None})
                    if failures:
                        return _tool_result(False, data={"integrity": "ok", "failures": failures}, error=f"SQL invariant assertion failed: {failures}")
                    return _tool_result(True, data={"integrity": "ok", "assertionsPassed": len(assertions)})
            except sqlite3.DatabaseError as exc:
                return _tool_result(False, error=f"SQLite error: {exc}")
            finally:
                conn.close()

        return _tool_result(False, error=f"Unknown tool: {name}")
    except Exception as exc:  # fail closed without crashing
        return _tool_result(False, error=f"Tool boundary error: {exc}")


def _render_events(
    events: list[dict],
    layout: str,
    width: int,
    no_color: bool,
    roles: dict[str, dict],
) -> str:
    utterances = [ev for ev in events if ev.get("kind") in ("utterance", "tool", "error")]
    if not utterances:
        return ""

    interlocutors: list[str] = []
    for ev in utterances:
        iid = str(ev.get("interlocutorId") or ev.get("nodeId") or "system")
        if iid not in interlocutors:
            interlocutors.append(iid)

    color_map: dict[str, str] = {}
    for idx, iid in enumerate(interlocutors):
        color_map[iid] = COLOR_PALETTE[idx % len(COLOR_PALETTE)]

    def _colorize(iid: str, text: str) -> str:
        if no_color:
            return text
        return f"{color_map[iid]}{text}{ANSI_RESET}"

    use_juxtaposed = layout == "juxtaposed" and len(interlocutors) >= 2 and width >= 40
    lines_out: list[str] = []

    if use_juxtaposed:
        n = len(interlocutors)
        sep = " | "
        avail = max(n, width - (n - 1) * len(sep))
        base_w = avail // n
        rem = avail % n
        col_widths = [base_w + (1 if i < rem else 0) for i in range(n)]

        header_cells = [
            _colorize(iid, _pad_to_width(iid[: col_widths[i]], col_widths[i]))
            for i, iid in enumerate(interlocutors)
        ]
        lines_out.append(sep.join(header_cells))
        lines_out.append("-+-".join("-" * w for w in col_widths))

        # Group utterances into synchronized rows per turn/round while keeping sequential events per column
        col_queues: dict[str, list[str]] = {iid: [] for iid in interlocutors}
        for ev in utterances:
            iid = str(ev.get("interlocutorId") or ev.get("nodeId") or "system")
            col_queues[iid].append(str(ev.get("text", "")))

        max_turns = max(len(q) for q in col_queues.values())
        for turn_idx in range(max_turns):
            wrapped_cols: list[list[str]] = []
            for i, iid in enumerate(interlocutors):
                txt = col_queues[iid][turn_idx] if turn_idx < len(col_queues[iid]) else ""
                wrapped_cols.append(_wrap_line(txt, col_widths[i]))
            row_height = max(len(c) for c in wrapped_cols)
            for r in range(row_height):
                cells = []
                for i, iid in enumerate(interlocutors):
                    raw_cell = wrapped_cols[i][r] if r < len(wrapped_cols[i]) else ""
                    cells.append(_colorize(iid, _pad_to_width(raw_cell, col_widths[i])))
                lines_out.append(sep.join(cells))
    else:
        for ev in utterances:
            iid = str(ev.get("interlocutorId") or ev.get("nodeId") or "system")
            raw_prefix = f"[{iid}]"
            colored_prefix = _colorize(iid, raw_prefix)
            line_text = f"{raw_prefix} {ev.get('text', '')}"
            for idx, wline in enumerate(_wrap_line(line_text, width)):
                if idx == 0:
                    if wline.startswith(raw_prefix):
                        lines_out.append(colored_prefix + wline[len(raw_prefix):])
                    else:
                        lines_out.append(_colorize(iid, wline))
                else:
                    lines_out.append(wline)

    return "\n".join(lines_out)


def _subst_template(tmpl: str, prompt: str, slots: dict) -> str:
    res = tmpl.replace("{{prompt}}", prompt)

    def _repl(m: re.Match[str]) -> str:
        key = m.group(1)
        val = slots.get(key, "")
        if isinstance(val, (dict, list)):
            return json.dumps(val, sort_keys=True)
        return str(val)

    return re.sub(r"\{\{slot:([^}]+)\}\}", _repl, res)


def _subst_args(obj: object, prompt: str, slots: dict) -> object:
    if isinstance(obj, str):
        return _subst_template(obj, prompt, slots)
    if isinstance(obj, list):
        return [_subst_args(x, prompt, slots) for x in obj]
    if isinstance(obj, dict):
        return {k: _subst_args(v, prompt, slots) for k, v in obj.items()}
    return obj


def _execute_graph(
    graph: dict,
    roles: dict[str, dict],
    mode: str,
    prompt: str,
    max_budget_eur: float | None,
    concurrency: int,
    cwd: Path,
    secrets: list[str],
) -> tuple[dict, str | None]:
    nodes = {n["id"]: n for n in graph["nodes"]}
    edges = graph["edges"]
    slots: dict = dict(graph.get("slots") or {})
    max_steps = int(graph.get("maxSteps") or 64)

    out_edges: dict[str, list[dict]] = {nid: [] for nid in nodes}
    in_non_err: dict[str, list[dict]] = {nid: [] for nid in nodes}
    for e in edges:
        out_edges[e["from"]].append(e)
        if e["kind"] != "mkError":
            in_non_err[e["to"]].append(e)

    events: list[dict] = []
    deltas: list[dict] = []
    completed: list[str] = []
    seq = 0
    step = 0
    state_ver = 0
    input_tokens = 0
    output_tokens = 0
    request_count = 0
    spent_eur = 0.0

    start_nodes = sorted(nid for nid, n in nodes.items() if n["category"] == "ncStart")
    ready: set[str] = set(start_nodes)
    barrier_arrivals: dict[str, set[str]] = {}
    iter_counts: dict[str, int] = {}
    visited_end = False

    def _emit_event(nid: str, iid: str, kind: str, text: str) -> None:
        nonlocal seq
        seq += 1
        events.append(
            {
                "seq": seq,
                "timestampMs": 1700000000000 + seq,
                "nodeId": nid,
                "interlocutorId": iid,
                "kind": kind,
                "text": _redact(text, secrets),
                "meta": {},
            }
        )

    def _apply_delta(nid: str, slot_name: str, value: object) -> None:
        nonlocal state_ver
        state_ver += 1
        clean_val = _redact_obj(value, secrets)
        slots[slot_name] = clean_val
        deltas.append(
            {
                "step": step,
                "nodeId": nid,
                "slot": slot_name,
                "value": clean_val,
            }
        )

    def _make_trace(status: str) -> dict:
        return {
            "schemaVersion": SCHEMA_VERSION,
            "graphId": str(graph.get("id", "graph")),
            "mode": mode,
            "prompt": _redact(prompt, secrets),
            "usage": {
                "inputTokens": input_tokens,
                "outputTokens": output_tokens,
                "requestCount": request_count,
                "spentEur": round(spent_eur, 8),
            },
            "events": events,
            "deltas": deltas,
            "finalState": {
                "version": state_ver,
                "slots": slots,
            },
            "status": status,
        }

    while ready:
        step += 1
        if step > max_steps:
            _emit_event("runtime", "runtime", "error", f"Max steps ({max_steps}) exceeded")
            return _make_trace("error"), f"Max steps ({max_steps}) exceeded"

        # Deterministic NodeId-sorted barrier batch respecting concurrency
        wave = sorted(ready)[: max(1, concurrency)]
        for nid in wave:
            ready.remove(nid)

        next_ready: set[str] = set()
        pending_deltas: list[tuple[str, str, object]] = []
        wave_errors: list[str] = []

        for nid in wave:
            node = nodes[nid]
            cat = node["category"]
            if nid not in completed:
                completed.append(nid)

            if cat == "ncStart":
                for e in out_edges[nid]:
                    if e["kind"] != "mkError":
                        next_ready.add(e["to"])
                continue

            if cat == "ncEnd":
                visited_end = True
                continue

            if cat == "ncMerge":
                out_slot = node.get("outputSlot") or f"{nid}_merged"
                merged_summary = json.dumps({k: slots[k] for k in sorted(slots)}, sort_keys=True)
                pending_deltas.append((nid, out_slot, merged_summary))
                for e in out_edges[nid]:
                    if e["kind"] != "mkError":
                        next_ready.add(e["to"])
                continue

            if cat == "ncRouter":
                matched_target = None
                for route in node.get("routes") or []:
                    s_name = route.get("whenSlot")
                    if slots.get(s_name) == route.get("equals"):
                        matched_target = route.get("target")
                        break
                if matched_target is None:
                    matched_target = node.get("defaultTarget")
                if not matched_target:
                    err_edges = [e for e in out_edges[nid] if e["kind"] == "mkError"]
                    _emit_event(nid, "router", "error", f"Router {nid} matched no route")
                    if err_edges:
                        for ee in err_edges:
                            next_ready.add(ee["to"])
                        continue
                    wave_errors.append(f"Router {nid} matched no route (fail-closed D6)")
                    continue
                next_ready.add(matched_target)
                continue

            if cat == "ncLlm":
                if mode == "gemini":
                    keys_path = cwd / ".keys"
                    if not keys_path.is_file():
                        _emit_event(nid, str(node.get("interlocutorId") or nid), "error", "Missing .keys for gemini mode")
                        wave_errors.append("Missing .keys file for gemini mode (fail-closed)")
                        continue
                    _emit_event(nid, str(node.get("interlocutorId") or nid), "error", "Live network calls disabled in offline E2E")
                    wave_errors.append("Gemini live HTTP call blocked in offline E2E")
                    continue

                role_id = node.get("roleId") or ""
                role_obj = roles.get(role_id, {})
                iid = str(node.get("interlocutorId") or role_obj.get("interlocutorId") or role_id or nid)
                role_label = role_obj.get("name") or role_id or iid
                tmpl = str(node.get("promptTemplate") or "{{prompt}}")
                rendered_prompt = _subst_template(tmpl, prompt, slots)

                est_in = max(8, len(rendered_prompt.split()) + 8)
                est_out = 16
                est_cost = (est_in + est_out) * 0.000001
                if max_budget_eur is not None and (spent_eur + est_cost > max_budget_eur or max_budget_eur == 0.0):
                    err_msg = f"Budget limit {max_budget_eur} EUR exceeded at node {nid}"
                    _emit_event(nid, iid, "error", err_msg)
                    err_edges = [e for e in out_edges[nid] if e["kind"] == "mkError"]
                    if err_edges:
                        for ee in err_edges:
                            next_ready.add(ee["to"])
                        continue
                    wave_errors.append(err_msg)
                    continue

                input_tokens += est_in
                output_tokens += est_out
                request_count += 1
                spent_eur += est_cost

                reply = f"[{role_label}] {rendered_prompt} -> deterministic mock response"
                _emit_event(nid, iid, "utterance", reply)
                out_slot = node.get("outputSlot") or f"{nid}_out"
                pending_deltas.append((nid, out_slot, reply))

                # Handle bounded loops vs forward edges
                iter_counts[nid] = iter_counts.get(nid, 0) + 1
                max_iter = node.get("maxIterations")
                loop_edges = [e for e in out_edges[nid] if (e.get("meta") or {}).get("loopBack")]
                fwd_edges = [e for e in out_edges[nid] if e["kind"] != "mkError" and not (e.get("meta") or {}).get("loopBack")]
                if max_iter and loop_edges and iter_counts[nid] < int(max_iter):
                    for le in loop_edges:
                        next_ready.add(le["to"])
                else:
                    for fe in fwd_edges:
                        next_ready.add(fe["to"])
                continue

            if cat == "ncTool":
                tname = str(node.get("toolName", ""))
                targs = _subst_args(node.get("toolArgs") or {}, prompt, slots)
                assert isinstance(targs, dict)
                tres = _run_tool(tname, targs, cwd=cwd, secrets=secrets)
                out_slot = node.get("outputSlot") or f"{nid}_out"
                pending_deltas.append((nid, out_slot, tres))

                if not tres.get("ok"):
                    err_msg = f"Tool {tname} failed: {tres.get('error', '')}"
                    _emit_event(nid, "tool", "error", err_msg)
                    err_edges = [e for e in out_edges[nid] if e["kind"] == "mkError"]
                    if err_edges:
                        for ee in err_edges:
                            next_ready.add(ee["to"])
                        continue
                    wave_errors.append(err_msg)
                    continue

                _emit_event(nid, "tool", "tool", f"{tname}: {json.dumps(tres.get('data'), sort_keys=True)}")
                for e in out_edges[nid]:
                    if e["kind"] != "mkError":
                        next_ready.add(e["to"])
                continue

        # Commit deltas deterministically in sorted NodeId order at step barrier (D2)
        for nid, s_name, s_val in sorted(pending_deltas, key=lambda item: item[0]):
            _apply_delta(nid, s_name, s_val)

        if wave_errors:
            return _make_trace("error"), "; ".join(wave_errors)

        # Evaluate csBarrier arrival gating
        for target_id in sorted(next_ready):
            barrier_ins = [e["from"] for e in in_non_err.get(target_id, []) if e["semantics"] == "csBarrier"]
            if barrier_ins:
                arr = barrier_arrivals.setdefault(target_id, set())
                for src in wave:
                    if src in barrier_ins:
                        arr.add(src)
                if all(src in arr for src in barrier_ins):
                    ready.add(target_id)
            else:
                ready.add(target_id)

    if not visited_end and events and events[-1]["kind"] == "error":
        return _make_trace("error"), events[-1]["text"]

    return _make_trace("ok"), None


def _cmd_help(subcmd: str | None = None) -> int:
    if subcmd == "run":
        print("Usage: orch run <graph.json> [--roles <dir>] [--mode mock|replay|gemini] [--layout juxtaposed|stream] [--width <N>] [--no-color] [--max-budget-eur <F>] [--trace <out.json>] [--checkpoint <out.json>] [--prompt <text>] [--concurrency <N>]")
        return 0
    if subcmd == "replay":
        print("Usage: orch replay <trace.json> [--layout juxtaposed|stream] [--width <N>] [--no-color]")
        return 0
    if subcmd == "demo":
        print("Usage: orch demo [--motif panel|debate|devteam] [--mode mock|gemini] [--layout juxtaposed|stream] [--width <N>] [--no-color] [--prompt <text>]")
        return 0
    print(
        "nimgraph / orch declarative CLI\n"
        "Commands:\n"
        "  run       Execute a GraphDef JSON\n"
        "  replay    Replay a persisted TraceFile JSON\n"
        "  validate  Validate GraphDef and optional RoleSpec directory\n"
        "  inspect   Inspect GraphDef, TraceFile, or Checkpoint JSON\n"
        "  nodes     List closed NodeCategory values and 17 canonical tools\n"
        "  motifs    List the 8 built-in composable motifs\n"
        "  demo      Run built-in multi-interlocutor / tool showcase\n"
        "  help      Display help\n"
    )
    return 0


def _parse_flags(args: list[str], spec: dict[str, str]) -> tuple[dict[str, object], list[str], str | None]:
    opts: dict[str, object] = {}
    pos: list[str] = []
    i = 0
    while i < len(args):
        tok = args[i]
        if tok in ("--help", "-h"):
            opts["help"] = True
            i += 1
            continue
        if tok.startswith("--"):
            if tok not in spec:
                return {}, [], f"Unknown flag: {tok}"
            ftype = spec[tok]
            if ftype == "bool":
                opts[tok] = True
                i += 1
            else:
                if i + 1 >= len(args):
                    return {}, [], f"Flag {tok} requires a value"
                val_str = args[i + 1]
                if ftype == "int":
                    try:
                        val_int = int(val_str)
                    except ValueError:
                        return {}, [], f"Invalid integer for {tok}: {val_str!r}"
                    if val_int <= 0:
                        return {}, [], f"{tok} must be > 0, got {val_int}"
                    opts[tok] = val_int
                elif ftype == "float":
                    try:
                        val_flt = float(val_str)
                    except ValueError:
                        return {}, [], f"Invalid float for {tok}: {val_str!r}"
                    if val_flt < 0.0:
                        return {}, [], f"{tok} must be >= 0.0, got {val_flt}"
                    opts[tok] = val_flt
                else:
                    opts[tok] = val_str
                i += 2
        elif tok.startswith("-") and tok != "-":
            return {}, [], f"Unknown flag: {tok}"
        else:
            pos.append(tok)
            i += 1
    return opts, pos, None


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    cwd = Path.cwd()
    secrets = _load_workspace_secrets(cwd)

    if not args or args[0] in ("--help", "-h"):
        return _cmd_help()
    if args[0] == "help":
        if len(args) > 2:
            _eprint("Usage error: too many arguments for help")
            return 2
        return _cmd_help(args[1] if len(args) == 2 else None)

    sub = args[0]
    rest = args[1:]

    if sub == "nodes":
        opts, pos, err = _parse_flags(rest, {})
        if err:
            _eprint(err)
            return 2
        if opts.get("help"):
            print("Usage: orch nodes")
            return 0
        if pos:
            _eprint(f"Unexpected positional arguments for nodes: {pos}")
            return 2
        print("NodeCategories: " + ", ".join(CLOSED_NODE_CATEGORIES))
        print("Tools (" + str(len(CANONICAL_TOOLS)) + "): " + ", ".join(CANONICAL_TOOLS))
        return 0

    if sub == "motifs":
        opts, pos, err = _parse_flags(rest, {})
        if err:
            _eprint(err)
            return 2
        if opts.get("help"):
            print("Usage: orch motifs")
            return 0
        if pos:
            _eprint(f"Unexpected positional arguments for motifs: {pos}")
            return 2
        print("Motifs (" + str(len(CANONICAL_MOTIFS)) + "): " + ", ".join(CANONICAL_MOTIFS))
        return 0

    if sub == "validate":
        opts, pos, err = _parse_flags(rest, {"--roles": "str"})
        if err:
            _eprint(err)
            return 2
        if opts.get("help"):
            print("Usage: orch validate <graph.json> [--roles <dir>]")
            return 0
        if len(pos) != 1:
            _eprint("Usage error: validate requires exactly 1 <graph.json> path")
            return 2
        graph, gerr = _load_json_strict(Path(pos[0]), "GraphDef")
        if gerr or graph is None:
            _eprint(gerr or "Invalid graph")
            return 1
        roles_dir = Path(str(opts["--roles"])) if "--roles" in opts else None
        roles, rerr = _load_roles_dir(roles_dir)
        if rerr:
            _eprint(rerr)
            return 1
        verr = _validate_graph(graph, roles, roles_provided="--roles" in opts)
        if verr:
            _eprint(verr)
            return 1
        print(
            f"VALID schemaVersion={graph['schemaVersion']} id={graph.get('id')} "
            f"nodes={len(graph['nodes'])} edges={len(graph['edges'])}"
        )
        return 0

    if sub == "inspect":
        opts, pos, err = _parse_flags(rest, {})
        if err:
            _eprint(err)
            return 2
        if opts.get("help"):
            print("Usage: orch inspect <artifact.json>")
            return 0
        if len(pos) != 1:
            _eprint("Usage error: inspect requires exactly 1 <artifact.json> path")
            return 2
        art, aerr = _load_json_strict(Path(pos[0]), "Artifact")
        if aerr or art is None:
            _eprint(aerr or "Invalid artifact")
            return 1
        if "nodes" in art and "edges" in art:
            kind = "GraphDef"
            summary = f"nodes={len(art['nodes'])} edges={len(art['edges'])}"
        elif "events" in art and "finalState" in art:
            kind = "TraceFile"
            summary = f"events={len(art['events'])} status={art.get('status')}"
        elif "completedNodes" in art and "state" in art:
            kind = "Checkpoint"
            summary = f"step={art.get('step')} completedNodes={len(art['completedNodes'])} status={art.get('status')}"
        else:
            _eprint("Unknown persisted artifact structure")
            return 1
        print(f"Artifact: {kind} schemaVersion={art['schemaVersion']} {summary}")
        return 0

    if sub == "replay":
        opts, pos, err = _parse_flags(
            rest,
            {"--layout": "str", "--width": "int", "--no-color": "bool"},
        )
        if err:
            _eprint(err)
            return 2
        if opts.get("help"):
            return _cmd_help("replay")
        if len(pos) != 1:
            _eprint("Usage error: replay requires exactly 1 <trace.json> path")
            return 2
        layout = str(opts.get("--layout", "juxtaposed"))
        if layout not in ("juxtaposed", "stream"):
            _eprint(f"Invalid --layout {layout!r}; expected juxtaposed or stream")
            return 2
        width = int(opts.get("--width", 100))
        no_color = bool(opts.get("--no-color", False))
        trace, terr = _load_json_strict(Path(pos[0]), "TraceFile")
        if terr or trace is None:
            _eprint(terr or "Invalid trace")
            return 1
        out = _render_events(trace.get("events", []), layout=layout, width=width, no_color=no_color, roles={})
        if out:
            print(_redact(out, secrets))
        return 0

    if sub in ("run", "demo"):
        if sub == "run":
            flag_spec = {
                "--roles": "str",
                "--mode": "str",
                "--layout": "str",
                "--width": "int",
                "--no-color": "bool",
                "--max-budget-eur": "float",
                "--trace": "str",
                "--checkpoint": "str",
                "--prompt": "str",
                "--concurrency": "int",
            }
        else:
            flag_spec = {
                "--motif": "str",
                "--mode": "str",
                "--layout": "str",
                "--width": "int",
                "--no-color": "bool",
                "--max-budget-eur": "float",
                "--trace": "str",
                "--checkpoint": "str",
                "--prompt": "str",
                "--concurrency": "int",
            }

        opts, pos, err = _parse_flags(rest, flag_spec)
        if err:
            _eprint(err)
            return 2
        if opts.get("help"):
            return _cmd_help(sub)

        mode = str(opts.get("--mode", "mock"))
        if sub == "run" and mode not in ("mock", "replay", "gemini"):
            _eprint(f"Invalid --mode {mode!r}; expected mock, replay, or gemini")
            return 2
        if sub == "demo" and mode not in ("mock", "gemini"):
            _eprint(f"Invalid --mode {mode!r}; expected mock or gemini")
            return 2

        layout = str(opts.get("--layout", "juxtaposed"))
        if layout not in ("juxtaposed", "stream"):
            _eprint(f"Invalid --layout {layout!r}; expected juxtaposed or stream")
            return 2

        width = int(opts.get("--width", 100))
        no_color = bool(opts.get("--no-color", False))
        prompt = str(opts.get("--prompt", "Evaluate nimgraph workflow"))
        concurrency = int(opts.get("--concurrency", 2))
        max_budget = float(opts["--max-budget-eur"]) if "--max-budget-eur" in opts else None

        if sub == "run":
            if len(pos) != 1:
                _eprint("Usage error: run requires exactly 1 <graph.json> path")
                return 2
            graph, gerr = _load_json_strict(Path(pos[0]), "GraphDef")
            if gerr or graph is None:
                _eprint(gerr or "Invalid graph")
                return 1
            roles_dir = Path(str(opts["--roles"])) if "--roles" in opts else None
            roles, rerr = _load_roles_dir(roles_dir)
            if rerr:
                _eprint(rerr)
                return 1
            verr = _validate_graph(graph, roles, roles_provided="--roles" in opts)
            if verr:
                _eprint(verr)
                return 1
        else:
            if pos:
                _eprint(f"Unexpected positional arguments for demo: {pos}")
                return 2
            motif_choice = str(opts.get("--motif", "panel"))
            if motif_choice not in ("panel", "debate", "devteam"):
                _eprint(f"Invalid --motif {motif_choice!r}; expected panel, debate, or devteam")
                return 2
            fixtures_base = Path(__file__).resolve().parent / "fixtures"
            roles, _ = _load_roles_dir(fixtures_base / "roles")
            if motif_choice == "panel":
                graph = json.loads((fixtures_base / "graphs" / "motif_concurrent_panel.json").read_text(encoding="utf-8"))
            elif motif_choice == "debate":
                graph = json.loads((fixtures_base / "graphs" / "motif_debate.json").read_text(encoding="utf-8"))
            else:
                graph = {
                    "schemaVersion": SCHEMA_VERSION,
                    "id": "demo_devteam",
                    "name": "DevTeam Showcase",
                    "motif": "supervisor",
                    "maxSteps": 16,
                    "slots": {},
                    "nodes": [
                        {"id": "start", "category": "ncStart", "meta": {}},
                        {"id": "dev_plan", "category": "ncLlm", "roleId": "developer", "interlocutorId": "developer", "promptTemplate": "Plan devteam task: {{prompt}}", "outputSlot": "plan", "meta": {}},
                        {"id": "rev_check", "category": "ncLlm", "roleId": "reviewer", "interlocutorId": "reviewer", "promptTemplate": "Audit devteam plan: {{slot:plan}}", "outputSlot": "audit", "meta": {}},
                        {"id": "end", "category": "ncEnd", "meta": {}},
                    ],
                    "edges": [
                        {"id": "e1", "from": "start", "to": "dev_plan", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
                        {"id": "e2", "from": "dev_plan", "to": "rev_check", "kind": "mkData", "semantics": "csDirect", "meta": {}},
                        {"id": "e3", "from": "rev_check", "to": "end", "kind": "mkControl", "semantics": "csDirect", "meta": {}},
                    ],
                    "meta": {},
                }

        trace_obj, run_err = _execute_graph(
            graph=graph,
            roles=roles,
            mode=mode,
            prompt=prompt,
            max_budget_eur=max_budget,
            concurrency=concurrency,
            cwd=cwd,
            secrets=secrets,
        )

        if "--trace" in opts:
            tpath = Path(str(opts["--trace"]))
            try:
                tpath.write_text(json.dumps(trace_obj, indent=2, sort_keys=True), encoding="utf-8")
            except OSError as exc:
                _eprint(f"Failed writing trace to {tpath}: {exc}", secrets)
                return 1

        if "--checkpoint" in opts:
            cpath = Path(str(opts["--checkpoint"]))
            ckpt = {
                "schemaVersion": SCHEMA_VERSION,
                "graphId": trace_obj["graphId"],
                "step": len(trace_obj["deltas"]),
                "completedNodes": sorted({ev["nodeId"] for ev in trace_obj["events"]}),
                "state": trace_obj["finalState"],
                "status": "completed" if run_err is None else "failed",
            }
            try:
                cpath.write_text(json.dumps(ckpt, indent=2, sort_keys=True), encoding="utf-8")
            except OSError as exc:
                _eprint(f"Failed writing checkpoint to {cpath}: {exc}", secrets)
                return 1

        rendered = _render_events(trace_obj["events"], layout=layout, width=width, no_color=no_color, roles=roles)
        if rendered:
            print(_redact(rendered, secrets))

        if run_err:
            _eprint(run_err, secrets)
            return 1
        return 0

    _eprint(f"Unknown subcommand: {sub}")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
