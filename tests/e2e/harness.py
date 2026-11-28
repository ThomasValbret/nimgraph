"""Opaque-box E2E test harness for nimgraph (pure Python 3 stdlib)."""

from __future__ import annotations

import contextlib
from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import selectors
import shutil
import sqlite3
import struct
import subprocess
import tempfile
import termios
import time
import unicodedata
from typing import Callable, Iterable


E2E_DIR = Path(__file__).resolve().parent
REPO_ROOT = E2E_DIR.parent.parent
FIXTURES_DIR = E2E_DIR / "fixtures"
ROLES_DIR = FIXTURES_DIR / "roles"
GRAPHS_DIR = FIXTURES_DIR / "graphs"
TRACES_DIR = FIXTURES_DIR / "traces"
WEB_FIXTURES_PATH = FIXTURES_DIR / "web" / "mock_web_fixtures.json"
STUB_PATH = E2E_DIR / "stub_orch.py"

ANSI_SGR_RE = re.compile(r"\x1b\[([0-9;]*)m")
ANY_ANSI_RE = re.compile(
    r"\x1b\[[0-9;?]*[A-Za-z]"
    r"|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"
    r"|\x1b[()][A-Za-z0-9]"
)

SENSITIVE_ENV_VARS = (
    "GEMINI_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "NIMGRAPH_API_KEY",
    "NIMGRAPH_KEYS",
    "GOOGLE_API_KEY",
    "API_KEY",
)


@dataclass(frozen=True)
class TargetConfig:
    primary_cmd: tuple[str, ...]
    secondary_cmd: tuple[str, ...] | None
    is_self_test: bool


@dataclass
class CliResult:
    returncode: int
    stdout: str
    stderr: str
    stdout_bytes: bytes
    cmd: list[str]
    timed_out: bool = False


@dataclass(frozen=True)
class TestCase:
    test_id: str
    tier: int
    area: str
    name: str
    fn: Callable[[TargetConfig], None]


def sanitized_env(
    extra: dict[str, str | None] | None = None,
    term: str = "xterm-256color",
    include_web_fixtures: bool = True,
) -> dict[str, str]:
    env = dict(os.environ)
    for key in SENSITIVE_ENV_VARS:
        env.pop(key, None)
    env.pop("NO_COLOR", None)
    env["TERM"] = term
    env["LC_ALL"] = env.get("LC_ALL", "C.UTF-8")
    env["LANG"] = env.get("LANG", "C.UTF-8")
    if include_web_fixtures and "NIMGRAPH_WEB_FIXTURES" not in env:
        env["NIMGRAPH_WEB_FIXTURES"] = str(WEB_FIXTURES_PATH)
    if extra:
        for k, v in extra.items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = v
    return env


def _set_pty_winsize(fd: int, cols: int = 120, rows: int = 40) -> None:
    try:
        winsize = struct.pack("HHHH", rows, cols, 0, 0)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, winsize)
    except OSError:
        pass


