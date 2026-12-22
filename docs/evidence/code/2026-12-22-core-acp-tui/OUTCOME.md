# Core、ACP 与终端的可复用代码接入

2026-12-22，macOS 27.2，aarch64-apple-darwin，Rust 1.97.1。依据[前次清单](../2026-12-22-unused-code/OUTCOME.md)，用当前产品入口验证旧代码中的约束。Studio 不在开发范围内。

## 行为和依据

- 配置安全提供方后，同一字段可能跨多个片段。旧的逐片段发布会在宿主流和运行记录中留下可重组的邮箱。现在按模型尝试和运行隔离缓冲，复用有容量上限的清洗器，在字段边界发布。受保护字段的首段可见时间因此会延后。测试比较公开事件、终止文本和持久化运行事件，另测工具输出、运行隔离与屏障。
- 过期符号的行号可能指向新代码。结构化检索现在拒绝过期文档和与目录快照版本不同的结果，保留有效词法命中。测试覆盖修改、删除和无法读取的文件。重新注册 verification_preview，验证编辑使旧证据失效，预览不能作为最终凭据。
- 通过 ask_user_form 显式请求交互。精简格式只接受 root 标题及 state.form 下 1 至 12 个具名字符串、数字或布尔值，按字段名排序，经共享 JSON Render 解析器和原有授权路径处理。完整格式沿用原入口。普通工具结果不会自动触发表单或请求网关。
- TUI 清空预填备注后曾重新提交旧内容。现在空文本返回空串，可选数字清空后省略。ACP 只从未带 outcome 的 values 对象读取提交值。取消、拒绝及异常状态均不能提交。
- ACP 用实际内置轻量模型处理 65 条输入，检查两个批次的标识、次序、维度、版本和有限值。Core 执行器另测取消、超时、漂移、重复标识与局部失败。旧 LocalBackend 的原生工作线程和探测收据已无对应接口。

## 形式化检查

逐个在仓库根目录执行以下命令，d 是本次临时目录。TLC 1.7.4 完成全部可达状态搜索，6 个模型均无错误，队列均清空。各模型不同状态数之和为 459。

```sh
for name in RunFieldPublication HybridEvidenceAdmission TerminalFormSubmission EmbeddingBatchSettlement AcpStdioToolSettlement TuiSidecarBackpressure
do
  target/aster-formal-tools/temurin/Contents/Home/bin/java -XX:+UseParallelGC -Xmx1g -cp target/aster-formal-tools/tla2tools-1.7.4.jar tlc2.TLC -workers 1 -metadir "$d/states-$name" -config "specs/tla/$name.cfg" "specs/tla/$name.tla"
done
```

| 模型 | 不同状态 | 检查边界 |
|---|---:|---|
| RunFieldPublication | 49 | 两个运行各两段，隔离、先记录后发布、取消和关闭 |
| HybridEvidenceAdmission | 198 | 目录版本前进、三路候选、预览和证据 |
| TerminalFormSubmission | 59 | 清空、错误归属、超时和单次提交 |
| EmbeddingBatchSettlement | 25 | 两批各两项、每批一次重试、乱序、无局部交付 |
| AcpStdioToolSettlement | 116 | 现有 ACP 工具结算模型 |
| TuiSidecarBackpressure | 12 | 现有 TUI 伴随进程背压模型 |

## 实现检查

以下测试组使用默认功能，检查项另列功能参数。组间有重叠，计数按命令列出。

| 命令 | 结果 |
|---|---|
| `cargo test --locked -p aster-core --lib -- agent_api::conversation_runtime::host_event_tests agent_api::conversation_runtime::stream_usage_tests agent_api::tests::stream::protected_stream fact_control::model_governance_tests workspace::retrieval::tests::hybrid_query workspace::source_snapshot embedding::tests:: ask_user_form:: surface_decision:: security::event_sanitizer:: --test-threads=4` | 109 通过 |
| `target/debug/deps/aster_core-2839ed1bffda7e00 formal_verification agent_api::tests::stream:: workspace::retrieval::tests::semantic_query --skip protected_stream_redacts --test-threads=3` | 48 通过，其中 22 项名称匹配 formal_verification。已在前一组执行的分段脱敏用例在本组去重。 |
| `cargo test --locked -p aster-pager --lib -- acp_handler::form:: views::elicitation_view:: --test-threads=4` | 36 通过 |
| `cargo test --locked -p aster-core --lib -- token_optimization_measurements_report ask_user_form:: --nocapture --test-threads=1` | 8 通过。参数 8,077 字节，完整会话 16,235 字节，分别低于 8,150 和 16,600 字节上限。 |
| `cargo test --locked -p aster-core --test json_render_forms` | 2 通过 |
| `cargo test --locked -p aster-embedding --lib` | 23 通过 |
| `cargo test --locked -p aster-acp --lib -- local_embedding retrieval_seam form_request stop_interrupts_unanswered_permissions_questions_and_forms --test-threads=2` | 12 通过 |
| `cargo build --locked -p aster -p aster-acp` | 首次配对构建通过 |
| `cargo test --locked -p aster-acp --test shipped_tui_e2e -- shipped_compact_form_round_trips_typed_fields shipped_native_form_submit_cancel_and_reject retrieval::shipped_retrieval_stdio shipped_tui_ask_user_and_edit_tool_oracles --test-threads=1` | 初次使用 target/debug 下的本次构建，6 通过，已包括在后述 20 项中。 |
| `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` | 压缩参数说明后重新构建，通过 |
| `target/debug/deps/shipped_tui_e2e-99b258b7524f20c6 shipped_compact_form_round_trips_typed_fields shipped_native_form_submit_cancel_and_reject retrieval::shipped_retrieval_stdio shipped_tui_ask_user_and_edit_tool_oracles terminal_lifecycle session_controls::resume --test-threads=1` | 20 通过，47 未选择。含终端表单、编辑、三种检索路径、恢复会话和终端生命周期。 |
| `cargo clippy --locked -p aster-core --all-targets --no-deps --features ci-all,deep-live` | 通过，有警告 |
| `cargo clippy --locked -p aster-acp -p aster-pager --all-targets --no-deps` | 通过，有警告 |
| `cargo check --locked -p aster-core --features ci-all,deep-live` | 通过，有警告 |
| `"$(uv python find 3.12)" tests/workspace_dependencies.py` | 8 通过 |
| `cargo test --locked -p aster-acp --test acp_conformance_stdio --test retrieval_qualification_stdio --test confirmation_timeout_stdio_e2e -- --test-threads=1` | 协议 15、检索 9、确认超时 1，均通过 |
| `SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)" cargo check --locked --workspace --all-targets` | 通过。使用已安装的兼容 SDK，保留仓库配置。block 0.1.6 和 proc-macro-error2 2.0.1 有未来兼容性警告。 |
| `cargo fmt --all -- --check` | 未通过。既有 13 个文件有格式差异，涉及 unattended、event_protocol、llm、state_root、web_search、malformed_tool_name_recovery 和 effect 日志，均在本次修改范围之外。 |
| `rustfmt --check --config skip_children=true` 加各自 edition 和本次修改路径 | 20 个文件通过。Core 与 ACP 使用 2021，TUI 使用 2024。 |
| `git diff --check` | 通过 |

