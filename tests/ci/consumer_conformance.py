#!/usr/bin/env python3
"""Naive external consumer conformance for nimgraph persisted artifacts.

No nimgraph imports (stdlib only). Implements the read-side rules of docs/INTEROP.md
for leases (C2), checkpoints (C4, SI-12, SI-19), and NDJSON events (C6, AC6.2).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any

SUPPORTED = frozenset({"1.0", "1.1"})
CURRENT = "1.1"
RUN_STATUSES = frozenset({"pending", "running", "completed", "failed", "waiting"})
EVENT_TYPES = frozenset({
    "run_start", "run_end", "step_start", "step_end",
    "activation_start", "activation_end", "delta_applied", "conflict_resolved",
    "envelope_sent", "envelope_delivered", "barrier_decision",
    "llm_call", "tool_call",
    "accounting_reserve", "accounting_settle", "accounting_unknown",
    "accounting_release_before_send", "checkpoint", "info", "error",
})
LEASE_KEY_RE = re.compile(
    r"^leases/(?P<run>[^/]+)/(?P<node>[^/]+)/(?P<branch>[^/]+)/attempt_(?P<attempt>\d+)\.json$"
)


class ConsumerError(Exception):
    """Fail-closed rejection by the naive consumer."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(f"{code}: {message}")
        self.code = code
        self.message = message


def _load_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ConsumerError("errMalformedJson", f"{path}: {exc}") from exc


def require_schema_version(obj: Any, *, accept: frozenset[str], where: str) -> str:
    if not isinstance(obj, dict):
        raise ConsumerError("errMalformedJson", f"{where}: expected object")
    ver = obj.get("schemaVersion")
    if not isinstance(ver, str) or not ver:
        raise ConsumerError("errMissingSchemaVersion", f"{where}: schemaVersion missing")
    if ver not in accept:
        raise ConsumerError(
            "errUnsupportedSchemaVersion",
            f"{where}: schemaVersion '{ver}' rejected (accept={sorted(accept)})",
        )
    return ver


def encode_seg(s: str) -> str:
    """Mirror src/core/lease.nim encodeSeg for key layout checks (C2.8)."""
    if s == "":
        return "_empty"
    out: list[str] = []
    for ch in s:
        if ("A" <= ch <= "Z") or ("a" <= ch <= "z") or ("0" <= ch <= "9") or ch == "-":
            out.append(ch)
        else:
            out.append(f"_{ord(ch):02X}")
    return "".join(out)


def lease_key(run_id: str, node_id: str, branch: str, attempt: int) -> str:
    return (
        f"leases/{encode_seg(run_id)}/{encode_seg(node_id)}/"
        f"{encode_seg(branch)}/attempt_{int(attempt)}.json"
    )


def read_lease(path: Path) -> dict[str, Any]:
    obj = _load_json(path)
    require_schema_version(obj, accept=SUPPORTED, where=f"lease:{path}")
    for req in ("activationId", "epoch", "acquiredAtMs", "expiresAtMs", "released"):
        if req not in obj:
            raise ConsumerError("errInvalidLease", f"missing {req}")
    aid = obj["activationId"]
    if not isinstance(aid, dict):
        raise ConsumerError("errInvalidActivationId", "activationId must be object")
    for k in ("runId", "nodeId", "branch", "attempt"):
        if k not in aid:
            raise ConsumerError("errInvalidActivationId", f"missing {k}")
    if not isinstance(obj["epoch"], int) or obj["epoch"] < 1:
        raise ConsumerError("errInvalidLease", "epoch must be int >= 1")
    if not isinstance(obj["released"], bool):
        raise ConsumerError("errInvalidLease", "released must be bool")
    return obj


