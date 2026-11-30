"""Phase 2 E2E — W5.3 debate arbitration motif (C1, SI-33, SPEC 10)."""

from __future__ import annotations

import json
from pathlib import Path

from harness import TargetConfig, TestCase, load_json, make_temp_workspace
from phase2_helpers import (
    PHASE2_FIXTURES_DIR,
    assert_cli_ok,
    extract_error_records,
    run_orch,
)

AREA = "W5.3 DebateArb"
FX = PHASE2_FIXTURES_DIR / "w5_debate_arb"
ROLES = FX / "roles"
GRAPH = FX / "graph.json"
REPLAY = FX / "replay.json"


def _utt(tr: dict) -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    for ev in tr.get("events", []):
        if ev.get("kind") == "utterance":
            out.append((str(ev.get("interlocutorId", "")), str(ev.get("text", ""))))
    return out


def t1_w5_3_01_validate_and_replay_arbitration(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        tp = wp / "trace.json"
        assert_cli_ok(run_orch(cfg, ["validate", str(GRAPH), "--roles", str(ROLES)], cwd=wp), "validate")
        g = load_json(GRAPH)
        assert g["meta"]["motif"] == "debateArbitration"
        assert g["meta"]["costModel"] == "one_moderator_call_per_turn"
        assert g["meta"]["floorLogChannel"] == "floor.log"
        assert g["meta"]["floorLogSemantics"] == "csQueue"
        assert any(ch.get("id") == "floor.log" and ch.get("semantics") == "queue" for ch in g["channels"])
        assert_cli_ok(
            run_orch(
                cfg,
                [
                    "run", str(GRAPH), "--roles", str(ROLES),
                    "--mode", "replay", "--replay-file", str(REPLAY),
                    "--trace", str(tp),
                ],
                cwd=wp,
            ),
            "run-replay",
        )
        tr = load_json(tp)
        assert tr["status"] == "ok", tr.get("error")
        assert extract_error_records(tr) == []
        slots = tr["finalState"]["slots"]
        assert slots["turn"] == 4
        floor = slots["floor_log"]
        assert "Arch turn one" in floor
        assert "Arch turn two consecutive" in floor
        assert "pass" in floor
        assert "Reviewer after pass" in floor
        utt = _utt(tr)
        mods = [t for iid, t in utt if iid == "moderator"]
        assert mods == [
            "continuer:architect",
            "continuer:architect",
            "continuer:pass",
            "continuer:reviewer",
        ]
        assert sum(1 for iid, _ in utt if iid == "architect") == 2
        assert sum(1 for iid, _ in utt if iid == "reviewer") == 1
        assert_cli_ok(run_orch(cfg, ["replay", str(tp), "--no-color"], cwd=wp), "trace-replay")


def t1_w5_3_02_canonical_speaker_sequence_stable(cfg: TargetConfig) -> None:
    with make_temp_workspace() as ws:
        wp = Path(ws)
        t1, t2 = wp / "a.json", wp / "b.json"
        for tp in (t1, t2):
            assert_cli_ok(
                run_orch(
                    cfg,
                    [
                        "run", str(GRAPH), "--roles", str(ROLES),
                        "--mode", "replay", "--replay-file", str(REPLAY),
                        "--trace", str(tp),
                    ],
                    cwd=wp,
                ),
                str(tp.name),
            )
        a, b = load_json(t1), load_json(t2)
        assert _utt(a) == _utt(b)
        assert json.dumps(a["finalState"]["slots"], sort_keys=True) == json.dumps(
            b["finalState"]["slots"], sort_keys=True
        )


def get_cases() -> list[TestCase]:
    return [
        TestCase(
            "T1-P2-W5.3-01",
            1,
            AREA,
            "Debate arbitration validates, runs via replay, typed pass, cost one mod/turn",
            t1_w5_3_01_validate_and_replay_arbitration,
        ),
        TestCase(
            "T1-P2-W5.3-02",
            1,
            AREA,
            "Same speaker sequence on repeated replay runs (canonical)",
            t1_w5_3_02_canonical_speaker_sequence_stable,
        ),
    ]
