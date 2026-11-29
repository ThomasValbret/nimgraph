"""Shared pure-stdlib Phase 2 E2E helpers for nimgraph (docs/SPEC2.md)."""

from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys
sys.dont_write_bytecode = True
from typing import Any, Iterable

from harness import (
    CliResult,
    E2E_DIR,
    FIXTURES_DIR,
    GRAPHS_DIR,
    REPO_ROOT,
    ROLES_DIR,
    TRACES_DIR,
    TargetConfig,
    TestCase,
    load_json,
    make_temp_workspace,
    run_cli,
    sanitized_env,
    write_json,
)

PHASE2_FIXTURES_DIR = E2E_DIR / "fixtures" / "phase2"
PHASE2_SCHEMA_VERSION = "1.1"
V1_SCHEMA_VERSION = "1.0"

_SENTINEL = object()
_HELP_CACHE: dict[tuple[tuple[str, ...], str], str] = {}


def load_phase2_fixture(*parts: str | Path) -> Any:
    """Load and parse a JSON fixture under tests/e2e/fixtures/phase2/."""
    path = PHASE2_FIXTURES_DIR.joinpath(*parts)
    assert path.is_file(), f"Missing Phase 2 fixture: {path}"
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def read_phase2_text(*parts: str | Path) -> str:
    """Read a text/NDJSON fixture under tests/e2e/fixtures/phase2/."""
    path = PHASE2_FIXTURES_DIR.joinpath(*parts)
    assert path.is_file(), f"Missing Phase 2 text fixture: {path}"
    return path.read_text(encoding="utf-8")


def write_phase2_graph(ws: Path, rel: str | Path, data: Any) -> Path:
    """Write a Phase 2 graph or artifact JSON into temp workspace ws/rel."""
    return write_json(ws / rel, data)


def run_orch(
    target: TargetConfig,
    args: list[str],
    cwd: Path | str | None = None,
    env_overrides: dict[str, str | None] | None = None,
    use_pty: bool = False,
    term: str = "xterm-256color",
    pty_cols: int = 120,
    timeout: float = 20.0,
    include_web_fixtures: bool = True,
) -> CliResult:
    """Execute target.primary_cmd via harness.run_cli."""
    return run_cli(
        target.primary_cmd, args, cwd=cwd, env_overrides=env_overrides,
        use_pty=use_pty, term=term, pty_cols=pty_cols, timeout=timeout,
        include_web_fixtures=include_web_fixtures,
    )


def run_secondary(
    target: TargetConfig,
    args: list[str],
    cwd: Path | str | None = None,
    env_overrides: dict[str, str | None] | None = None,
    use_pty: bool = False,
    term: str = "xterm-256color",
    pty_cols: int = 120,
    timeout: float = 20.0,
    include_web_fixtures: bool = True,
) -> CliResult:
    """Execute sibling target.secondary_cmd (nimgraph/orch) via harness.run_cli."""
    assert target.secondary_cmd is not None, "Secondary sibling binary is unavailable"
    return run_cli(
        target.secondary_cmd, args, cwd=cwd, env_overrides=env_overrides,
        use_pty=use_pty, term=term, pty_cols=pty_cols, timeout=timeout,
        include_web_fixtures=include_web_fixtures,
    )


def assert_cli_ok(res: CliResult, msg: str = "") -> CliResult:
    """Assert subprocess completed without timeout and returned exit code 0."""
    prefix = f"{msg}: " if msg else ""
    assert not res.timed_out, f"{prefix}CLI timed out: cmd={res.cmd}"
    assert res.returncode == 0, (
        f"{prefix}expected rc=0, got rc={res.returncode}\n"
        f"cmd={res.cmd}\nstdout={res.stdout}\nstderr={res.stderr}"
    )
    return res