def run_cli(
    cmd_prefix: tuple[str, ...] | list[str],
    args: list[str],
    cwd: Path | str | None = None,
    env_overrides: dict[str, str | None] | None = None,
    use_pty: bool = False,
    term: str = "xterm-256color",
    pty_cols: int = 120,
    timeout: float = 20.0,
    include_web_fixtures: bool = True,
) -> CliResult:
    cmd = list(cmd_prefix) + list(args)
    env = sanitized_env(
        extra=env_overrides,
        term=term,
        include_web_fixtures=include_web_fixtures,
    )

    with contextlib.ExitStack() as stack:
        if cwd is None:
            cwd_str = stack.enter_context(make_temp_workspace())
        else:
            resolved_cwd = Path(cwd).resolve()
            if resolved_cwd in (REPO_ROOT.resolve(), (REPO_ROOT / "docs").resolve()):
                raise ValueError(
                    f"Refusing to run E2E subprocess in repo directory containing .keys: {resolved_cwd}"
                )
            cwd_str = str(cwd)

        if not use_pty:
            try:
                proc = subprocess.run(
                    cmd,
                    cwd=cwd_str,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    timeout=timeout,
                )
                return CliResult(
                    returncode=proc.returncode,
                    stdout=proc.stdout.decode("utf-8", errors="replace"),
                    stderr=proc.stderr.decode("utf-8", errors="replace"),
                    stdout_bytes=proc.stdout,
                    cmd=cmd,
                )
            except subprocess.TimeoutExpired as exc:
                out_b = exc.stdout or b""
                err_b = exc.stderr or b""
                return CliResult(
                    returncode=124,
                    stdout=out_b.decode("utf-8", errors="replace"),
                    stderr=err_b.decode("utf-8", errors="replace"),
                    stdout_bytes=out_b,
                    cmd=cmd,
                    timed_out=True,
                )

        master_fd, slave_fd = pty.openpty()
        _set_pty_winsize(slave_fd, cols=pty_cols, rows=40)
        # Disable ONLCR translation on PTY slave if possible, or normalize \r\n -> \n
        try:
            attrs = termios.tcgetattr(slave_fd)
            attrs[1] &= ~termios.ONLCR
            termios.tcsetattr(slave_fd, termios.TCSANOW, attrs)
        except termios.error:
            pass

        proc = subprocess.Popen(
            cmd,
            cwd=cwd_str,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=slave_fd,
            stderr=subprocess.PIPE,
            close_fds=True,
        )
        os.close(slave_fd)

        stdout_chunks: list[bytes] = []
        stderr_chunks: list[bytes] = []
        timed_out = False
        deadline = time.monotonic() + timeout
        sel = selectors.DefaultSelector()
        try:
            os.set_blocking(master_fd, False)
            sel.register(master_fd, selectors.EVENT_READ, data="stdout")
            stderr_fd: int | None = None
            if proc.stderr is not None:
                stderr_fd = proc.stderr.fileno()
                os.set_blocking(stderr_fd, False)
                sel.register(stderr_fd, selectors.EVENT_READ, data="stderr")

            while sel.get_map():
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    timed_out = True
                    break
                events = sel.select(timeout=remaining)
                if not events:
                    timed_out = True
                    break
                for key, _ in events:
                    fd = key.fd
                    kind = key.data
                    try:
                        data = os.read(fd, 4096)
                    except BlockingIOError:
                        continue
                    except OSError:
                        sel.unregister(fd)
                        continue
                    if not data:
                        sel.unregister(fd)
                        continue
                    if kind == "stdout":
                        stdout_chunks.append(data)
                    else:
                        stderr_chunks.append(data)

            if timed_out:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=0.2)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()
                returncode = 124
            else:
                rem = max(0.05, deadline - time.monotonic())
                try:
                    returncode = proc.wait(timeout=rem)
                except subprocess.TimeoutExpired:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
                    returncode = 124
                    timed_out = True
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            sel.close()
            try:
                os.close(master_fd)
            except OSError:
                pass
            if proc.stderr:
                proc.stderr.close()

        raw_stdout = b"".join(stdout_chunks).replace(b"\r\n", b"\n")
        stderr_bytes = b"".join(stderr_chunks)
        return CliResult(
            returncode=returncode,
            stdout=raw_stdout.decode("utf-8", errors="replace"),
            stderr=stderr_bytes.decode("utf-8", errors="replace"),
            stdout_bytes=raw_stdout,
            cmd=cmd,
            timed_out=timed_out,
        )