def read_checkpoint(path: Path, *, reader_version: str) -> dict[str, Any]:
    if reader_version not in SUPPORTED:
        raise ConsumerError("errUnsupportedSchemaVersion", f"bad reader_version {reader_version}")
    obj = _load_json(path)
    if reader_version == "1.0":
        ver = require_schema_version(obj, accept=frozenset({"1.0"}), where=f"checkpoint:{path}")
    else:
        ver = require_schema_version(obj, accept=SUPPORTED, where=f"checkpoint:{path}")
    for req in ("runId", "graphId", "step", "status", "state", "readyNodes"):
        if req not in obj:
            raise ConsumerError("errMalformedCheckpoint", f"missing {req}")
    status = obj["status"]
    if status not in RUN_STATUSES:
        raise ConsumerError("errInvalidRunStatus", f"unknown status '{status}'")
    if ver == "1.0" and status == "waiting":
        raise ConsumerError(
            "errVersionFieldMismatch",
            "RunStatus 'waiting' requires schemaVersion '1.1' (rejected on '1.0')",
        )
    if reader_version == "1.0" and status == "waiting":
        raise ConsumerError(
            "errVersionFieldMismatch",
            "1.0 reader rejects status=waiting (SI-19)",
        )
    if ver == "1.1":
        for k in ("activations", "inTransitEnvelopes", "completedAttempts", "unknownEffects"):
            if k not in obj or not isinstance(obj[k], list):
                raise ConsumerError("errMalformedCheckpoint", f"1.1 missing array {k}")
    if ver == "1.0":
        for k in ("activations", "inTransitEnvelopes", "completedAttempts", "unknownEffects"):
            if k in obj and isinstance(obj[k], list) and len(obj[k]) > 0:
                raise ConsumerError(
                    "errVersionFieldMismatch",
                    f"Checkpoint 1.0 cannot contain non-empty 1.1 field '{k}'",
                )
    return obj


def read_ndjson_stream(path: Path) -> list[dict[str, Any]]:
    text = path.read_text(encoding="utf-8")
    if not text.strip():
        raise ConsumerError("errMalformedNdjson", "empty stream")
    lines = [ln for ln in text.splitlines() if ln.strip()]
    events: list[dict[str, Any]] = []
    prev_seq = -1
    for i, line in enumerate(lines, 1):
        try:
            obj = json.loads(line)
        except json.JSONDecodeError as exc:
            raise ConsumerError("errMalformedNdjson", f"L{i}: {exc}") from exc
        # Event stream is produced as 1.1 only; unknown (incl. 1.0/1.2) is fail-closed (AC6.2).
        require_schema_version(obj, accept=frozenset({CURRENT}), where=f"ndjson:L{i}")
        et = obj.get("eventType")
        if et not in EVENT_TYPES:
            raise ConsumerError("errUnknownStreamEventType", f"L{i}: bad eventType")
        seq = obj.get("seq")
        if not isinstance(seq, int) or seq <= prev_seq:
            raise ConsumerError("errNonMonotonicSeq", f"L{i}: bad seq")
        prev_seq = seq
        events.append(obj)
    return events


def assert_store_lease_layout(store_root: Path, lease_rel: str) -> dict[str, Any]:
    m = LEASE_KEY_RE.match(lease_rel.replace("\\", "/"))
    if not m:
        raise ConsumerError("errInvalidStoreKey", f"lease path not canonical: {lease_rel}")
    full = store_root / lease_rel
    if not full.is_file():
        raise ConsumerError("errLeaseNotFound", f"missing {full}")
    lease = read_lease(full)
    aid = lease["activationId"]
    expected = lease_key(aid["runId"], aid["nodeId"], aid["branch"], int(aid["attempt"]))
    if expected != lease_rel.replace("\\", "/"):
        raise ConsumerError(
            "errLeaseKeyMismatch",
            f"on-disk '{lease_rel}' != canonical '{expected}'",
        )
    return lease


