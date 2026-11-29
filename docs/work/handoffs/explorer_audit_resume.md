# Hard Handoff Report — `explorer_audit_resume`

**Core Summary**: `M9` (`C7` + `C8`) remediation of all 5 `challenger_m9_r1` defects is already present in the working tree (`C7` 10/10, `C8` 9/10 with `T2-P2-C8-03` uncalibrated at `0.02` EUR), and partial `M10` artifacts (`C9` 10/10, `C10` 10/10, `test_cli_*.nim` split, `src/adapters/` + `test_nimagent_adapters.nim`) are also present; however, **37 of 156** Phase 2 E2E tests, `check_rules.py`, and `test_core_standalone.nim` currently fail due to concrete gaps in `test_core_standalone.nim`, `C2` CLI wall-clock/non-effect lease gating, `C-VER-1.2` `1.0` `ncHuman` guard, `C11` module splits & `C11.3` headers (`src/core/graph.nim` 20,641 B, `src/cli/runner.nim` 78,012 B, `src/roles/factories.nim` 58,614 B), `C12` `-d:nimgraphNimagent` CLI wiring, and several `T3`/`T4`/`C5`/`C8` CLI/fixture mismatches.

---

## 1. Observation

### 1.1 Prior Teamwork Artifacts & Workspace State
- Prior Teamwork state inspected under `/home/nimblue/.gemini/antigravity-cli/brain/4aec4e4a-7f0e-44ca-bb2f-f9284147b2f0/scratch/.agents/teamwork/` (`ORIGINAL_REQUEST.md`, `PROJECT.md`, `TEST_INFRA.md`, `TEST_READY.md`, `orchestrator_1/BRIEFING.md`, `orchestrator_1/progress.md`, `orchestrator_2/DISPATCH.md`, `orchestrator_3/BRIEFING.md`) and subagent folders:
  - `challenger_m9_r1` (`/home/nimblue/.gemini/antigravity-cli/brain/a664a0e1-b5d8-4d94-a891-3ad71e6be0e0/scratch/.agents/teamwork/challenger_m9_r1/handoff.md`): reported 5 defects (2 High in `C7`, 2 Medium in `C8`/CLI normalization, 1 Low `AccountingScope.runId` mismatch) and confirmed `T2-P2-C8-03` `0.02` EUR cap calibration (`18,527 <= 22,000` micro-USD).
  - `reviewer_m9_r1` (`bd22791b-...`), `auditor_m9_r1` (`c33e0625-...`), `sub_orch_m9` (`d43f24f8-...`), `sub_orch_m9_r2` (`b363c68f-...`).
  - `explorer_c5_05` (`/home/nimblue/.gemini/antigravity-cli/brain/373a0bb7-67ce-4138-b979-c76b9f014a36/scratch/.agents/teamwork/explorer_c5_05/handoff.md`): proved `T2-P2-C5-05` passes instead of failing `ekBudget` because `makeCliEstimateMicroUsd` (`1320` micro-USD) omits `req.tools` & rendered prompt vs `executeLlmNode` (`1609` micro-USD), and `C5.4` `releaseBeforeSend` resets `committedMicroUsd` to `0` before retry attempt 1 (`1609 <= 1650`).
- All 5 `challenger_m9_r1` defects were already patched on disk (`20:41-20:43 UTC`):
  - Defect 1 (`C7.3`): `src/core/joins.nim` `onDeliveries` two-pass resolution + cancellation check.
  - Defect 2 (`AC7.4`): `src/channels/channels.nim` `shouldReleaseBarrier` / `mkError` early release (`test_joins.nim` regression tests pass).
  - Defect 3 & 4 (`C8.1`, `C8.4`): `src/cli/runner.nim:274-308` (`skipAutoSlot` + guarded `"prompt"` auto-slot).
  - Defect 5 (`C8.3`): `src/roles/subgraph_iso.nim:350-356` (`childRunId` / `nestedScope` aligned).