def _parse_sgr_color_tokens(params: str) -> list[str]:
    if not params:
        return []
    nums: list[int] = []
    for part in params.split(";"):
        if part == "":
            nums.append(0)
        else:
            try:
                nums.append(int(part))
            except ValueError:
                return []
    colors: list[str] = []
    i = 0
    while i < len(nums):
        code = nums[i]
        if (30 <= code <= 37) or (40 <= code <= 47) or (90 <= code <= 97) or (100 <= code <= 107):
            colors.append(str(code))
            i += 1
        elif code in (38, 48):
            if i + 1 < len(nums):
                mode = nums[i + 1]
                if mode == 5 and i + 2 < len(nums):
                    colors.append(f"{code};5;{nums[i + 2]}")
                    i += 3
                    continue
                if mode == 2 and i + 4 < len(nums):
                    colors.append(f"{code};2;{nums[i + 2]};{nums[i + 3]};{nums[i + 4]}")
                    i += 5
                    continue
            colors.append(";".join(str(x) for x in nums[i:]))
            break
        else:
            # Ignore non-color attributes (0 reset, 1 bold, 2 dim, 3 italic, 4 underline, 39/49 default, etc.)
            i += 1
    return colors


def extract_sgr_sequences(text: str) -> list[str]:
    return [m.group(0) for m in ANSI_SGR_RE.finditer(text)]


def extract_non_reset_colors(text: str) -> list[str]:
    colors: list[str] = []
    for m in ANSI_SGR_RE.finditer(text):
        colors.extend(_parse_sgr_color_tokens(m.group(1)))
    return colors


def strip_ansi(text: str) -> str:
    return ANY_ANSI_RE.sub("", text)


def char_display_width(ch: str) -> int:
    if unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
        return 0
    ea = unicodedata.east_asian_width(ch)
    if ea in ("W", "F"):
        return 2
    return 1


def visible_width(text: str) -> int:
    plain = strip_ansi(text)
    return sum(char_display_width(ch) for ch in plain)


def assert_valid_utf8(raw_bytes: bytes) -> str:
    try:
        return raw_bytes.decode("utf-8", errors="strict")
    except UnicodeDecodeError as exc:
        raise AssertionError(f"Invalid UTF-8 byte sequence in stdout: {exc}") from exc


def assert_no_ansi(text: str, context: str = "stdout") -> None:
    found = ANY_ANSI_RE.findall(text)
    assert not found, f"Expected zero ANSI escapes in {context}, found {found[:5]!r}"


def _split_ansi_table_cells(line: str) -> list[str]:
    ansi_spans = [(m.start(), m.end()) for m in ANY_ANSI_RE.finditer(line)]
    cells: list[str] = []
    start = 0
    span_idx = 0
    i = 0
    n = len(line)
    while i < n:
        while span_idx < len(ansi_spans) and ansi_spans[span_idx][1] <= i:
            span_idx += 1
        if span_idx < len(ansi_spans) and ansi_spans[span_idx][0] <= i < ansi_spans[span_idx][1]:
            i = ansi_spans[span_idx][1]
            continue
        if line[i] == "|":
            cells.append(line[start:i])
            start = i + 1
        i += 1
    cells.append(line[start:])
    return cells


def _is_table_divider_line(line: str) -> bool:
    plain = strip_ansi(line).strip()
    if not plain:
        return True
    return all(ch in "-+=─┼| " for ch in plain)


