# Completion Policy First-Principles Architecture & E2E Verification

## 状态：Passed（Core + ACP + Pager + 真实配对二进制 TUI/ACP E2E 全量通过）

## 根因与架构修复

### 根因
Aster 此前将两件正交的事情硬耦合进了同一个 fail-closed 开关：
1. **运行时完整性安全护栏**（`ToolEffectUnresolved`、`observation_incomplete`、未观测后台子任务、未关闭外部观测）；
2. **契约验证门禁**（要求每次工作区改动都必须绑定 `Passed` 验证报告或 host waiver，否则直接把普通交互回合判成 `Turn failed: completion gate` 并诱导模型执行 `test -f ...`）。

在普通交互式聊天（CLI/TUI、桌面会话、YOLO 模式）下，没有任何用户或宿主声明验证契约；再加上共享工作区的并发外部写入或前一回合残留未验证账本（`owned_worker.rs` 此前要求 `result.tool_calls_count == 0` 才降级为 `PriorVerificationPending`，导致只读检查调用 `read`/`grep`/`git` 时被误判为新写入报错），导致完成门禁报错反复出现且无法靠特例补丁根除。

### 第一性原理修复
1. **闭集 `CompletionPolicy`（[harness_loop.rs](../../../../crates/code/core/src/harness_loop.rs)）**：
   - 新增闭集 `CompletionPolicy::{ContractEnforced, Advisory}`（默认 `ContractEnforced`，保证 `aster-core` 直接库调用、Goal、Unattended、声明 `verification_contracts`、`knowledge_compile` 全部 fail-closed）。
   - ACP 普通交互会话（无 `verification_contracts`、非 unattended、非 `knowledge_compile`、非活跃 Goal、未显式设置 `_meta.asterHost.completionPolicy: "contract_enforced"`）默认使用 `Advisory`（[agent.rs](../../../../crates/code/acp/src/agent.rs)、[session_open.rs](../../../../crates/code/acp/src/agent/session_open.rs)、[host_context.rs](../../../../crates/code/acp/src/host_context.rs)）。注意：默认交互式 `work_policy`（`engineering-v4`）是工程指导策略而非验证契约，不再误将交互会话强制回 `ContractEnforced`。
   - 活跃 Goal（`goal_active || goal_tick.is_some()` / `goal_attestation.is_some() || goal_tick.is_some()`）与声明的 `verification_contracts` 在 `session_builder.rs`、`fact_control.rs`、`turn_outcome.rs`、`harness_loop.rs` 多层强制升级为 `ContractEnforced`。
2. **诚实的非失败终态 `CompletionTerminal::Unverified { effect_digest }`（[harness_loop.rs](../../../../crates/code/core/src/harness_loop.rs)）**：
   - 保持 `harness_loop` 作为 `CompletionGate::Allow` 的唯一权威（`completion_authority` 守卫通过）。
   - 在 `Advisory && contracts.is_empty()` 下：先严格检查所有运行时安全护栏（`ToolEffectUnresolved`、`external_observation`、`has_open_children`、`observation_incomplete`），再检查 `is_empty` → `Narrative`、`waivers` → `Waived`、`reports` → `Verified`；仅当改动已观测稳定但未绑定验证报告时返回 `Allow(CompletionTerminal::Unverified { effect_digest })`。
   - 绝不伪造 `Verified`，绝不向模型注入 `Next step: run one bash command ... test -f`，并在 `fact_control/turn_facts.rs` 落盘 `turn.complete`（`"terminal": "unverified"`），使下一回合从干净账本开始。
   - 端到端贯穿 `aster/turn/outcome`（[turn.rs](../../../../crates/code/acp/src/agent/turn.rs)）与 TUI `TurnTerminal::Unverified`（[turn_completion.rs](../../../../crates/terminal/crates/codegen/aster-pager/src/app/turn_completion.rs)），`behavior_acceptance/report.rs` 拒绝把 `Unverified` 当成 `delivery_accepted`。