- M10 artifacts already in `/home/nimblue/nimblue/nimgraph` (`21:26-21:35 UTC`):
  - `C9`: `src/core/human.nim`, `src/core/types.nim` (`ncHuman`, `rsWaiting`, `HumanInputPort`), `src/core/runtime.nim:1224-1267`, `src/cli/m10_helpers.nim`.
  - `C10`: `src/core/condition.nim`, `src/core/condition_val.nim`, `src/roles/cond_route.nim`, `src/core/graph.nim:293-385`, `src/cli/runner.nim:587-611`.
  - `C11`: `tests/test_cli.nim` deleted (`D`), split into 9 `tests/test_cli_*.nim` files (`5,130`–`15,229` B) + `tests/cli_test_support.nim` (`507` B).
  - `C12`: `src/adapters/{nimagent_ports,nimagent_llm_client,nimagent_tool_provider}.nim`, `tests/test_nimagent_adapters.nim`, documented in `docs/SPEC-ISSUES.md` (`SI-18`).
- `nimagent` availability: `ls -la ~/nimagent /home/nimblue/nimagent` -> `No such file or directory`; `SI-18` intentionally avoids importing/copying proprietary `nimagent` and defines native closure ports in `src/adapters/`.

### 1.2 Offline Verification Commands & Exact Results

| Command | Exit | Summary / Output |
|---|---|---|
| `nimble build` | `0` | Built `bin/nimgraph` and `bin/orch` with `0` Nim warnings |
| `nim c -r --threads:on --path:src/core tests/test_core_standalone.nim` | `1` | `0` warnings; `5/6 [OK]`, `[FAILED] T2` at `tests/test_core_standalone.nim(48, 34): Check failed: ord(high(NodeCategory)) == 6` (`was 7`) |
| `nim c -r --threads:off --path:src/core tests/test_core_standalone.nim` | `1` | `0` warnings; `5/6 [OK]`, same `T2` failure (`ord(high(NodeCategory)) == 7`) |
| `nimble test` | `1` | First 13 suites (`test_accounting`..`test_cli_tool_failure`) all PASS, then aborted on `test_core_standalone.nim` (`T2`); running all 17 remaining suites individually (`test_events`..`test_tools_web`, incl. `test_nimagent_adapters.nim`) passed **17/17** (`0` warnings) |
| `python3 -B tests/ci/check_rules.py` | `1` | `ERROR: C11.3: oversized new file src/core/graph.nim (20641 B)` |
| `python3 -B tests/ci/check_rules.py --self-test` | `1` | `SELF-TEST FAILED: clean baseline errors: ['C11.3: oversized new file src/core/graph.nim (20641 B)']` |
| `python3 -B tests/e2e/run_e2e.py --bin bin/orch --tier all` | `0` | `Summary: 122/122 passed, 0 failed in 1.402s` |
| `python3 -B tests/e2e/run_phase2_e2e.py --bin bin/orch --clause VER,C1,C2,C4,C5,C6,C7,C8,C9,C10,T3,T4 -v` | `1` | `Summary: 103/126 passed, 23 failed in 11.783s` |
| `python3 -B tests/e2e/run_phase2_e2e.py --bin bin/orch --clause C3,C11,C12 -v` | `1` | `Summary: 16/30 passed, 14 failed in 283.577s` (includes `T2-P2-C12-03` running `nim c -r -d:nimgraphNimagent tests/test_nimagent_adapters.nim` PASS) |
| **Combined Phase 2 E2E** | `1` | **119/156 passed, 37 failed** |

### 1.3 File Sizes (`wc -c`, Files > `20,480` B in `src/` and `tests/`)
- **Non-legacy violation (`check_rules.py` FAIL)**: `src/core/graph.nim`: **`20,641` B** (`+161` B over `20,480` B).
- **Required splits per `C11.1` / `C11.2` / `T1-P2-C11-01` (currently FAIL)**:
  - `src/cli/runner.nim`: **`78,012` B** (must be `<= 20,480` B).
  - `src/roles/factories.nim`: **`58,614` B** (must be `<= 20,480` B).
- **Oversized legacy files missing `"C11.3"` / `"justification"` in top 10 lines (`T1-P2-C11-01` FAIL)**:
  - `src/` (11 files): `src/core/runtime.nim` (`83,068` B), `src/core/types.nim` (`26,311` B), `src/cli/control.nim` (`25,723` B), `src/motifs/motifs.nim` (`35,230` B), `src/llm/openai_compat.nim` (`24,612` B), `src/llm/replay.nim` (`20,584` B), `src/llm/gemini.nim` (`20,506` B), `src/tools/web_tools.nim` (`38,113` B), `src/tools/doc_tools.nim` (`35,053` B), `src/tools/sql_tools.nim` (`28,237` B), `src/tools/dev_tools.nim` (`24,405` B).
  - `tests/` (4 files): `tests/test_roles.nim` (`66,906` B), `tests/test_llm.nim` (`60,673` B), `tests/test_core_standalone.nim` (`50,115` B), `tests/test_tier5_hardening.nim` (`22,240` B).