首轮终端测试设置 ASTER_TUI_BIN 和 ASTER_ACP_BIN 为当前工作区 target/debug 下的绝对路径。最终 20 项使用复制到同一临时目录的本次构建，按下列命令检查配对并指定路径。两个 --build-id 均返回 `aster-cli-pair-v1:e4fa3b3efb60d841261d8caa09232cf54d4a51f5:aarch64-apple-darwin`。stdio 测试使用工作区 target/debug/aster-acp。测试程序的哈希由本机构建产生。

```sh
mkdir -p "$d/bin"
cp target/debug/aster target/debug/aster-acp "$d/bin/"
export ASTER_TUI_BIN="$d/bin/aster" ASTER_ACP_BIN="$d/bin/aster-acp"
"$ASTER_TUI_BIN" --build-id > "$d/tui.id"
"$ASTER_ACP_BIN" --build-id > "$d/acp.id"
test -s "$d/tui.id" && cmp "$d/tui.id" "$d/acp.id"
```

## Core 扩展回归

从仓库根目录用 cargo test 构建，复用其测试程序。首次 4 线程从根目录启动，后续从 crates/code/core 启动。以下选择器共 751 项。

```sh
../../../target/debug/deps/aster_core-2839ed1bffda7e00 agent_api::goal_facade::tests fact_control:: goal_control:: hitl:: tool_confirmation:: tools::builtin::search workspace::retrieval::tests::hybrid_query agent_api::retrieval_tests permissions:: --test-threads=2
```

首次 747 项通过，3 项文件修改超时，1 项参数预算超限。参数原为 8,268 字节。将精简格式指引合并到工具说明后，预算检查通过。随后单线程在编译期间 742 项通过，9 项在 refusal 组内未按时完成。单独运行 `../../../target/debug/deps/aster_core-2839ed1bffda7e00 agent_api::goal_facade::tests::execution::refusal:: --test-threads=1`，14 项全部通过。再以 4 线程执行 750 项通过，genuinely_new_source_states_allow_many_identical_tool_arguments 超过 5 秒。各次复测均保留原超时、输入和判定条件。

本次构建和其他测试结束后，以上双线程命令在 138.04 秒内一次通过 751 项，0 失败，0 忽略，另有 5,603 项未选择。并发负载下的计时波动仍需关注，若复现应记录每轮工作区扫描与工具结算耗时。没有提高超时上限。

Clippy 仍报告旧展示推断路径未使用、emit_gated 参数较多以及既有测试冗余转换等。没有为消除警告扩大允许范围。精简表单复用渲染器，不依赖旧工具完成循环。

## Explicitly not claimed

- 形式化结果只覆盖所列有限模型及其配置。清洗器匹配、向量数值和真实 I/O 由实现测试覆盖。没有证明任意 Rust 执行、所有调度或任意长度输入都正确。TUI 单测程序按 formal_verification 过滤匹配 0 项，未计作证明。
- 端到端使用真实本地 CLI、ACP、PTY 或 stdio 与测试服务，未调用付费在线模型。未运行全仓全部功能、所有 TLA+ 模型、Windows 或 Linux 原生测试，也未运行 Studio GUI 或修改 Studio 子模块。
- 没有启用依赖已移除 research 和 LocalBackend 接口的两份旧文件。没有给通用上下文新增快照摘要协议、自动推断工具输出或增加终端图表。脱敏范围是启用安全提供方的指定事件路径，不包括模型原始事实、所有业务存储和所有日志。
