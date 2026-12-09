# 会话中断与恢复续查

在 `522ae9c01f7f3e16bc73c6d33e856466d807d641` 当前 checkout 上复查会话中断。主机是 macOS 27.2.1 ARM64，固定工具链 Rust 1.97.1。最终 `aster` 和 `aster-acp` 都报告 `aster-cli-pair-v1:72d4579fc7de14c592b58cbbaa186b44d883f91e:aarch64-apple-darwin`。构建前后的变更源码 SHA-256 清单相同。复放使用独立测试会话、工作区和本机模型夹具。 [上轮基线](../2026-12-03-session-deadlock-closeout/OUTCOME.md) · [旧配对与中间候选回执](before.json) · [最终回执和二进制摘要](after.json) · [源码摘要](source.sha256)

| 复现条件 | 修改和最终配对的实测结果 |
| --- | --- |
| 回合结束 RPC、完成通知与首条补查响应均丢失 | 旧版 14 秒内只补查一次，续写未发生。现在按会话与 prompt ID 重试，单个回合允许三次补查超时。正常结束和取消两条 108×30 PTY 复放均在后续补查收到精确终态，同一会话的原写入和续写各一次，原 RPC 迟到也未打断下一轮。三次响应全丢时显示超时提示，等待中的提示未发送。另一次全丢复放按原会话 ID 冷开，之后写入一次，原操作没有重放。 |
| 重连时另一个标签页的 `session/load` 回复被扣留 | 旧版共享等待约 90 秒，前台回复已到也无法继续。若先卡住当前标签页，健康的后台标签页收不到加载请求。现在每页各有 30 秒加载期限。ACP 目录核验仍串行，每个恢复请求最多等 10 秒取得目录许可。两种卡住顺序均完成健康页加载和续写，历史中的原提示和回复各显示一次。超时页保留历史与待发队列，迟到的原回复和回放均被忽略。另在 PTY 输入期间集中送达回放与响应，原历史仍显示一次。 |
| ACP 运行中包含工具操作，只关闭 stdout 接收端，stdin 保持开放 | 旧版超过 4.15 秒仍存活，并发生迟到写入。最终 ACP 在 669 毫秒内退出，写入完整且与调用身份绑定的取消回执，冷开原会话新增 0 次模型调用，后续写入一次。无效 ACL 的启动应答器使用相同输出监控，stdout 断开后约 570 毫秒退出。另实测普通 EOF、阻塞输出及输入饱和、收到取消但对端保持 stdin，以及 4,194,353 字节 Unicode 响应在 5.654 秒慢读后正常完成。 |
| 重载或切换模型等待原会话的收尾钩子 | 旧版占住全局会话映射锁，另一会话的状态查询和取消一同等待。现在只锁定目标会话的替换。两条复放都在钩子仍等待时返回另一会话的状态和取消回执。目标会话在替换中会告知冲突的改模式和删除请求，结算后该会话能继续。 |
| 1 秒收尾钩子的子进程持有继承的输出管道 | 中间配对用时 5.227 秒，发生延迟写入。最终配对将输入、进程等待与两路输出回收放在同一截止时间内，用时 1.114 秒，延迟写入未发生。需要通过的钩子仍按原策略拒绝，普通短 JSON 输出仍可用。 |

同一配对还复跑了子任务超时的两条分支。副作用已确认时续写一次。结果未知时保留阻塞、禁止继续写，同会话重连依然显示原因。损坏事实记录在冷开和重连都阻止自动恢复，增加 0 次模型请求。活动 Goal 可以冷开、取消并以已取消状态重开。 [补查超时帧](pty-status-timeout.txt) · [冷开后续写](pty-same-session-reopened.txt) · [标签页超时](pty-tab-timeout.txt) · [迟到回执后的标签页](pty-tab-after-late-load.txt)

## 检查命令

```sh
export TMPDIR=/Volumes/GXF-Q-8T/.aster-tui-tmp
export CARGO_TARGET_DIR=/Volumes/GXF-Q-8T/aster/target/tui-verify-20261203
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_BUILD_JOBS=7 RUST_MIN_STACK=8388608
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked --no-fail-fast -p aster-acp -p aster-pager -p aster-pager-render -p aster-pager-minimal -p aster-pager-diff -p aster-ratatui-inline -p aster-ratatui-textarea --lib --test acp_conformance_stdio -- --test-threads=4
cargo test --locked -p aster-acp --bin aster-acp -- --test-threads=4
cargo test --locked -p aster-acp-lib transient_io:: -- --test-threads=1
cargo test --locked -p aster-core --lib -- hooks::command tools::process::owned_tests agent_api::agent_sessions::owner_identity_tests model_governance_tests tools::builtin::background::tests automatic_deadline_retires_a_stalled_tool_and_keeps_the_session_available automatic_deadline_bounds_a_stalled_confirmation_cancellation confirmation_backpressure_is_cancellable_without_dropping_the_queued_prefix --test-threads=4
"$CARGO_TARGET_DIR/debug/deps/aster_core-dc6d7567f438e9bf" --test-threads=4
cargo clippy --locked -p aster-core -p aster-acp -p aster-acp-lib -p aster-pager --all-targets --no-deps
cargo check --locked -p aster-core --features ci-all,deep-live
cargo check --locked --workspace --all-targets
cargo fmt --all -- --check
git diff --check
python3.12 tests/workspace_dependencies.py
python3.12 tests/cli_pair_identity.py
```

六个 TUI 库共 12,280 通过、4 忽略。ACP 库 585 通过、10 忽略，协议集成 15 通过，ACP 二进制 16 通过，共享 I/O 定向 5 通过。

Core 定向 67 通过、1 失败，新增钩子超时用例和普通 JSON 回归通过。失败的 `input_failure_still_stops_the_process` 与既有 BrokenPipe 断言相同。Core 全库 6,153 通过、22 失败、35 忽略。与 12 月 2 日全库基线相比，21 个失败同名。本轮新增的一项并行失败在等待文件出现后读到了空文件，同一二进制独立复跑通过。旧版独有的 workspace 扫描用例也单独通过。 [Core 旧全量回执](../2026-12-02-tui-recovery-acceptance/core-full-final.log)

Clippy 退出 0。新增的提示是重连枚举的最大分支为 328 字节，每页产生一次结果。全工作区 all-targets、Core `ci-all,deep-live`、格式与 diff 检查均退出 0。工作区依赖和 CLI 配对身份的 Python 检查分别通过 7 项和 3 项。

原始日志及驱动留在外置盘的 `target/issue-scratch/session-deadlock-extended/final`、`target/issue-scratch/reconnect-tab.T8ti82`、`target/issue-scratch/session-owner-followup` 和 `target/issue-scratch/2026-12-03-acp-deadlock-audit`。未知结果的重连驱动首次误用了重启前已经显示的提示，调整为等待新 sidecar PID 和加载阶段后，相同配对通过。

## Explicitly not claimed

原生验证覆盖上述 macOS ARM64 场景。Windows、Linux、进程组之外的子进程、永久阻塞的目录底层 I/O 仍缺原生验证。显式继承 `O_NONBLOCK` 的 stdout 仍有一条可复现的问题，暂停读取 0.9 秒后只收到 65,536 字节且无换行的帧，进程仍存活。补查三次全丢时只能按已持久化的状态重开，继续执行仍取决于回执是否可核对。