---

## 2. Logic Chain — Complete Inventory of Remaining Defects & Gaps

### Group A — Core Standalone & `C-VER-1.2` Regressions (Blocking `nimble test`, `C3`, `C11`, `C12`, `VER`)
1. **`tests/test_core_standalone.nim:48` (`T2`)**: Still checks `ord(high(NodeCategory)) == 6`, whereas `C9.1`/`C-VER-1.2`/`SI-10` added `ncHuman = "human"` (`ord == 7`). Also `coreFiles` (`lines 7-26`) omits `condition.nim`, `condition_val.nim`, and `human.nim` from `T1` static audit. Causes `test_core_standalone` (`--threads:on` & `--threads:off`), `nimble test`, `T1-P2-C3-04`, `T1-P2-C11-02`, and `T1-P2-C12-01` to fail.
2. **`T2-P2-VER-02` (`C-VER-1.2` `1.0` `ncHuman` rejection)**: `src/core/graph.nim:225` (`nodeDefFromJson`), `src/core/validate.nim:150-177`, and `src/cli/runner.nim:409` (`normalizeGraphJson`) allow `NodeCategory.ncHuman` inside `"schemaVersion": "1.0"` graphs (`orch validate` exited `0` on `downgraded_human_1_0`). Per `C-VER-1.2` / `SI-10`, `"1.0"` graphs must reject `ncHuman` fail-closed (`ekVersion`/`ekValidation`).

### Group B — `C2` Lease / Clock Regressions (`4` `C2` tests + `T3-P2-05,06,07`, `T4-P2-02`)
3. **CLI uses deterministic counter `defaultClock()` instead of wall-clock / `--clock-offset-ms` (`src/cli/runner.nim:1380`, `src/cli/control.nim`)**:
   - `defaultClock()` (`src/core/runtime.nim:79-86`) increments `tick` from `0` on every `orch` invocation. Thus across separate CLI processes (`T1-P2-C2-03`, `T2-P2-C2-02`) or within a single process sleeping 350ms (`T2-P2-C2-03`, TTL=100ms), `nowMs` never reflects elapsed real time (`std/times`) and `--clock-offset-ms` / `--clock-advance-ms` does not exist in `control.nim` (failing `T3-P2-05`, `T3-P2-07`, `T4-P2-02`).
4. **Lease acquired on `ncStart` (`T1-P2-C2-04`)**:
   - `src/core/runtime.nim:1325` skips lease acquisition for `ncHuman`, but still acquires a Store lease for `ncStart` (and `ncEnd`), violating `C2.1` ("Avant tout effet externe (appel LLM, appel d'outil à effet, publication)..."). `T1-P2-C2-04` inspects the first lease file in `--store-dir` and asserts `activationId.nodeId == "worker"`, failing on `nodeId == "start"`.

### Group C — `C4` `"1.0"` Checkpoint Compatibility (`T4-P2-06`)
5. **Empty `channelStates: {}` in `"1.0"` Checkpoint (`src/core/resume.nim:225-229`, `src/core/runtime.nim:629`)**:
   - `T4-P2-06` resumes `examples/spec/01_sequential.json` from `ckpt_v10_legacy` (`schemaVersion: "1.0"`, `channelStates: {}`). `validateResumeCheckpoint` (`resume.nim:225`) unconditionally requires `cp.channelStates.hasKey("router")` and fails with `Checkpoint channelStates missing 'router'`, and `runtime.nim:629` indexes `cp.channelStates["router"]` directly. Only `"1.1"` checkpoints should require `"router"`; `"1.0"` checkpoints with `{}` should restore cleanly (`SI-12`, `AC4.3`).

