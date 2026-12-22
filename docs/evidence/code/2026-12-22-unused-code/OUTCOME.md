# Aster 未使用代码清理与复用清单

2026-12-22 · macOS arm64 · Rust 1.97.1

## 已清理

- 删除 Core 的 `agent_api/runtime.rs` 和仅供它使用的三个生命周期类型。会话的阻塞、流式与恢复入口在 `agent_api/conversation_runtime.rs`，保留共用的 `RunControlState`。
- 删除没有调用的执行入口、LLM 构造包装、检索构造包装、目录预算常量和三个未实例化的测试工具。将剩余的 `execution_entry` 限定到测试构建。
- 删除旧沙箱的八个路径辅助函数。当前凭据边界在 `workspace/local_access.rs` 按文件身份判定敏感别名，仍调用工作区扫描函数。
- 删除未注册的 Capture 实验开关副本和 Core 的 Flow 绑定残留。提交 `b88411831` 已移除 Core 对应的功能开关、依赖和导出。同步修正 `CAPABILITY_VERIFICATION.md`。

## 有复用价值的实现

以下路径相对于 `crates/code/core/src/`。优先级按建议核查顺序排列。

| 优先级 | 来源 | 保留价值 | 建议核查或接入位置 |
|---|---|---|---|
| 高 | `agent_api/runtime_events.rs` 中的 `RuntimeEventSink` | 旧测试覆盖分段敏感信息脱敏、跨运行隔离、终止事件清理。当前默认库没有构造该类型。 | 把 `agent_api/runtime_events/tests.rs` 里的行为断言迁移到 `conversation_runtime/owned_fact.rs` 的事件桥和当前会话入口。先核实现有保障，避免重复记录事件。 |
| 高 | `source_consumers.rs` | 搜索命中、符号结果和上下文可与同一源码快照核对，识别过期结果。 | 对照 `workspace/source_snapshot.rs` 和 `context/mod.rs`。文件第 62 行有多余闭合括号，前面缺少结构声明，还依赖已移除的 research 类型和缺失的上下文摘要接口。可提取版本校验规则，无法直接启用整份文件。 |
| 中 | `surface_decision.rs` | 从结构化工具结果生成表单、表格或图表。生产源码中的调用点在旧的 `agent/tool_completion_runtime.rs`，默认库构建报告该调用链不可达。 | 若产品仍需自动展示，先以结构化工具结果验证 `fact_control/tool_results.rs` 到 Studio 的实际输出。区分显式声明和需要网关判断的推断结果，保留现有授权与交互约束。 |

当前 `fact_control/executor_tools.rs` 已有并行批处理判断，`agent_api/conversation_runtime/host_events.rs` 已有记忆提取入口。旧循环相关的编译警告不能证明这两项产品能力缺失。

## 未找到模块注册的测试

按源文件中的测试属性计数，共 21 项。数量表示待核对场景，不能据此断言缺少同等数量的测试覆盖。

| 来源 | 数量 | 建议 |
|---|---:|---|
| `crates/code/core/src/fact_control/model_governance_tests/verification_preview.rs` | 1 | 对照 `apply_verification_context`，验证后续修改使旧证据失效，模型提示不会充当最终证明。 |
| `crates/code/core/src/source_consumers.rs` | 2 | 提取编辑后搜索和符号结果失效的断言，剥离已退役的研究证据类型。 |
| `crates/code/acp/src/agent/local_embedding_tests.rs` | 10 | 原生后端已换为宿主工厂和轻量实现。将仍适用的取消、超时、维度和结果顺序断言分别放到当前工厂、提供方或执行器测试。 |
| `apps/studio/src-tauri/src/authority_resource_broker_tests.rs` | 3 | 优先核对任意路径拒绝、租约撤销、草稿作用域和文档往返。对应实现仍由 `authority.rs` 加载。 |
| `apps/studio/src-tauri/src/providers_probe_admission_tests.rs` | 2 | 对照 `providers.rs` 的 `ai_model_check` 和现有计量测试，检查账本不可用时拒绝探测以及停用模型的预算约束。 |
| `apps/studio/src-tauri/src/agent_headless_config_backend_tests.rs` | 2 | 先核对现行后端名称和写入策略。旧测试引用的 `UnsupportedBackend` 与当前配置接口不一致。 |
| `apps/studio/src-tauri/src/app_updater/os_feed_tests.rs` | 1 | 低优先级。Aster 的 `feed_for` 当前选择 GitHub，只有仍需维护旧网关时才值得迁移该端点解析测试。 |

## 验证

| 命令 | 结果 |
|---|---|
| `cargo test --locked -p aster-core --lib -- agent_api::run_lifecycle:: agent::tests::nested_tool_governance_tests:: agent::llm_invoker::tests:: --test-threads=4` | 36 通过 |
| `cargo test --locked -p aster-core --lib -- workspace::local::tests::credential_boundary workspace::local::tests::source_egress_boundary --test-threads=2` | 17 通过 |
| `cargo test --locked -p aster-core --lib -- workspace::retrieval::tests::catalog_ --test-threads=2` | 3 通过 |
| `cargo clippy --locked -p aster-core --all-targets --no-deps --features ci-all,deep-live` | 通过，有警告。旧循环的 LLM 调用链仍被标为不可达，保留依赖该链的测试。 |
| `cargo check --locked -p aster-core --features ci-all,deep-live` | 通过，有警告 |
| `python3.12 tests/workspace_dependencies.py` | 8 通过。系统 Python 3.9 缺少 tomllib，改用本机已有的 Python 3.12。 |
| `cargo fmt --all -- --check` | 未通过，13 个本次未修改的文件有格式差异，包括 ACP unattended、Core state_root 和 effect log。 |
| `rustfmt --edition 2021 --check --config skip_children=true` 对本次保留并修改的 10 个 Rust 文件逐一检查 | 通过 |
| `git diff --check` | 通过 |

默认 macOS 27.2 SDK 下，Capture 的 Swift 辅助程序找不到 SwiftUIMacros 插件，导致默认构建、测试、Clippy 和工作区检查失败。以下重试在进程中设置 `SDKROOT="$(xcrun --sdk macosx26.5 --show-sdk-path)"`，未更改仓库配置。

| 命令 | 结果 |
|---|---|
| `taskpolicy -c utility cargo build --locked -p capture -j 3 --offline` | 通过 |
| `taskpolicy -c utility cargo test --locked -p capture -j 3 --offline -- --test-threads=2` | 392 通过，1 忽略，0 失败 |
| `cargo clippy --locked -p capture --all-targets --no-deps` | 通过，有警告，包括依赖 block 0.1.6 的未来兼容性提示 |
| `cargo check --locked --workspace --all-targets` | 通过，有警告，包括 block 0.1.6 和 proc-macro-error2 2.0.1 的未来兼容性提示 |

## Explicitly not claimed

未执行 Windows、Linux 原生检查、全仓完整测试或 Studio GUI 端到端测试。本机没有可检查的 Capture 实录目录。未修改 Studio 子模块，未运行清单中未注册的测试。清单以本次追踪的调用链为限，不代表全仓所有未使用代码。既有工作树改动保留，未提交。