def assert_cli_fail(res: CliResult, expected_rc: int = 1, msg: str = "") -> CliResult:
    """Assert subprocess completed without timeout and returned expected non-zero rc."""
    prefix = f"{msg}: " if msg else ""
    assert not res.timed_out, f"{prefix}CLI timed out: cmd={res.cmd}"
    assert res.returncode == expected_rc, (
        f"{prefix}expected rc={expected_rc}, got rc={res.returncode}\n"
        f"cmd={res.cmd}\nstdout={res.stdout}\nstderr={res.stderr}"
    )
    return res


def assert_usage_err(res: CliResult, msg: str = "") -> CliResult:
    """Assert CLI rejected invalid usage/ControlPolicy with exit code 2."""
    return assert_cli_fail(res, expected_rc=2, msg=msg)


def parse_json_stdout(res: CliResult) -> Any:
    """Parse JSON from CliResult.stdout with diagnostic assertion on failure."""
    try:
        return json.loads(res.stdout)
    except json.JSONDecodeError as exc:
        raise AssertionError(
            f"Expected valid JSON on stdout ({exc}):\n"
            f"cmd={res.cmd}\nstdout={res.stdout!r}\nstderr={res.stderr!r}"
        ) from exc


def parse_ndjson(path_or_text: Path | str) -> list[dict[str, Any]]:
    """Parse non-empty NDJSON from a Path or raw string into a list of dicts."""
    if isinstance(path_or_text, Path):
        assert path_or_text.is_file(), f"Missing NDJSON file: {path_or_text}"
        raw = path_or_text.read_text(encoding="utf-8")
    else:
        raw = path_or_text

    records: list[dict[str, Any]] = []
    for idx, line in enumerate(raw.splitlines(), start=1):
        stripped = line.strip()
        if not stripped:
            continue
        try:
            obj = json.loads(stripped)
        except json.JSONDecodeError as exc:
            raise AssertionError(f"Malformed JSON in NDJSON line {idx}: {exc} ({stripped!r})") from exc
        assert isinstance(obj, dict), f"NDJSON line {idx} must be object, got {type(obj).__name__}"
        records.append(obj)

    assert records, "Expected at least 1 event record in NDJSON output"
    return records


def detect_cli_flag(target: TargetConfig, subcmd: str, candidates: Iterable[str]) -> str:
    """Inspect `<bin> <subcmd> --help` and return first supported candidate flag."""
    cand_list = list(candidates)
    assert cand_list, "detect_cli_flag requires at least one candidate flag"
    cache_key = (target.primary_cmd, subcmd)
    help_text = _HELP_CACHE.get(cache_key)
    if help_text is None:
        res = run_orch(target, [subcmd, "--help"])
        assert_cli_ok(res, f"help lookup failed for subcommand '{subcmd}'")
        help_text = f"{res.stdout}\n{res.stderr}"
        _HELP_CACHE[cache_key] = help_text

    for flag in cand_list:
        if re.search(rf"(?<![A-Za-z0-9_-]){re.escape(flag)}(?![A-Za-z0-9_-])", help_text):
            return flag

    raise AssertionError(f"Phase 2 CLI flag missing from {subcmd} --help: tried {', '.join(cand_list)}")