### Group D — `C11` Oversized Module Split & `C11.3` (`check_rules.py`, `T1-P2-C3-01,03`, `T1-P2-C11-01`, `T4-P2-07`)
6. **`src/core/graph.nim` is `20,641` B (> `20,480` B)** without `LEGACY_OVERSIZED` exemption, breaking `check_rules.py`, `--self-test`, `T1-P2-C3-01`, `T1-P2-C3-03`, and `T4-P2-07`.
7. **`src/cli/runner.nim` (`78,012` B) and `src/roles/factories.nim` (`58,614` B) are still unsplit** (`C11.1`, `C11.2`, `T1-P2-C11-01`).
8. **15 legacy oversized `.nim` files lack a `"C11.3"` / `"justification"` comment in their first 10 lines** (`T1-P2-C11-01` fails on `src/cli/control.nim` and the other 14 listed in §1.3). Also note `tests/ci/check_rules.py:305` currently exempts `LEGACY_OVERSIZED` unconditionally without checking for that header comment (worth checking against `T2-P2-C11-02`, which strips `C11.3` from `runtime.nim` and expects `check_rules.py` to fail `C11.3` — it only passed because `runtime.nim` happened to have no header or wait: `T2-P2-C11-02` only passed because `check_rules.py` failed on `graph.nim`! Once `graph.nim` is fixed, `T2-P2-C11-02` WILL FAIL unless `check_rules.py` enforces `"C11.3"`/`"justification"` on `LEGACY_OVERSIZED` files too!).

### Group E — `C12` CLI Wiring (`9` `C12` tests + `T3-P2-18`, `T4-P2-08`)
9. **`src/cli/` has no `-d:nimgraphNimagent` or `--adapter` / `--nimagent-adapter` / `--nimagent` wiring** (`SI-18(e)`):
   - `phase2_c12_nimagent.py` compiles `src/cli/orch.nim` with `-d:nimgraphNimagent` and expects `--adapter nimagent` (or `--nimagent-adapter nimagent` / `--nimagent`) plus `--host-confirm` in `orch run --help`. Because `src/cli/control.nim` and `src/cli/runner.nim` do not wire `src/adapters/` under `when defined(nimgraphNimagent)`, `T1-P2-C12-02..05`, `T2-P2-C12-01,02,04,05`, `T3-P2-18`, and `T4-P2-08` all fail in `detect_cli_flag`. Note also `SI-18(b)`/`(c)`: `ncTool` currently wraps adapter denial `meta.errorCode` inside `errToolFailed` (`meta.meta.errorCode`) — verify whether `T2-P2-C12-01,02` accept `extract_error_records` on that or need `meta.errorCode` surfaced.

### Group F — `C9` / `C4` / `C5` / `C8` CLI & E2E Calibration Items (`T2-P2-C5-05`, `T2-P2-C8-03`, `T3-P2-03,04,06,08,10,11,16`, `T4-P2-03,04`)
10. **Human input file format (`T3-P2-03`, `T3-P2-10`, `T3-P2-16`, `T4-P2-03`)**: `phase2_t3_t4_scenarios.py` writes raw payload JSON (`{"approved": True, ...}`) to `h.json` when resuming a paused checkpoint with `--human-input`, whereas `src/cli/m10_helpers.nim:47-54` (`loadHumanInputFile`) strictly requires `{"schemaVersion": "1.1", "runId": ..., "nodeId": ..., "payload": ...}` (unlike `phase2_c9_c10_human_conditions.py:58` which wraps it). Decision needed: either support `T3`/`T4` raw-payload wrapper binding to the resumed checkpoint's waiting `ncHuman` node (`runId` + single waiting `ncHuman` `nodeId`) or update `T3`/`T4` fixtures (note: raw payload without `schemaVersion` conflicts with `I2` unless treated as CLI `--human-input` convenience bound to `(runId, waitingNodeId)` — check `I2` carefully!).
11. **`--inject-fault` / `--fault-inject` parameterized forms (`T3-P2-05,06,07,08`, `T4-P2-02,04`)**:
    - `src/cli/control.nim:493-500` only permits `:nodeId` suffixes for fragility points (`pre_barrier`..`post_publish`), rejecting `post_send_timeout:ext_call` (`T3-P2-08`), `post_send_timeout:ext_effect` (`T4-P2-04`), `slow_provider:300` (`T3-P2-06`), and `stale_publish:epoch=1` (`T3-P2-05,07`, `T4-P2-02`), and `m8_helpers.nim` / `runner.nim` does not implement `slow_provider:<ms>` or `stale_publish:epoch=<N>`.
