# Terminal-Bench 4.0 Defect Discovery Audit (`aster-acp-v9.5.3` + `local/glimmer-1.5-30b`)

Date: 2027-01-02
Subject: Official published [`aster-acp-v9.5.3`](https://github.com/aster-ai-lab/aster/releases/tag/aster-acp-v9.5.3) (`linux-musl` x86_64 static binary, SHA-256 `d7ab1342e79b4f5578134734091bdac76abf655e59538abdbcd635644cef6214`) evaluated on `terminal-bench/terminal-bench@4.0.0` with local `local/glimmer-1.5-30b` (`http://10.22.36.147:8000/v1`, `max_model_len=131072`).

## Commands Executed

```bash
# Batch 1 (N=1, K=1)
ASTER_ACP_BINARY=/tmp/aster-tb4-audit/bin/aster-acp \
ASTER_CONFIG=/tmp/aster-tb4-audit/tb4.acl \
ASTER_TB_N=1 ASTER_TB_K=1 \
ASTER_TB_INCLUDE_TASK="wal-recovery-ordering,payments-pipeline-fix,legacy-utility-triage" \
  bash scripts/harbor/run_acp_tb.sh -o /tmp/aster-tb4-audit/jobs --job-name tb4-953-batch1

# Batch 2 (N=1, K=1, --timeout-multiplier 2.0)
ASTER_ACP_BINARY=/tmp/aster-tb4-audit/bin/aster-acp \
ASTER_CONFIG=/tmp/aster-tb4-audit/tb4.acl \
ASTER_TB_N=1 ASTER_TB_K=1 \
ASTER_TB_INCLUDE_TASK="payments-pipeline-fix,html-js-filter,interleaved-vigenere" \
  bash scripts/harbor/run_acp_tb.sh -o /tmp/aster-tb4-audit/jobs --job-name tb4-953-batch2 --timeout-multiplier 2.0
```

## Per-Task Execution Matrix

| Task (Domain) | Agent Exit / Outcome | Verifier | Turns / Tool Calls (Ok/Fail) | Host Gate Binds | Key Defects Exposed |
|---|---|---|---|---|---|
| `wal-recovery-ordering` (Storage / WAL) | `exitCode=0`, `end_turn` (810.2s) | `VerifierTimeoutError` (1800s) | 43 turns / 37 tools (32 ok, 5 fail), 866K tok | 1 | D3 (`rm -rf /app/__pycache__`), D4 (`python3 -c`), D6 (`patch` bare `@@`), D8 (`explore` 171.6s) |
| `payments-pipeline-fix` (Distributed / Kafka) | **`exitCode=1`, `-32603 Invalid model summary`** (4416.8s) | **`reward: 1.0` (PASS)** | 140 turns / 134 tools (114 ok, 20 fail), 7.49M tok | 1 | **D1 (P0 auto-compaction crash)**, D4 (`python3 -c` x2), D5 (`/proc/[0-9]*` glob x2), D8 (`explore` 106.8s) |
| `html-js-filter` (Web / XSS Security) | **`exitCode=1`, `-32603 Repeated or excessive host admission digest`** (1156.6s) | `EnvironmentStartTimeoutError` (1200s image pull) | 76 turns / 70 tools (63 ok, 7 fail), 3.06M tok | **5 (crashed)** | **D2 (P0 `host_gate_bound` loop crash)**, D3 (`rm -rf /app/__pycache__`), D4 (`python3 -c` x2) |
| `interleaved-vigenere` (Crypto / Algorithms) | Stopped after bind #5 (82 tools, 88+ usages) | Not run (stopped after proving bind #5 loop) | 88+ turns / 82 tools (68 ok, 12 fail), 2.98M+ tok | **5 (looping)** | **D2 (`host_gate_bound` loop x5)**, D4 (`python3 -c` x4); `fresh_review()` compaction succeeded (64K->21K); 8x stream idle retries recovered cleanly |
| `legacy-utility-triage` (Batch 1) | Did not start (`EnvironmentStartTimeoutError` 1200s Docker pull) | N/A | N/A | N/A | Env/network Docker Hub pull timeout only |

## Confirmed `aster-core` / `aster-acp` Defects (Source-Verified)

### D1 [P0 — Session Crash]: Auto-Compaction Has No Retry or Deterministic Fallback (`Invalid model summary`)
- **Source**: `k/packages/aster_core/compaction.k:70-79`
- **Observed**: In `payments-pipeline-fix` at turn 140 (73 minutes in, `used=101896/128000`), auto-compaction sent a `77,751`-token summarization request that returned `completionTokens=0`. `context::compact()` immediately returned `false` with `"Invalid model summary"`, causing `aster-acp` to fatally abort `session/prompt` with JSON-RPC `-32603` (`exitCode=1`) — even though the agent had already solved the task (`reward: 1.0`).
- **Root Cause**:
  1. `context::compact()` (`compaction.k:75-79`) has neither retry nor deterministic fallback, whereas `context::manual()` (`compaction.k:123`) already implements `deterministic_snapshot` and `admission::fresh_review()` (`admission.k:86-95`) already degrades gracefully by logging `compaction.skipped` and preserving the original transcript.
  2. All 5 validation failures (`calls.len > 0`, `invalid_name`, `refused`, empty `text`, oversized `text`) collapse into one opaque `"Invalid model summary"` string.

### D2 [P0 — Session Crash]: `host_gate_bound` (`unverified_mutation`) Feedback Loop Aborts Session (`Repeated or excessive host admission digest`)
- **Source**: `k/packages/aster_core/admission.k:45-64`, `k/packages/aster_core/admission.k:106-108`, `k/packages/aster_core/effect_log.k:195-201`
- **Observed**:
  - `html-js-filter`: Triggered `host_gate_bound (reason="unverified_mutation")` 5 consecutive times (turns 14, 36, 50, 61, 69) and fatally crashed with JSON-RPC `-32603: Repeated or excessive host admission digest` (`exitCode=1`).
  - `interleaved-vigenere`: Triggered `host_gate_bound (reason="unverified_mutation")` 5 consecutive times (turns 39, 45, 58, 79, and after tool #82).
- **Root Cause**:
  1. Any workspace filesystem mutation — including Python generating `/app/__pycache__` or the agent writing and deleting a temporary verification script (`/app/_check.py`) — records `changes > 0` and resets `log.verified = false`.
  2. Compounded by D4 (`python3 -c` blocked in `--unattended`), the agent cannot run inline read-only verification and is forced to `write` + run + `rm` a temporary script, which mutates the workspace and re-triggers `unverified_mutation`.
  3. When `admission::bind()` hits `totals.binds >= 8` or a repeated `effect_digest`, returning `false` fatally aborts `session/prompt` with `-32603` instead of terminating the turn cleanly with a warning.

### D3 [HIGH — Policy False Positive]: `rm -rf` on Workspace-Internal Absolute Subdirectory Blocked as `catastrophic_operation`
- **Source**: `k/packages/aster_core/shell_risk.k:32-36`, `k/packages/aster_core/shell_risk.k:175-178`
- **Observed**: Reproduced in **2/4 tasks** (`wal-recovery-ordering`, `html-js-filter`):
  - `rm -rf /app/__pycache__ && ls -la /app` -> `catastrophic_operation: rm -rf with a broad or dynamic target... execution_started=false.`
- **Root Cause**: `broad_target(word)` treats every path with `starts_with(word, "/")` as a broad target, and `private_cleanup()` only exempts sibling home paths (`../<home_base>/...`), not static subdirectories of the workspace root (`work = "/app"`). Thus `rm -rf __pycache__` is allowed while `rm -rf /app/__pycache__` is hard-denied.

### D4 [HIGH — Policy Inconsistency & Flag False Positive]: `inline_interpreter` Hard-Denies `python3 -c` in `--unattended`
- **Source**: `k/packages/aster_core/shell_risk.k:181-184`, `k/packages/aster_core/executor.k:192-197`
- **Observed**: **100% hit rate across all 4 executed tasks (9 total denials)**:
  - `wal-recovery-ordering` (1x), `payments-pipeline-fix` (2x), `html-js-filter` (2x), `interleaved-vigenere` (4x, including `python3 -c "import sys; sys.exit(0)"`).
- **Root Cause**:
  1. `executor.k:192-197` forces `hard_denied || run.unattended` for `inline_code`, returning `reason_code=needs_interactive_review; rule=inline_interpreter; retryable=false` in `--unattended` mode where no interactive approver exists, while `python3 - << 'PY'` heredocs are allowed — creating a trivial policy inconsistency that wastes turns and feeds into D2.
  2. `shell_risk.k:181` checks `starts_with(word, "-") && contains(word, 'c')`, which also false-positives on long flags containing `'c'` (e.g., `node --check`, `python3 --check-hash-based-pycs`).

### D5 [HIGH — Policy False Positive]: Read-Only Absolute-Path Globs Blocked as `catastrophic_operation`
- **Source**: `k/packages/aster_core/shell_risk.k:515-520`
- **Observed**: Reproduced **2x** in `payments-pipeline-fix`:
  - `for d in /proc/[0-9]*; do echo -n "$d: "; tr '\0' ' ' < $d/cmdline 2>/dev/null; echo; done`
  - `grep -l verify /proc/[0-9]*/cmdline 2>/dev/null; ...`
  - Both hard-denied with `catastrophic_operation: wildcard may select an option or an external path`.
- **Root Cause**: Because `broad_target()` flags all `/` paths, `local_glob` is `false` for every absolute-path glob (even `/app/*.py` or read-only `/proc/[0-9]*/cmdline`), and `shell_risk.k:518` hard-denies it even in `--unattended` where `boundary.k:112` explicitly exempts external path operands.

### D6 [MEDIUM — Tool Usability]: `patch` Tool Rejects Bare `@@` Context-Only Hunk Headers with Misleading Error
- **Source**: `k/packages/aster_core/patch_text.k:32-42`, `k/packages/aster_core/patch_text.k:85-87`
- **Observed**: In `wal-recovery-ordering`, submitting a unified diff with bare `@@` context-only hunks failed with `"Invalid or overlapping hunk range"`, forcing fallback to 10 separate `edit` calls.
- **Root Cause**: `patchtext::header()` requires `@@ -old,count +new,count @@` and returns `false` for bare `@@`, which `apply()` maps to the misleading `"Invalid or overlapping hunk range"` error.

### D7 [MEDIUM — Telemetry Bug]: `usage_payload()` Unconditionally Hardcodes `"usageIsIncomplete":true` and `"costIsPartial":true`
- **Source**: `k/packages/aster_core/agent.k:1188-1190`
- **Observed**: `agent::usage_payload()` ignores `totals.incomplete` and unconditionally serializes `"costIsPartial":true,...,"usageIsIncomplete":true`.

### D8 [LOW/MEDIUM — Protocol & Efficiency Observations]:
- **`initialize` omits `agentInfo`**: ACP `initialize` returns `agentInfo: null` (`[init] null` in driver logs across all 4 tasks).
- **Auto-spawned `explore` subagent overhead**: In `wal-recovery-ordering` (171.6s, 6 turns, 56,310 tokens) and `payments-pipeline-fix` (106.8s, 6 turns, 26,216 tokens), an internal `explore` subagent ran before parent turn #1 without emitting standard `usage_update` events (`callSequence` jumped to `7`), and the parent agent still immediately ran `ls` + `read` on the same `/app` files.

## Non-Defects / Environmental Findings (Separated Explicitly)
- `write`/`read` refusing `/tmp/...` (`workspace_boundary_escape`): Working as intended per workspace boundary contract.
- `git` returning `Expected a Git workspace root` in non-git `/app` containers: Working as intended.
- `VerifierTimeoutError` (1800s on `wal-recovery-ordering`) and `EnvironmentStartTimeoutError` (1200s Docker Hub pulls on `legacy-utility-triage` and `html-js-filter` verifier): Environmental / network / Rosetta-amd64 emulation overhead, not `aster-acp` defects.
- Intermittent `cacheReadTokens=0` drops (`payments-pipeline-fix` seq 77–104, `interleaved-vigenere` retries): Shared local LLM server (`10.22.36.147:8000`) was concurrently serving other benchmark containers on the host; `aster-acp`'s `retry_state` backoff recovered cleanly across 8 retries in `interleaved-vigenere`.

## Explicitly Not Claimed
- Full 66-task Terminal-Bench 4.0 pass rate is not claimed; this audit executed 4 diverse tasks end-to-end across 4 domains specifically to expose and isolate `aster-acp`/`aster-core` defects.
- No source code fixes were applied or tested in this audit; all code references are read-only root-cause confirmations on the current checkout.
- Native Linux x86_64 host timing is not claimed (containers ran `linux/amd64` images on macOS `arm64` Docker/OrbStack).