3. **修复 `ContractEnforced` 下的只读检查误报（[owned_worker.rs](../../../../crates/code/core/src/agent_api/conversation_runtime/owned_worker.rs)）**：
   - 移除 `PriorVerificationPending` 降级条件中不合理的 `result.tool_calls_count == 0` 限制；只要非 Goal 回合产生回复且最终 `UnverifiedMutation.digest == prior_mutation_digest`（加密摘要完全未变，说明零新改动，即便执行了 `read`/`grep`/`glob`/`git` 只读工具），即准确归类为 `PriorVerificationPending` 而非新改动 `Turn failed`。
4. **委派子代理策略传播（[child_run.rs](../../../../crates/code/core/src/child_run.rs)、[capabilities.rs](../../../../crates/code/core/src/agent_api/capabilities.rs)、[workflow_facade.rs](../../../../crates/code/core/src/agent_api/workflow_facade.rs)）**：
   - `ChildRunContext` 显式携带并向子 `AgentConfig` 传播 `completion_policy`。

## 运行环境与配对二进制

- **Host**: macOS `27.2.1` (`Darwin arm64`)
- **Toolchain**: `rustc 1.97.1 (8bab26f4f 2026-07-14)`, `cargo 1.97.1 (c980f4866 2026-06-30)`
- **Build command**:
  ```sh
  cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
  ```
- **Paired build ID**: `aster-cli-pair-v1:deba3f988de339700a1cd20979557eb4d3b5d7fa:aarch64-apple-darwin`（`aster` 与 `aster-acp` 完全匹配）
- **SHA-256**:
  - `target/debug/aster`: `95411136326838acd564bd65c7bcc6c9eaeb132b28e61e27e8575a8f94a0c04d`
  - `target/debug/aster-acp`: `b35b87b8559b814cca164324fc5c6dd906a8d8ab2c71431b527d25c8efe1183a`

## 实际验证命令与结果

### 1. Core / ACP / Pager 单元测试与 Core 集成测试
```sh
cargo test --locked -p aster-core --lib -- harness_loop::tests:: child_run::tests::delegated_child_inherits_parent_completion_policy final_delivery:: advisory_session_upgrades_to_contract_enforced_when_goal_is_active
cargo test --locked -p aster-core --test completion_authority
cargo test --locked -p aster-acp --lib -- host_context::tests:: session_setup_tests::verification_contracts_for_workspace
cargo test --locked -p aster-pager --lib turn_completion::tests::
```
- `aster-core --lib`（定向 51 项，含 `advisory_delivery_closes_unverified_honestly_and_clears_next_turn_debt`、`advisory_policy_upgrades_to_contract_enforced_when_verification_contract_declared`、`advisory_session_upgrades_to_contract_enforced_when_goal_is_active`、`delegated_child_inherits_parent_completion_policy`、`completion_policy_closed_set_round_trips_and_rejects_unknown`、`advisory_policy_closes_settled_unverified_mutations_honestly_without_weakening_hazards`）：**51 passed; 0 failed**
- `aster-core --test completion_authority`：**2 passed; 0 failed**
- `aster-acp --lib`（`host_context::tests::` + `session_setup_tests::verification_contracts_for_workspace`）：**15 passed; 0 failed**
- `aster-pager --lib turn_completion::tests::`：**43 passed; 0 failed**

### 2. 全量 `aster-acp --lib` 回归
```sh
cargo test --locked -p aster-acp --lib
cargo test --locked -p aster-acp --lib agent::goal_tests::turn_1_session_title_overlaps_concurrently_and_cancels_on_failure
```
- 全量并行运行：**570 passed; 1 failed; 10 ignored**（唯一失败为并行负载下的时序阈值测试 `turn_1_session_title_overlaps_concurrently_and_cancels_on_failure`，759.26ms vs <650ms）
- 单独重跑 `turn_1_session_title_overlaps_concurrently_and_cancels_on_failure`：**1 passed; 0 failed (0.55s)**