def assert_juxtaposed_layout(
    stdout: str,
    max_width: int,
    expected_interlocutors: Iterable[str] | None = None,
    require_color: bool = True,
    min_distinct_colors: int = 2,
) -> None:
    all_lines = stdout.splitlines()
    for idx, ln in enumerate(all_lines):
        w = visible_width(ln)
        assert w <= max_width, (
            f"Line {idx + 1} visible width {w} exceeds max_width={max_width}: {strip_ansi(ln)!r}"
        )

    lines = [ln for ln in all_lines if ln.strip()]
    assert lines, "Expected non-empty juxtaposed output"

    pipe_lines = [ln for ln in lines if "|" in strip_ansi(ln)]
    assert len(pipe_lines) >= 2, (
        f"Expected at least header + body juxtaposed '|' lines, got:\n{stdout}"
    )

    expected_list = [name.lower() for name in expected_interlocutors] if expected_interlocutors else []
    if expected_list:
        plain = strip_ansi(stdout).lower()
        for name in expected_list:
            assert name in plain, (
                f"Expected interlocutor {name!r} in juxtaposed output:\n{plain}"
            )

    if require_color:
        distinct = set(extract_non_reset_colors(stdout))
        assert len(distinct) >= min_distinct_colors, (
            f"Expected >= {min_distinct_colors} distinct ANSI SGR colors, got {sorted(distinct)}"
        )
        assert "\x1b[0m" in stdout, "Expected ANSI reset sequence '\\x1b[0m'"

        content_pipe_lines = [ln for ln in pipe_lines if not _is_table_divider_line(ln)]
        assert len(content_pipe_lines) >= 2, (
            f"Expected header + body content rows with '|', got:\n{stdout}"
        )
        header_line = content_pipe_lines[0]
        header_plain = strip_ansi(header_line).strip()
        has_outer_borders = header_plain.startswith("|") and header_plain.endswith("|")

        def _row_cells(ln: str) -> list[str]:
            raw_cells = _split_ansi_table_cells(ln)
            if has_outer_borders and len(raw_cells) >= 3:
                if not strip_ansi(raw_cells[0]).strip() and not strip_ansi(raw_cells[-1]).strip():
                    return raw_cells[1:-1]
            return raw_cells

        header_cells = _row_cells(header_line)
        n_cols = len(header_cells)
        assert n_cols >= 2, f"Expected >= 2 juxtaposed columns, got {n_cols} in {header_plain!r}"

        col_color_sets: list[set[str]] = [set(extract_non_reset_colors(c)) for c in header_cells]
        for body_ln in content_pipe_lines[1:]:
            b_cells = _row_cells(body_ln)
            if len(b_cells) != n_cols:
                continue
            for c_idx, cell in enumerate(b_cells):
                col_color_sets[c_idx].update(extract_non_reset_colors(cell))

        col_signatures = [tuple(sorted(cs)) for cs in col_color_sets]
        nonempty_sigs = [sig for sig in col_signatures if sig]
        assert len(nonempty_sigs) >= min(n_cols, min_distinct_colors), (
            f"Expected colored columns in juxtaposed layout, got per-column colors={col_signatures}"
        )
        assert len(set(nonempty_sigs)) >= min_distinct_colors, (
            f"Expected >= {min_distinct_colors} distinct per-column ANSI colors, got {col_signatures}"
        )

        if expected_list:
            header_plains = [strip_ansi(c).strip().lower() for c in header_cells]
            matched_cols: list[int] = []
            for exp_name in expected_list:
                col_match = None
                for c_idx, h_txt in enumerate(header_plains):
                    if c_idx in matched_cols:
                        continue
                    if exp_name in h_txt or (len(h_txt) >= 3 and exp_name.startswith(h_txt)):
                        col_match = c_idx
                        break
                assert col_match is not None, (
                    f"Could not find header column for interlocutor {exp_name!r} in {header_plains!r}"
                )
                assert col_signatures[col_match], (
                    f"Column {col_match} ({exp_name!r}) has no ANSI color SGR parameters"
                )
                matched_cols.append(col_match)

            matched_sigs = [col_signatures[c_idx] for c_idx in matched_cols]
            assert len(set(matched_sigs)) == len(matched_cols), (
                f"Expected distinct ANSI color per interlocutor column {expected_list}, got {matched_sigs}"
            )
    else:
        assert_no_ansi(stdout, context="juxtaposed --no-color")


def assert_stream_layout(
    stdout: str,
    expected_interlocutors: Iterable[str] | None = None,
    require_color: bool | None = None,
) -> None:
    lines = [ln for ln in stdout.splitlines() if ln.strip()]
    assert lines, "Expected non-empty stream output"

    # Stream layout should not render side-by-side padded table columns
    pipe_header_lines = [ln for ln in lines if strip_ansi(ln).count("|") >= 1 and "---" in strip_ansi(ln)]
    assert not pipe_header_lines, (
        f"Did not expect juxtaposed table border in stream layout:\n{stdout}"
    )

    if expected_interlocutors:
        plain = strip_ansi(stdout).lower()
        for name in expected_interlocutors:
            assert name.lower() in plain, (
                f"Expected interlocutor {name!r} in stream output:\n{plain}"
            )

    if require_color is True:
        assert extract_non_reset_colors(stdout), "Expected ANSI colors in stream output"
    elif require_color is False:
        assert_no_ansi(stdout, context="stream --no-color")