def _normalize_payload_node(raw: dict[str, Any]) -> dict[str, Any]:
    """Normalize a PayloadNode dict (including nested properties/required lists) to SPEC2 C1 format."""
    node: dict[str, Any] = {}
    if "type" in raw:
        node["type"] = raw["type"]
    props = raw.get("properties")
    prop_map = dict(props) if isinstance(props, dict) else {}

    req_raw = raw.get("required")
    req_map: dict[str, Any] = {}
    if isinstance(req_raw, dict):
        for k, v in sorted(req_raw.items()):
            req_map[k] = _normalize_payload_node(v) if isinstance(v, dict) else v
    elif isinstance(req_raw, (list, tuple)):
        for k in req_raw:
            sub = prop_map.get(k, {"type": "any"})
            req_map[k] = _normalize_payload_node(sub) if isinstance(sub, dict) else sub

    opt_raw = raw.get("optional")
    opt_map: dict[str, Any] = {}
    if isinstance(opt_raw, dict):
        for k, v in sorted(opt_raw.items()):
            opt_map[k] = _normalize_payload_node(v) if isinstance(v, dict) else v
    elif isinstance(opt_raw, (list, tuple)):
        for k in opt_raw:
            if k not in req_map:
                sub = prop_map.get(k, {"type": "any"})
                opt_map[k] = _normalize_payload_node(sub) if isinstance(sub, dict) else sub

    for k, sub in sorted(prop_map.items()):
        if k not in req_map and k not in opt_map:
            opt_map[k] = _normalize_payload_node(sub) if isinstance(sub, dict) else sub

    if req_map:
        node["required"] = dict(sorted(req_map.items()))
    if opt_map:
        node["optional"] = dict(sorted(opt_map.items()))
    if "enum" in raw and raw["enum"] is not None:
        node["enum"] = list(raw["enum"])
    min_v = raw["min"] if "min" in raw else raw.get("minimum")
    if min_v is not None:
        node["min"] = min_v
    max_v = raw["max"] if "max" in raw else raw.get("maximum")
    if max_v is not None:
        node["max"] = max_v
    if "items" in raw and raw["items"] is not None:
        it = raw["items"]
        node["items"] = _normalize_payload_node(it) if isinstance(it, dict) else it
    for k, v in raw.items():
        if k not in ("type", "required", "optional", "properties", "enum", "min", "max", "minimum", "maximum", "items"):
            node[k] = v
    return node