12. **`T2-P2-C5-05` (`--max-budget-eur 0.0015` pre-send `transport_retry`)**:
    - Verified via `explorer_c5_05` + live failure: `makeCliEstimateMicroUsd` (`m8_helpers.nim:143`) returns `1320` micro-USD (missing `req.tools` & rendered prompt vs `1609` in `factories.nim`) and should be unified with `makeRoleEstimateMicroUsd` (`accounting_bridge.nim:294`, adding `tools` + rendered prompt); additionally, per `C5.4`, `releaseBeforeSend` frees attempt 0 before attempt 1 (`1609 <= 1650`), so `T2-P2-C5-05`'s `0.0015` EUR fixture (`tests/e2e/cases/phase2_c5_c6_accounting_events.py:285`) needs `Final_Milestone` E2E reconciliation (e.g., tighter cap `< 1609` micro-USD or post-send/multi-attempt fixture) alongside `T2-P2-C8-03` (`--max-budget-eur 0.02` -> `22,000` micro-USD > `18,527` peak -> `0.0167` EUR).
13. **`T3-P2-04` (`g_c1_c10`) & `T3-P2-11` (`g_c5_c6_budget`)**:
    - `T3-P2-04`: Fixture `g_c1_c10` writes `llm_eval` output to `eval_out` while `router_gate` conditions inspect `score` (which stays at default `0`).
    - `T3-P2-11`: Under `--max-budget-eur 0.00003` (`33` micro-USD), `reserve` fails immediately on all 3 branches (`ekBudget`), and `emitAcct` (`src/core/events.nim:356`) returns early before emitting `sekAccountingReserve`, so `"reserve"` is absent from `ev.ndjson` (only `errBudgetExceeded` error events exist).

---

## 3. Caveats
- Strictly read-only and strictly offline: no source, test, fixture, or doc files in `/home/nimblue/nimblue/nimgraph` were edited; no live LLM API calls and no `git push` were performed.
- Running `nim c -r` and `nimble test` generated temporary `.gitignore`d executables in `tests/` (`tests/test_core_standalone`, etc.); `git status` shows zero new tracked or untracked source/test files.
- `run_phase2_e2e.py` was executed in two disjoint `--clause` partitions (`126` + `30` = `156` cases) rather than a single `--tier all` invocation to avoid concurrent `~/.cache/nim` races with `nimble test`; totals are additive (`103 + 16 = 119/156`).

---

## 4. Conclusion & Recommended Fix Strategy

### Priority 1 — Close `M9` & Fix Core/Version/Lease/Checkpoint Regressions
1. **`tests/test_core_standalone.nim`**: Update line 48 to `check(ord(high(NodeCategory)) == 7)` (matching `ncHuman`, `C-VER-1.2`/`SI-10`), and add `condition.nim`, `condition_val.nim`, `human.nim` to `coreFiles` (`lines 7-26`).
2. **`C-VER-1.2` `1.0` `ncHuman` guard**: Reject `ncHuman` when `graph.schemaVersion == "1.0"` in `src/core/validate.nim` (or `graph.nim`) and `src/cli/runner.nim` (`T2-P2-VER-02`).
3. **`C2` fixes**:
   - In `src/core/runtime.nim:1325`, skip lease acquisition for `ncStart` and `ncEnd` (no external effect, `C2.1`), acquiring leases only for executable categories (`ncLlm`, `ncTool`, `ncRouter`, `ncMerge`, `ncSubgraph`) (`T1-P2-C2-04`).
   - In `src/cli/` (`control.nim` + `m10_helpers.nim` + `runner.nim`), add `--clock-offset-ms` (and alias `--clock-advance-ms` / `--clock-ms`), and when `--store-dir` or `--clock-offset-ms` is supplied, inject a `Clock` backed by `int64(epochTime() * 1000.0) + offsetMs` (keep `defaultClock()` when `--store-dir` is empty so deterministic `mock` replay stays unaffected) (`T1-P2-C2-03`, `T2-P2-C2-02,03`, `T3-P2-05,07`, `T4-P2-02`).