def make_temp_workspace(prefix: str = "nimgraph_e2e_") -> tempfile.TemporaryDirectory[str]:
    return tempfile.TemporaryDirectory(prefix=prefix)


def load_json(path: Path) -> dict:
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def write_json(path: Path, data: object) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2, sort_keys=True)
    return path


def copy_roles(dest_dir: Path, include_bad: bool = False) -> Path:
    dest_dir.mkdir(parents=True, exist_ok=True)
    for role_file in sorted(ROLES_DIR.glob("*.json")):
        shutil.copy2(role_file, dest_dir / role_file.name)
    if include_bad:
        bad_dir = FIXTURES_DIR / "roles_invalid"
        for role_file in sorted(bad_dir.glob("*.json")):
            shutil.copy2(role_file, dest_dir / role_file.name)
    return dest_dir


def seed_sqlite_db(db_path: Path, variant: str = "clean") -> Path:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    if db_path.exists():
        db_path.unlink()

    if variant == "corrupt":
        db_path.write_bytes(b"NOT_A_VALID_SQLITE3_DATABASE_FILE_HEADER_0000")
        return db_path

    conn = sqlite3.connect(str(db_path))
    try:
        cur = conn.cursor()
        if variant == "empty":
            conn.commit()
            return db_path
        if variant == "clean":
            cur.execute(
                "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, role TEXT NOT NULL);"
            )
            cur.execute(
                "CREATE TABLE accounts (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, balance INTEGER NOT NULL);"
            )
            cur.executemany(
                "INSERT INTO users (id, name, role) VALUES (?, ?, ?);",
                [(1, "Alice", "architect"), (2, "Bob", "reviewer")],
            )
            cur.executemany(
                "INSERT INTO accounts (id, user_id, balance) VALUES (?, ?, ?);",
                [(1, 1, 250), (2, 2, 100)],
            )
            conn.commit()
            return db_path
        if variant == "violating":
            cur.execute(
                "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, role TEXT NOT NULL);"
            )
            cur.execute(
                "CREATE TABLE accounts (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, balance INTEGER NOT NULL);"
            )
            cur.executemany(
                "INSERT INTO users (id, name, role) VALUES (?, ?, ?);",
                [(1, "Alice", "architect"), (2, None, "reviewer")],
            )
            cur.executemany(
                "INSERT INTO accounts (id, user_id, balance) VALUES (?, ?, ?);",
                [(1, 1, -50), (2, 999, 100)],
            )
            conn.commit()
            return db_path
        raise ValueError(f"Unknown sqlite variant: {variant}")
    finally:
        conn.close()


def seed_git_repo(repo_dir: Path, with_dirty_file: bool = True) -> Path:
    repo_dir.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init"], cwd=repo_dir, check=True, capture_output=True)
    subprocess.run(
        ["git", "config", "user.email", "e2e@nimgraph.test"],
        cwd=repo_dir,
        check=True,
        capture_output=True,
    )
    subprocess.run(
        ["git", "config", "user.name", "Nimgraph E2E"],
        cwd=repo_dir,
        check=True,
        capture_output=True,
    )
    (repo_dir / "README.md").write_text("# Sample Repo\n\nInitial readme.\n", encoding="utf-8")
    (repo_dir / "src").mkdir(exist_ok=True)
    (repo_dir / "src" / "sample.nim").write_text(
        'proc greet*(name: string): string =\n  ## Greet a user.\n  result = "Hello " & name\n',
        encoding="utf-8",
    )
    subprocess.run(["git", "add", "."], cwd=repo_dir, check=True, capture_output=True)
    subprocess.run(
        ["git", "commit", "-m", "initial commit"],
        cwd=repo_dir,
        check=True,
        capture_output=True,
    )
    if with_dirty_file:
        (repo_dir / "src" / "sample.nim").write_text(
            'proc greet*(name: string): string =\n  ## Greet a user.\n  result = "Hi " & name\n  # TARGET_TOKEN\n',
            encoding="utf-8",
        )
    return repo_dir