def make_payload_contract(
    kind: str = "object",
    required: dict[str, Any] | list[str] | tuple[str, ...] | None = None,
    optional: dict[str, Any] | list[str] | tuple[str, ...] | None = None,
    properties: dict[str, Any] | None = None,
    enum: list[Any] | tuple[Any, ...] | None = None,
    minimum: int | float | None = None,
    maximum: int | float | None = None,
    items: dict[str, Any] | None = None,
    meta: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build a canonical PayloadContract schema dict per SPEC2 C1 (src/core/payload_schema.nim)."""
    raw: dict[str, Any] = {"type": kind}
    if required is not None:
        raw["required"] = required
    if optional is not None:
        raw["optional"] = optional
    if properties is not None:
        raw["properties"] = properties
    if enum is not None:
        raw["enum"] = list(enum)
    if minimum is not None:
        raw["min"] = minimum
    if maximum is not None:
        raw["max"] = maximum
    if items is not None:
        raw["items"] = items
    node = _normalize_payload_node(raw)
    if meta is not None:
        return {"root": node, "meta": dict(meta)}
    return node


def cond_always() -> dict[str, Any]:
    """Build an ecAlways EdgeCondition AST node."""
    return {"kind": "always"}


def cond_slot_present(slot_id: str) -> dict[str, Any]:
    """Build an ecSlotPresent EdgeCondition AST node."""
    return {"kind": "slotPresent", "slotId": slot_id}


def cond_compare(slot_id: str, op: str, value: Any) -> dict[str, Any]:
    """Build an ecCompare EdgeCondition AST node."""
    return {"kind": "compare", "slotId": slot_id, "op": op, "value": value}


def cond_and(*conditions: dict[str, Any]) -> dict[str, Any]:
    """Build a bounded ecAnd EdgeCondition AST node."""
    return {"kind": "and", "conditions": list(conditions)}


def cond_or(*conditions: dict[str, Any]) -> dict[str, Any]:
    """Build a bounded ecOr EdgeCondition AST node."""
    return {"kind": "or", "conditions": list(conditions)}


def make_edge_condition(kind: str, **kwargs: Any) -> dict[str, Any]:
    """Build a typed EdgeCondition AST dict (SPEC2 C10)."""
    if kind == "always":
        return cond_always()
    if kind == "slotPresent":
        return cond_slot_present(kwargs["slotId"])
    if kind == "compare":
        return cond_compare(kwargs["slotId"], kwargs["op"], kwargs["value"])
    if kind == "and":
        return cond_and(*kwargs["conditions"])
    if kind == "or":
        return cond_or(*kwargs["conditions"])
    return {"kind": kind, **kwargs}


def make_join_config(policy: str = "all_required", quorum: int | None = None) -> dict[str, Any]:
    """Build NodeDef.config for closed JoinPolicy (SPEC2 C7)."""
    cfg: dict[str, Any] = {"joinPolicy": policy}
    if quorum is not None:
        cfg["quorum"] = quorum
    return cfg


def make_human_node(
    node_id: str = "human_gate",
    output_slot: str = "human_decision",
    prompt: str = "Awaiting human approval",
    payload_contract: dict[str, Any] | None = None,
    meta: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build an ncHuman NodeDef dict (SPEC2 C9)."""
    node: dict[str, Any] = {
        "id": node_id, "category": "human", "prompt": prompt,
        "outputSlot": output_slot, "meta": dict(meta) if meta is not None else {},
    }
    if payload_contract is not None:
        node["payloadContract"] = payload_contract
    return node


def make_subgraph_node(
    node_id: str,
    subgraph_id: str,
    graph_def: dict[str, Any],
    reads: list[str] | None = None,
    writes: list[str] | None = None,
    join_policy: str = "all_required",
    max_budget_eur: float | None = None,
    allow_overrun: bool = False,
    meta: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build an ncSubgraph NodeDef dict (SPEC2 C8)."""
    cfg: dict[str, Any] = {
        "subgraphId": subgraph_id, "graph": graph_def,
        "reads": list(reads or []), "writes": list(writes or []),
        "joinPolicy": join_policy, "allowBudgetOverrun": allow_overrun,
    }
    if max_budget_eur is not None:
        cfg["maxBudgetEur"] = max_budget_eur
    return {"id": node_id, "category": "subgraph", "config": cfg, "meta": dict(meta) if meta is not None else {}}


def make_phase2_graph(
    graph_id: str,
    nodes: list[dict[str, Any]] | None = None,
    edges: list[dict[str, Any]] | None = None,
    slots: dict[str, Any] | None = None,
    channels: list[dict[str, Any]] | None = None,
    motif: str = "sequential",
    max_steps: int = 32,
    schema_version: str = PHASE2_SCHEMA_VERSION,
    name: str | None = None,
    meta: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build a canonical Phase 2 GraphDef dict (default schemaVersion 1.1)."""
    if nodes is None:
        nodes = [{"id": "start", "category": "start", "meta": {}}, {"id": "end", "category": "end", "meta": {}}]
    if edges is None:
        edges = [{"id": "e_start_end", "from": "start", "to": "end", "kind": "control", "semantics": "direct", "meta": {}}]
    graph: dict[str, Any] = {
        "schemaVersion": schema_version, "id": graph_id,
        "name": name or f"Phase 2 Graph {graph_id}", "motif": motif, "maxSteps": max_steps,
        "slots": dict(slots) if slots is not None else {},
        "nodes": list(nodes), "edges": list(edges),
        "meta": dict(meta) if meta is not None else {},
    }
    if channels is not None:
        graph["channels"] = list(channels)
    return graph


def make_phase2_role(
    role_id: str,
    name: str | None = None,
    system_prompt: str = "You are a deterministic Phase 2 role.",
    allowed_tools: list[str] | None = None,
    output_contract: Any = _SENTINEL,
    schema_version: str = PHASE2_SCHEMA_VERSION,
    color: str = "cyan",
    model: str = "mock-model",
    interlocutor_id: str | None = None,
    meta: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build a Phase 2 RoleSpec dict (outputContract required in 1.1 per SI-13)."""
    role: dict[str, Any] = {
        "schemaVersion": schema_version, "id": role_id,
        "name": name or role_id.replace("_", " ").title(),
        "interlocutorId": interlocutor_id or role_id, "color": color,
        "systemPrompt": system_prompt, "model": model,
        "allowedTools": list(allowed_tools) if allowed_tools is not None else [],
        "meta": dict(meta) if meta is not None else {},
    }
    if output_contract is _SENTINEL:
        if schema_version == PHASE2_SCHEMA_VERSION:
            role["outputContract"] = make_payload_contract(
                kind="object",
                required={
                    "content": {"type": "string"},
                    "finishReason": {"type": "string"},
                    "model": {"type": "string"},
                    "roleId": {"type": "string"},
                    "slot": {"type": "string"},
                    "toolCalls": {"type": "array"},
                },
            )
    elif output_contract is not None:
        role["outputContract"] = output_contract
    return role


def make_phase2_roles_dir(
    dest_dir: Path,
    roles: list[dict[str, Any]] | None = None,
    schema_version: str = PHASE2_SCHEMA_VERSION,
) -> Path:
    """Populate dest_dir with RoleSpec JSON files (default 4 standard roles)."""
    dest_dir.mkdir(parents=True, exist_ok=True)
    if roles is None:
        specs = [
            ("architect", "cyan", ["doc_index", "doc_search"]),
            ("developer", "green", ["dev_file_read", "dev_file_list"]),
            ("reviewer", "yellow", ["doc_extract"]),
            ("moderator", "magenta", []),
        ]
        roles = [make_phase2_role(rid, color=col, allowed_tools=tools, schema_version=schema_version) for rid, col, tools in specs]
    for role in roles:
        write_json(dest_dir / f"{role['id']}.json", role)
    return dest_dir


def run_repo_cmd(args: list[str], timeout: float = 60.0) -> CliResult:
    """Run an offline verification command (check_rules, nimble, nim, git) in REPO_ROOT."""
    assert args, "run_repo_cmd requires non-empty args"
    exe_name = Path(args[0]).name.lower()
    assert exe_name not in ("orch", "nimgraph"), (
        "Refusing to run orch/nimgraph directly in REPO_ROOT (use run_orch with temp ws)"
    )
    env = sanitized_env(include_web_fixtures=False)
    try:
        proc = subprocess.run(
            args, cwd=str(REPO_ROOT), env=env, stdin=subprocess.DEVNULL,
            capture_output=True, timeout=timeout,
        )
        return CliResult(
            returncode=proc.returncode, stdout=proc.stdout.decode("utf-8", errors="replace"),
            stderr=proc.stderr.decode("utf-8", errors="replace"), stdout_bytes=proc.stdout, cmd=list(args),
        )
    except subprocess.TimeoutExpired as exc:
        out_b, err_b = exc.stdout or b"", exc.stderr or b""
        return CliResult(
            returncode=124, stdout=out_b.decode("utf-8", errors="replace"),
            stderr=err_b.decode("utf-8", errors="replace"), stdout_bytes=out_b, cmd=list(args), timed_out=True,
        )


def assert_ndjson_monotonic_seq(
    events: list[dict[str, Any]], expected_version: str = PHASE2_SCHEMA_VERSION
) -> None:
    """Assert every NDJSON event carries expected schemaVersion and monotonic seq."""
    prev_seq = -1
    for idx, ev in enumerate(events):
        assert ev.get("schemaVersion") == expected_version, (
            f"Event {idx} schemaVersion={ev.get('schemaVersion')!r} != {expected_version!r}"
        )
        if "seq" in ev:
            seq = ev["seq"]
            assert isinstance(seq, int) and seq > prev_seq, (
                f"Event {idx} non-monotonic seq={seq!r} after {prev_seq}"
            )
            prev_seq = seq


def extract_error_records(records: list[dict[str, Any]] | dict[str, Any]) -> list[dict[str, Any]]:
    """Extract error records from a TraceFile dict or list of NDJSON events."""
    items = records.get("events", []) if isinstance(records, dict) else records
    out: list[dict[str, Any]] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        kind = str(item.get("kind", "")).lower()
        ev_type = str(item.get("eventType", item.get("type", ""))).lower()
        if kind == "error" or "error" in ev_type or "error" in item:
            out.append(item)
    return out