### 3. 真实 ACP 与 PTY TUI 端到端验证（使用本检出新编译的配对 `aster` + `aster-acp`）
```sh
cargo test --locked -p aster-acp --test v912_seam -- --test-threads=1 --nocapture
ASTER_TUI_BIN="$PWD/target/debug/aster" ASTER_ACP_BIN="$PWD/target/debug/aster-acp" \
  cargo test --locked -p aster-acp --test boundary_e2e -- --skip e_bash --skip e_worktree --test-threads=1 --nocapture
ASTER_TUI_BIN="$PWD/target/debug/aster" ASTER_ACP_BIN="$PWD/target/debug/aster-acp" \
  cargo test --locked -p aster-acp --test shipped_tui_e2e -- --test-threads=1 --nocapture
```
- `v912_seam`：**13 passed; 0 failed; 1 ignored**
  - `v912_interactive_yolo_write_closes_honestly_as_unverified`：通过（`terminal=unverified`，无 `test -f` 注入，后续只读审计以 `narrative` 收口）
  - `v912_interactive_readonly_inspection_survives_concurrent_foreign_write`：通过（复现截图同构场景：YOLO 只读巡检遭遇外部并发写入 `kcontrol/tests/maas_releases.rs`，不再报 `Turn failed: completion gate`）
  - `v912_strict_prior_debt_allows_readonly_tool_inspection`：通过（`contract_enforced` 下历史未验证债务叠加只读 `read` 工具巡检返回 `prior_verification_pending`）
  - `v912_completion_gate_keeps_path` / `v912_readonly_git_parallel_commit_opens_the_gate` / `v912_disk_attested_html_edit_needs_no_bash_or_permission`：全部通过
- `boundary_e2e`（不含本机 Bash 沙箱超时受限的 `e_bash`/`e_worktree`）：**10 passed; 0 failed**
  - 新增真实 PTY TUI 用例 `t_interactive_write_completes_without_completion_gate_error`：通过（真实 `aster` TUI 交互写入不触发 `Turn failed: completion gate`，后续只读回合干净完成）
  - `t_prior_verification_pending`（带显式 ACL `verification_contracts`）与 `e_edit`（带 `contract_enforced`）：均通过
- `shipped_tui_e2e`：**48 passed; 0 failed; 2 ignored**（覆盖真实 PTY 启动、恢复、`/yolo`、权限确认/拒绝/取消、prefix fork、sidecar 崩溃自愈、流中断自愈、批量问答与写入）

### 4. 格式、静态检查与全工作区编译
```sh
cargo fmt --all -- --check
git diff --check
cargo clippy --locked -p aster-core -p aster-acp -p aster-pager --all-targets --no-deps
cargo check --locked --workspace --all-targets
```
- `cargo fmt --all -- --check`：退出 `0`
- `git diff --check`：退出 `0`
- `cargo clippy --locked -p aster-core -p aster-acp -p aster-pager --all-targets --no-deps`：退出 `0`（零新增警告；既有警告保留未改）
- `cargo check --locked --workspace --all-targets`：退出 `0`

## Explicitly not claimed

- 未在本机运行 `boundary_e2e` 的 `e_bash` 与 `e_worktree`（受 macOS 本机沙箱 Bash 超时环境限制，详见 `docs/evidence/code/2026-11-30-issue-344/OUTCOME.md`）。
- 未运行全量 `aster-core` 6000+ 单元测试或 Windows/Linux 原生目标测试（仅在 `Darwin arm64` 验证，跨平台仅保证无平台条件分支回归与 `cargo check --workspace --all-targets` 通过）。
- 未启动 Aster Studio 桌面 GUI 窗口做桌面 E2E（已静态核对 `apps/studio/src-tauri/src/agent_plane/turns.rs` 的 `PromptStop::accept` 仅读取 `/outcome/forced`，对 `"terminal": "unverified"` 天然兼容，且本次未修改 `apps/studio` 子模块）。
- 未对仓库中既有未提交变更做 revert 或 commit；本次未执行 `git commit` 或 `git push`。
