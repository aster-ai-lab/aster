# Issue #359 — 后台子 Agent 失败/取消后同一会话反复 `tool_effect_unresolved`

## 状态：Complete（Core 修复 + hermetic 回归；待随 CLI/ACP 新版本发布验收）

环境：macOS arm64，Rust 1.97.1，基线 `302e2f3c6`（已推送 `main`，未进入任何 tag）。

## 报告证据与根因

报告人（CharlieZiChen）在 2026-11-30 补充的原会话 `fd57b76a-…` 记录确认：四个后台子 Agent 终态为两 `failed`、两 `cancelled`；四个子会话日志均无 `turn.complete`，父会话全量日志 `subagent.settled` 为 0；第 3–12 轮连续十次报同一组 4 个 `workspace-child:task-…` 义务；版本 `aster 0.4.4 (daec1ade0)` / `aster-acp 9.3.4`。

源码对照确认两处共享根因（`crates/code/core/src/tools/task/background_settlement.rs`）：

1. `retain()` 在写入 `subagent.settled` 前要求子会话日志最后一条必须是 `turn.complete`。失败/取消的子 Agent 只有在**零工作区效果**时才会写入 `turn.complete`（`fact_control::turn_facts.rs::retain_failed_child_effect_closure`），一旦子 Agent 在失败前写过文件，`retain()` 直接 `ensure!` 失败，不写 `subagent.settled`。
2. `start()` 的 background-admission 路径在子执行 `Err` 时先 `execution.map_err(..)?` 返回，**根本不调用** `retain()` 与 `workspace_child.settle_paths()`；`WorkspaceChildGuard` drop 时把 slot 标为 `abandoned`，但没有任何路径补写结算事实。

`fact_control/receipts.rs` 的 fold 只在 `subagent.settled` 证据完整（绑定匹配、`effects.completeness == Complete`、`unresolved_external_operations` 为空、路径集合一致）时才 `debt.unresolved.remove("workspace-child:<id>")`。没有这条事实，义务永久保留，`ToolEffectUnresolved::from_ledger` 在每一轮 completion gate 开头 fail-closed → 同一会话每轮 `tool_effect_unresolved`，唯一出口是 `/new`。

`302e2f3c6` 引入的 `CompletionPolicy::Advisory` 明确把 `ToolEffectUnresolved` 保留为不可放宽的运行时安全护栏，因此不是本 Issue 的修复。

## 修复

- `retain()`：改为要求子日志**非空**（子 Agent 确实运行过），并记录 `child_terminal`：最后一条为 `turn.complete` → `"complete"`，否则 → `"interrupted"`。每个调用点都在子 future 返回**之后**才调用 `retain()`，所以无 `turn.complete` 的日志只可能是已停止写入的失败/取消子 Agent。父级需要结算的是子 Agent 的**外部可观测工作区增量**，不是子 Agent 自己的账本闭合。
- `start()`：子执行失败时仍执行 `observe_workspace_child_settlement` → `retain` → `settle_paths`；`retain` 失败时与原执行错误合并上报（`background execution failed: …; background settlement retention failed: …`），并保持 slot 未结算（fail-closed 不变）。
- 新增 `#[cfg(test)] fact_control::unresolved_obligations()` 供回归断言精确义务键；非测试构建无新导出。

安全边界不变：
- 子日志为空（子 Agent 从未运行）仍拒绝结算。
- 观测 `Incomplete`（IO 错误、预算超限）仍不结算，义务保留。
- 绑定身份校验（`parent_key` / `task_id` / `child_session_id`）、`child_log_cut` 完整性、路径集合一致性校验均未改动。
- 子 Agent 的写入进入父级账本后成为普通 mutation：`Advisory` 下关闭为诚实的 `Unverified{effect_digest}`；`ContractEnforced`、Goal、`verification_contracts` 下仍要求绑定验证或 waiver，否则拒绝。不伪造 `Verified`。
- 不新增 `reconcile_tool_effects` 或任何普通 waiver 放行路径。