4. **`C4` `"1.0"` checkpoint `channelStates: {}`**: In `src/core/resume.nim:225` and `src/core/runtime.nim:629`, allow missing `"router"` in `cp.channelStates` when `cp.schemaVersion == "1.0"` (`T4-P2-06`).

### Priority 2 — Complete `M10` (`C11` Splits + `C11.3` Headers + `C12` CLI Wiring)
5. **`C11` & `src/core/graph.nim` (`<= 20,480` B)**:
   - Extract `edgeDefToJson`/`edgeDefFromJson` (or `slotDecl*`+`channelDef*`) out of `src/core/graph.nim` into e.g. `src/core/graph_edges.nim` (re-exported from `graph.nim`, registered in `test_core_standalone.nim`), bringing `graph.nim` well under `20,480` B.
   - Split `src/cli/runner.nim` (`78,012` B) into `<= 20,480` B modules: e.g. `src/cli/graph_norm.nim`, `src/cli/roles_secrets.nim`, `src/cli/trace_cli.nim`, `src/cli/replay_cli.nim`, and slim `src/cli/runner.nim` (also deduplicating `makeCliEstimateMicroUsd` into `roles/accounting_bridge.nim`).
   - Split `src/roles/factories.nim` (`58,614` B) per `C11.2` into `src/roles/factory_common.nim`, `src/roles/llm_factory.nim`, `src/roles/tool_factory.nim`, `src/roles/router_factory.nim`, `src/roles/merge_factory.nim`, `src/roles/subgraph_factory.nim`, with `src/roles/factories.nim` as thin registry/re-export facade (`<= 20,480` B each), plus dedicated test coverage.
   - Add `# C11.3 justification: ...` headers in top 10 lines of all 15 `LEGACY_OVERSIZED` `.nim` files (11 in `src/`, 4 in `tests/`), AND update `tests/ci/check_rules.py:305` so `LEGACY_OVERSIZED` `.nim` files also require the `C11.3` header (`T2-P2-C11-02`).
6. **`C12` CLI wiring (`-d:nimgraphNimagent`)**:
   - Under `when defined(nimgraphNimagent):` in `src/cli/control.nim` and `src/cli/runner.nim` (or a new `src/cli/nimagent_cli.nim` `<= 20 KB`), expose `--adapter` (`nimagent`) / `--nimagent-adapter`, wire offline test-double/host-hooked `newNimagentLlmClient` and `newNimagentToolProvider` using `--host-confirm` and `AccountingSink`, and emit `ekBudget`/`mkError` without exceptions (`C12.1`–`C12.6`, `SI-18`). Keep default `nimble build` 100% adapter-free (`C12.6`).

### Priority 3 — `Final_Milestone` Reconciliation (`C5`, `C8`, `T3`, `T4`, `run_e2e.py` Integration)
7. Reconcile `ControlSpec` `--inject-fault` parameterized values (`post_send_timeout:<nodeId>`, `slow_provider:<ms>`, `stale_publish:epoch=<N>`), `makeCliEstimateMicroUsd` (`req.tools` + rendered prompt), and `T2-P2-C5-05`, `T2-P2-C8-03`, `T3-P2-03,04,10,11,16`, `T4-P2-03` fixture/spec expectations (`TEST_READY.md` §3 & `Final_Milestone` gate), then wire `cases/phase2_*.py` into `tests/e2e/run_e2e.py` `tier=all` (`278/278`), run Tier 5 hardening, and run the whole-project Forensic Audit.

---

## 5. Verification Method
Run strictly offline in `/home/nimblue/nimblue/nimgraph`:
1. `python3 -B tests/ci/check_rules.py && python3 -B tests/ci/check_rules.py --self-test`
2. `nimble build -y --offline` (must emit `0` warnings)
3. `nim c -f -r --threads:on --path:src/core tests/test_core_standalone.nim && nim c -f -r --threads:off --path:src/core tests/test_core_standalone.nim`
4. `nimble test --offline`
5. `nim c -r -d:nimgraphNimagent --path:src tests/test_nimagent_adapters.nim`
6. `python3 -B tests/e2e/run_e2e.py --bin bin/orch --tier all` (`122/122`)
7. `python3 -B tests/e2e/run_phase2_e2e.py --bin bin/orch --tier all -v` (`156/156`)