def run_fixture_suite(fx: Path) -> list[str]:
    notes: list[str] = []
    store = fx / "store"
    lease_rel = "leases/interop-run/step-a/main/attempt_0.json"
    lease = assert_store_lease_layout(store, lease_rel)
    notes.append(f"lease ok epoch={lease['epoch']} path={lease_rel}")

    read_checkpoint(fx / "checkpoint_1_0.json", reader_version="1.1")
    notes.append("checkpoint 1.0 accepted by 1.1 reader")
    read_checkpoint(fx / "checkpoint_1_1.json", reader_version="1.1")
    notes.append("checkpoint 1.1 accepted by 1.1 reader")

    try:
        read_checkpoint(fx / "checkpoint_1_1.json", reader_version="1.0")
        raise ConsumerError("errTestFailed", "1.0 reader accepted 1.1 checkpoint")
    except ConsumerError as exc:
        if exc.code != "errUnsupportedSchemaVersion":
            raise
        notes.append("checkpoint 1.1 rejected by 1.0 reader")

    try:
        read_checkpoint(fx / "checkpoint_1_1_waiting.json", reader_version="1.0")
        raise ConsumerError("errTestFailed", "1.0 reader accepted waiting checkpoint")
    except ConsumerError as exc:
        if exc.code != "errUnsupportedSchemaVersion":
            raise
        notes.append("waiting+1.1 rejected by 1.0 reader (SI-19 via version gate)")

    waiting = read_checkpoint(fx / "checkpoint_1_1_waiting.json", reader_version="1.1")
    if waiting["status"] != "waiting":
        raise ConsumerError("errTestFailed", "expected waiting status")
    notes.append("waiting checkpoint accepted by 1.1 reader")

    evs = read_ndjson_stream(fx / "events_1_1.ndjson")
    notes.append(f"ndjson 1.1 ok events={len(evs)}")
    try:
        read_ndjson_stream(fx / "events_unknown_version.ndjson")
        raise ConsumerError("errTestFailed", "accepted unknown schemaVersion NDJSON")
    except ConsumerError as exc:
        if exc.code != "errUnsupportedSchemaVersion":
            raise
        notes.append("unknown NDJSON schemaVersion rejected")
    return notes


def run_artifacts_suite(art: Path) -> list[str]:
    notes: list[str] = []
    ckpt = art / "checkpoint.json"
    events = art / "events.ndjson"
    store = art / "store"
    if not ckpt.is_file() or not events.is_file():
        raise ConsumerError("errMissingArtifacts", f"need {ckpt.name} and {events.name} under {art}")
    cp = read_checkpoint(ckpt, reader_version="1.1")
    notes.append(f"mock checkpoint schemaVersion={cp['schemaVersion']} status={cp['status']}")
    evs = read_ndjson_stream(events)
    notes.append(f"mock ndjson events={len(evs)}")
    if store.is_dir():
        leases = sorted(p for p in store.rglob("attempt_*.json") if p.is_file())
        if not leases:
            raise ConsumerError("errLeaseNotFound", f"no lease files under {store}")
        for lp in leases:
            rel = lp.relative_to(store).as_posix()
            assert_store_lease_layout(store, rel)
            notes.append(f"mock lease ok {rel}")
    return notes


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--fixtures",
        type=Path,
        default=Path(__file__).resolve().parent / "fixtures" / "interop",
        help="Static INTEROP fixtures directory",
    )
    ap.add_argument(
        "--artifacts",
        type=Path,
        default=None,
        help="Optional directory with mock-run checkpoint.json, events.ndjson, store/",
    )
    args = ap.parse_args(argv)
    try:
        notes = run_fixture_suite(args.fixtures)
        if args.artifacts is not None:
            notes.extend(run_artifacts_suite(args.artifacts))
    except ConsumerError as exc:
        print(f"CONSUMER_CONFORMANCE FAIL: {exc}", file=sys.stderr)
        return 1
    print("CONSUMER_CONFORMANCE OK")
    for n in notes:
        print(f"  - {n}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