## 实际验证

```sh
test -f crates/code/core/src/agent_api/tests/background_subagent.rs && \
cargo test --locked -p aster-core --lib background_child_failure_settles_only_proven_effect_free_calls -- --nocapture
```

结果：**1 passed**。该测试遍历四组（`ReadThenError`/ContractEnforced、`InitialError`/ContractEnforced、`WriteThenError`/ContractEnforced、`WriteThenError`/Advisory），逐项断言：

- 四组均写入 `subagent.settled`，`task_id` 与子任务一致，`child_log_cut` 等于子日志 `cut_log`。
- 零效果组 `child_terminal == "complete"`，子日志末尾为 `turn.complete{child_execution_failed: true}`，`effects.changes == []`；父回合完成 `BETA`，`has_unsettled_effects == false`。
- `WriteThenError` 组 `child.txt == "CHILD"` 保留，子日志**无** `turn.complete`，`child_terminal == "interrupted"`，`effects.changes.len() == 1`。
- 四组父级 `unresolved_obligations` 均**不**含 `workspace-child:<task_id>`（修复前 `WriteThenError` 组必含）。
- `WriteThenError`/Advisory（即 TUI/Desktop 交互默认）：父回合完成 `BETA`，父 `turn.complete.terminal == "unverified"`，`has_unsettled_effects == false`。这是 #359 用户期望的“可以继续工作”。
- `WriteThenError`/ContractEnforced：父回合仍 `Err`，`unsettled_mutation_paths` 含 `child.txt`——失败原因从“永久不可结算的子义务”变为“普通未验证 mutation”，诚实且可按既有契约处理。

```sh
cargo test --locked -p aster-core --lib -- \
  background_subagent::background_child_failure_settles_only_proven_effect_free_calls \
  background_subagent::background_cancellation_persists_terminal_without_new_usage \
  background_subagent::completed_background_child_settles_before_parent_terminal_and_saves_usage \
  background_subagent::background_child_survives_parent_answer_and_followup \
  background_subagent::rejected_session_background_launch_has_no_running_row_or_canceller \
  fact_control::turn_facts fact_control::receipts harness_loop::tests --test-threads=1
```

结果：**174 passed / 0 failed**。

```sh
cargo test --locked -p aster-acp --lib -- host_context::tests session_setup_tests agent::permission_state_tests --test-threads=1
```

结果：**42 passed / 0 failed**。

```sh
cargo fmt --all -- --check
cargo clippy --locked -p aster-core --all-targets --no-deps
```

均退出 0；clippy 无新增警告（`unresolved_obligations` 已 `#[cfg(test)]`）。

## 既有失败（非本次引入）

`agent_api::tests::background_subagent::live_background_does_not_forgive_another_prepared_invocation` 在**干净 `302e2f3c6`**（撤回本次补丁后复测）与本次修复后同样失败于同一断言 `result.is_err()`：测试向父日志注入一条伪造的 `tool.prepared`，期望父回合 fail-closed，但实际回合成功。这是 `302e2f3c6`（Advisory 策略 / `PriorVerificationPending` 降级条件放宽）引入的回归，和本 Issue 的 `workspace-child` 义务无关。未修改或跳过该测试；需单独处理。

## Explicitly not claimed

- 没有宣称 #359 在已发布版本中修复：当前最新 CLI/ACP 为 0.4.4 / 9.3.4，本修复需随下一个 CLI/ACP 版本发布并由 TUI 真实会话复验。
- 没有重放报告人的原始会话 `fd57b76a-…`；验证使用 hermetic 脚本化子 Agent 场景。
- 没有改变 `ContractEnforced` 下子写入的验证要求，没有新增后台任务取消时对独立进程组子孙的清理（见 #331 边界）。
- 没有运行 Windows/Linux 原生测试或完整 workspace 测试。
- 没有提交、推送、评论或关闭 Issue。
