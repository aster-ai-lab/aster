# 任务中断与会话死锁审查

基于 `522ae9c01f7f3e16bc73c6d33e856466d807d641`。对照使用公开 CLI 0.5.0／ACP 9.4.0 的 macOS ARM64 归档。修复组从同一 checkout 编译，两个程序的 BUILD_ID 一致。所有原生复放使用可丢弃工作区和本机脚本化 provider。原有会话与回执未参与复放。[配对与原生回执](native-checks.json)

## 已复现并修复

| 触发条件 | 发布版或修复前行为 | 当前结果 |
| --- | --- | --- |
| Goal 的后台命令被原生沙箱明确拒绝启动 | 后台适配器遗漏该类型，归为进程结果未知。Goal 收尾报告一项子范围失败，同一会话下一轮报 `already has an active operation`。 | 按已证实的启动前拒绝结算。命令没有创建文件，Goal 执行和同一会话下一轮均返回 `end_turn`。下一轮只写一次，并执行实际核验命令。进程退出证据缺失的对照仍进入核对。 |
| TUI 丢失已结束回合的一条终止 RPC 响应 | ACP 已保存完整取消回执，下一次心跳也成功，TUI 仍显示 `Cancelling…`。队列未发送，`/recover` 要求等待。 | ACP 对已协商的终端发送原 prompt ID 的独立结束通知。108×30 全屏 PTY 上，两个写入各发生一次。原 RPC 在新轮次开始后送达，新轮次继续完成。明确的失败结果按 ACP 回执显示。 |
| 客户端停止读取 stdout，随后关闭 stdin，输入交接队列仍可继续读取 | ACP 在断开输入 5 秒后仍无回执。stdout 恢复前，原命令发生迟到写入。 | ACP 独立观察到输入读取结束，给正常协议收尾留出 500 毫秒，然后关闭当前 agent。stdout 仍停读时进程在 1.145 秒退出，保存身份绑定的完整取消回执，未发生迟到写入。冷开同一会话新增模型调用 0 次，之后写入一次。普通 EOF 对照约 150 毫秒退出。 |
| 记录模型事件后，SDK 宿主的有界输出通道已满 | 取消后等待仍超过 250 毫秒。调用方若直接丢弃等待，投影留下已进入但无返回的发送证据。 | 取消分支保留实际存储的事件和已排队消息。只有确认未入队才记为可证明的取消，真正丢弃仍保留未证实状态。 |

暂停输出和断开输入的原生复放由真实 ACP 进程执行。[原生前后回执](native-checks.json) · [单条终止信号复放](pty-single-response.json) · [修复前帧](pty-before.txt) · [修复后帧](pty-after.txt)

## 已确认的剩余路径

1. 单槽调度中，会话 A 占住 provider，等待入场的会话 B 持有 ACP 全局会话锁。B 的取消和 A 的信息请求在 2 秒观察窗内均未完成，健康检查成功。A 释放后，两个请求恢复，B 未调用 provider。当前路径在捕获权限时也使用该锁。后续调整需把排队等待移出全局临界区，同时保留权限快照和已启动 worker 的所有权。已经启动后的整段流式入场 future 不能直接丢弃。 [当前源码](../../../../crates/code/acp/src/agent/turn.rs) · [所有权边界](../../../../crates/code/core/src/agent_api/conversation_runtime/owned_launch.rs)
2. 回合 RPC 和独立结束通知同时丢失时，本地新配对仍停在 `Cancelling…`。原故障注入之外增加了对同一 prompt ID 的通知屏蔽，健康响应送达，真实取消回执完整，后续输入未发送，`/recover` 仍要求等待。需要独立查询该 prompt 的持久终态。 [双信号故障帧](pty-dual-loss.txt) · [原生回执](native-checks.json)
3. stdout 停读期间，已有输入填满 64 项交接队列时，读取任务可能尚未观察到 stdin EOF。新配对在有界流量对照中于 5.002 秒仍无回执，原命令后来写入。此例需要独立的输出停滞检测，阈值和正常慢速客户端的兼容性需单独验证。 [输入交接实现](../../../../crates/terminal/crates/codegen/aster-acp-lib/src/line_reader.rs) · [原生回执](native-checks.json)

另外发现源码候选。多个标签页重连共享一次重载等待，单个挂起标签页可能拖延其他标签页恢复。当前记录来自源码走读，尚无独立运行复放。 [重连实现](../../../../crates/terminal/crates/codegen/aster-pager/src/app/event_loop.rs)

## 保护回归与命令

复跑真实 ACP 及 PTY 对照。子任务超时且副作用完整时，后续写入恰好一次，Goal 仍要求相应验收。结果未知时拒绝写入、保留回执并要求核对。损坏模型事实在冷开时显示准确原因，PTY 额外模型请求为 0，原事实字节保留。发布版真实 ACP 在 80 毫秒静默限制下约 0.46 秒结束五次尝试，同会话可继续。另一次主动取消约 8 毫秒结束。三项既有 SDK 夹具在修复前后都触发自己的 3 秒外层等待，最终复跑 0 通过、3 失败。源码显示该夹具使用带逐步退避的重试策略。 [原生对照](native-checks.json)

```sh
export TMPDIR=/Volumes/GXF-Q-8T/.aster-tui-tmp
export CARGO_TARGET_DIR=/Volumes/GXF-Q-8T/aster/target/tui-verify-20261203
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_BUILD_JOBS=7 RUST_MIN_STACK=8388608
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked -p aster-core --lib -- model_governance_tests tools::builtin::background::tests automatic_deadline_retires_a_stalled_tool_and_keeps_the_session_available automatic_deadline_bounds_a_stalled_confirmation_cancellation confirmation_backpressure_is_cancellable_without_dropping_the_queued_prefix --test-threads=1
cargo test --locked -p aster-acp --lib agent::turn_terminal_tests::terminal_receives_correlated_completion_for_each_prompt_outcome -- --exact --test-threads=1
cargo test --locked -p aster-acp --no-default-features --features svg-png,account-import --bin aster-acp stdio_eof
cargo test --locked -p aster-acp --test acp_conformance_stdio
cargo test --locked -p aster-pager --lib app::dispatch::tests::turn::reconcile_ -- --test-threads=1
cargo clippy --locked -p aster-core -p aster-acp -p aster-pager --all-targets --no-deps
cargo fmt --all -- --check
git diff --check
```

Core 定向测试 41 通过。ACP 回合通知 1 通过，覆盖成功、取消和失败。ACP EOF 定向 2 通过，协议 conformance 15 通过。Pager 收尾处理 12 通过。Clippy、格式及 diff 检查退出 0。相关 Clippy 输出中背景工具构造函数和消息发出函数的参数数量警告均位于未改动代码。配对编译前后变更源码的 SHA-256 清单一致。

## Explicitly not claimed

原生运行范围是 macOS ARM64，包含列出的脚本化 provider、终止信号和显示模式。Windows、Linux、全部 provider、同时丢失通知以外的恢复组合和全工作区测试本轮未覆盖。原 #360 报告中曾结算的 HTTP 子任务的实际收尾原因仍待独立查明。未知远端效果和缺失退出证明继续需要原身份的回执。
