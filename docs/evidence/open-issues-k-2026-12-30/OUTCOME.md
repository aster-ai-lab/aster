# open-issues-k-2026-12-30

## Task

收敛 Aster GitHub 开放 issue 中可以由纯 K core/Desktop ACP 直接修复的高风险路径，保持现有权限边界、效果日志不变量和 DDD 包边界。

## Changes

- `aster_core/policy` and `agent` preserve explicit turn limits and clear refusal progress after a successful watched recovery, including partial observations.
- `aster_core/background` treats a settled process with incomplete workspace observation as recoverable unresolved evidence instead of aborting the run, while retaining the unverified effect state.
- `aster_core/admission` keeps verified history when fresh review inference fails or returns an invalid summary.
- `aster_core/shell_risk` masks ordinary heredoc bodies, keeps shell heredocs conservative, and admits bounded read-only glob and log forms without weakening destructive checks.
- `aster_core/executor` reports an actionable interactive-review denial while remaining fail-closed in unattended mode.
- `aster_core/effect_log` accepts only the narrow legacy `question.answered` to `tool.prepared` cycle window needed for old session replay.
- `aster_core/retrieval` deprioritizes generated trees, excludes known extracted toolchain subtrees, continues scanning after a file would exceed the text budget, and reuses incomplete in-memory catalogs briefly instead of rebuilding on every query.
- K Desktop Codex discovery prefers the bundled macOS executable after explicit configuration and before PATH.
- K Desktop exposes `threads.grouped` and `sidebar.groups.update`, with deterministic Harness -> project -> session grouping and bounded JSONL state in the private Desktop state directory.
- Strict account isolation is opt-in through `--strict-isolation` or `ASTER_STRICT_ISOLATION=1`. It clears account imports, filters credential and account-home environment variables, and propagates the isolation marker to child ACP and tool processes.
- Workspace file tools keep the admitted workspace root in every approval mode. YOLO changes approval interaction only. An absolute path, parent traversal, or symlink that escapes the workspace is refused before execution with guidance to open a common parent directory when multiple projects are needed.

## Workspace boundary policy (#418)

The built-in `ls`, `read`, `search`, `write`, `edit`, and `patch` tools do not gain access to arbitrary host paths in YOLO mode. `aster_core/workspace::resolve_for` always resolves against the admitted workspace after validating the macOS `/var` alias. `aster_core/boundary` reports `workspace_boundary_escape` before execution, and the denial states that YOLO cannot widen scope. The host shell remains a separate host-authority path and is not evidence that built-in file tools may cross this boundary.

## Commands and results

```bash
cd k
K=$(cd .. && python3 scripts/kact/toolchain.py | tail -1)
$K lock --offline
# exit 0 · Dependency graph verified

$K test tests/shell_risk_test.k --offline --build --timeout 120 --json
# exit 0 · 6 passed; 0 failed

$K test tests/core_test.k --offline --build --timeout 120 --json
# exit 0 · 10 passed; 0 failed

$K test tests/turn_safety_test.k --offline --build --timeout 120 --json
# exit 0 · 7 passed; 0 failed

$K test tests/permissions_test.k --offline --build --timeout 120 --json
# exit 0 · 12 passed; 0 failed

$K test tests/session_groups_test.k --offline --build --timeout 120 --json
# exit 0 · 2 passed; 0 failed

$K test tests/admission_test.k --offline --build --timeout 120 --json
# exit 0 · 1 passed; 0 failed

$K test tests/effects_test.k --filter question_answer_keeps_legacy_tool_cycle_only_for_continuation --offline --build --timeout 120 --json
# exit 0 · 1 passed; 0 failed

$K test tests/effects_test.k --filter background_exit_and_failure_evidence --offline --build --timeout 120 --json
# exit 0 · 1 passed; 0 failed

$K test tests/locale_test.k --offline --build --timeout 120 --json
# exit 0 · 1 passed; 0 failed

$K test tests/retrieval_refresh_test.k --filter retrieval_catalog_eligibility --offline --build --timeout 120 --json
# exit 0 · 1 passed; 0 failed

$K test tests/effects_test.k --offline --build --timeout 120 --json
# interrupted after the requested focused work stopped. The earlier run reached 12 passed before two native-link failures with undefined reference to __error

$K test tests/retrieval_refresh_test.k --offline --build --timeout 120 --json
# exit 1 · 1 passed; 3 failed at native link with undefined reference to __error

$K build apps/aster-acp/main.k --offline -o /tmp/aster-acp-k-check --diagnostics json
# exit 1 · native link also lacks Darwin/Apple-specific symbols on this Linux host

git diff --check
# exit 0
```

## Explicitly not claimed

- All GitHub open issues are closed or fully implemented.
- Native ACP/Desktop release builds pass on macOS, Windows, or Kylin Linux.
- Retrieval runtime behavior is verified on this host. Directory-scanning tests are blocked by the current K native linker environment.
- Issue #410's strict isolation path is implemented for new ACP and tool processes. Historical credential deletion and a Desktop settings toggle are not claimed. Issue #411 has no new packaging code in this change, and Kylin native hardware acceptance remains unverified. Issue #434 has the K Host RPC and persistence surface, while a live Desktop UI rendering run is not claimed. #418's fail-closed workspace policy is covered by the K tests and message evidence above. Windows cross-drive behavior remains unverified.
- GitHub issue state, pull request state, commit, push, or release publication.