def seed_docs_workspace(ws_dir: Path, include_broken_link: bool = False) -> Path:
    docs = ws_dir / "docs"
    src = ws_dir / "src"
    docs.mkdir(parents=True, exist_ok=True)
    src.mkdir(parents=True, exist_ok=True)

    (docs / "guide.md").write_text(
        "# Nimgraph Guide\n\n"
        "See [Spec Sample](spec_sample.md) for details.\n",
        encoding="utf-8",
    )
    extra_link = "\nBroken reference: [missing doc](nope.md)\n" if include_broken_link else ""
    (docs / "spec_sample.md").write_text(
        "# Specification Sample\n\n"
        "## Section One\n\n"
        "R8: Roles live in JSON files.\n\n"
        "## Section Two\n\n"
        "R9: Every persisted artifact carries schemaVersion \"1.0\" and fails closed.\n"
        + extra_link,
        encoding="utf-8",
    )
    (src / "sample_mod.nim").write_text(
        "proc validateSchema*(version: string): bool =\n"
        "  ## Validate schemaVersion equals 1.0.\n"
        "  result = version == \"1.0\"\n",
        encoding="utf-8",
    )
    return ws_dir


def seed_dummy_keys(ws_dir: Path, sentinel: str = "DUMMY_SECRET_E2E_987654") -> Path:
    keys_path = ws_dir / ".keys"
    keys_path.write_text(
        f"geminikey: {sentinel}\nopenaikey: {sentinel}_OPENAI\n",
        encoding="utf-8",
    )
    return keys_path


def build_tool_graph(
    graph_id: str,
    tool_steps: list[tuple[str, str, dict, str]],
    error_recovery_path: str | None = None,
) -> dict:
    """Build a valid GraphDef executing a sequence of ncTool nodes."""
    nodes: list[dict] = [{"id": "start", "category": "ncStart", "meta": {}}]
    edges: list[dict] = []
    prev_id = "start"

    for idx, (node_id, tool_name, tool_args, output_slot) in enumerate(tool_steps):
        nodes.append(
            {
                "id": node_id,
                "category": "ncTool",
                "toolName": tool_name,
                "toolArgs": tool_args,
                "outputSlot": output_slot,
                "meta": {},
            }
        )
        edges.append(
            {
                "id": f"e_{idx}",
                "from": prev_id,
                "to": node_id,
                "kind": "mkControl" if idx == 0 else "mkData",
                "semantics": "csDirect",
                "meta": {},
            }
        )
        prev_id = node_id

    nodes.append({"id": "end", "category": "ncEnd", "meta": {}})
    edges.append(
        {
            "id": "e_end",
            "from": prev_id,
            "to": "end",
            "kind": "mkData",
            "semantics": "csDirect",
            "meta": {},
        }
    )

    if error_recovery_path is not None and tool_steps:
        first_node = tool_steps[0][0]
        nodes.append(
            {
                "id": "err_recover",
                "category": "ncTool",
                "toolName": "dev_file_write",
                "toolArgs": {
                    "path": error_recovery_path,
                    "content": "Recovered from tool failure via mkError edge",
                },
                "outputSlot": "recovery_out",
                "meta": {},
            }
        )
        edges.append(
            {
                "id": "e_mk_err",
                "from": first_node,
                "to": "err_recover",
                "kind": "mkError",
                "semantics": "csDirect",
                "meta": {},
            }
        )
        edges.append(
            {
                "id": "e_rec_end",
                "from": "err_recover",
                "to": "end",
                "kind": "mkControl",
                "semantics": "csDirect",
                "meta": {},
            }
        )

    return {
        "schemaVersion": "1.0",
        "id": graph_id,
        "name": f"Tool Graph {graph_id}",
        "motif": "sequential",
        "maxSteps": 32,
        "slots": {},
        "nodes": nodes,
        "edges": edges,
        "meta": {},
    }
