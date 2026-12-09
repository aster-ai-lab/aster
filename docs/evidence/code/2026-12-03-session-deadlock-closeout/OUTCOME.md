# 任务中断与会话死锁收尾

在 macOS ARM64 上用固定 Rust 1.97.1 对三条已确认的剩余路径做了原生复放。最终配对来自同一 checkout，两个程序的 BUILD_ID 为 `aster-cli-pair-v1:595d4d52d7e3b4486aadbfd368f20df7bcf2e8ed:aarch64-apple-darwin`。配对构建前后源码摘要一致。 [上轮基线](../2026-12-03-session-deadlock-audit/OUTCOME.md) · [本轮原生回执](native-results.json) · [源码摘要](source.sha256)

| 原触发条件 | 修复与原生核验 |
| --- | --- |
| 单槽调度中，排队会话的入场等待占住全局会话锁 | ACP 在锁内捕获该轮权限和运行配置，然后释放锁再等待调度。取消信号只作用于该轮，已启动的运行仍由原守护机制结算。首会话继续占用唯一槽位期间，排队会话已返回 `Cancelled`，首会话的状态查询也已返回。排队会话未调用模型，首会话随后返回 `end_turn`。 |
| 原回合的 RPC 响应与完成通知同时丢失 | TUI 按会话和 prompt ID 向在线 ACP 查询已结束回合的精确回执。空结果保留等待状态。108×30 全屏 PTY 在正常结束和取消两种情况下均查询到正确终态。同一会话的原写入和续写各一次，旧 RPC 在新回合接纳后送达，未打断新回合。 [取消后续写](pty-cancelled.txt) · [正常结束后续写](pty-normal.txt) |
| stdout 停读，输入交接队列饱和，ACP 读任务无法看到 EOF | ACP stdout 写入连续 3 秒无进展时接入原有清理流程。复放在 3.658 秒退出，stdout 仍未恢复读取，取消回执完整且与原调用身份绑定，迟到写入未发生。冷开同会话时新增模型调用 0 次，后续只写一次。普通 EOF 和队列未饱和时的阻塞输出 EOF 分别于 134 毫秒和 1.151 秒退出。持续慢速读取的 4 MiB Unicode 响应在 5.613 秒完整送达，下一次健康检查成功。 |

对同一配对另复跑了四项原生保护。已结算的子任务超时仍允许父轮按回执续写一次。未知结果保持待核对并拒绝写入。Goal 冷恢复后可取消并以已取消状态重开。损坏事实说明原因，冷开 PTY 发起 0 次模型请求并保留原事实字节。 [对照回执](native-results.json)

## 检查记录

```sh
export TMPDIR=/Volumes/GXF-Q-8T/.aster-tui-tmp
export CARGO_TARGET_DIR=/Volumes/GXF-Q-8T/aster/target/tui-verify-20261203
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_BUILD_JOBS=7 RUST_MIN_STACK=8388608
cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp
cargo test --locked -p aster-acp -p aster-pager --lib --test acp_conformance_stdio -- --test-threads=4
cargo test --locked -p aster-core --lib -- model_governance_tests tools::builtin::background::tests automatic_deadline_retires_a_stalled_tool_and_keeps_the_session_available automatic_deadline_bounds_a_stalled_confirmation_cancellation confirmation_backpressure_is_cancellable_without_dropping_the_queued_prefix --test-threads=1
cargo test --locked -p aster-acp --no-default-features --features svg-png,account-import --bin aster-acp stdio_ -- --test-threads=1
cargo test --locked -p aster-acp-lib transient_io:: -- --test-threads=1
cargo clippy --locked -p aster-core -p aster-acp -p aster-acp-lib -p aster-pager --all-targets --no-deps
cargo fmt --all -- --check
git diff --check
```

ACP 全库 582 通过、10 忽略，协议集成 15 通过。Pager 全库 10,476 通过、4 忽略。Core 定向保护 41 通过，调度与权限定向 4 通过。ACP stdio 和共享 I/O 各 5 通过。Clippy、格式和 diff 检查退出 0。原生探针和原始日志保存在外置盘的 `target/issue-scratch`。

## Explicitly not claimed

终态补查依赖原 ACP 仍运行、对应回执仍在缓存且查询响应可达。进程重启跨越的是原有持久恢复路径。多标签页重连共享等待仍属于上一轮源码审查候选。原生复放覆盖 Mac ARM64，Windows、Linux 和全工作区 Core 测试本轮未覆盖。此前三项 SDK 夹具的超时失败见基线。原历史会话、公开标签与发布归档保持原状。 [基线与未验证条件](../2026-12-03-session-deadlock-audit/OUTCOME.md)
