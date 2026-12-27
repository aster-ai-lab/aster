# 配对差分验收

## 冻结和追平

验收对象是完整的 `aster` 和同包 K ACP。保留 [A0 原始清单](../../docs/evidence/code/2026-12-26-pure-k-aster-tui/registry.json)及其整套构建目录。修复参照缺陷后生成新的 A，记录修复原因并保留原失败。切换前再从工作区生成新的 A，与 A0 对比命令树、参数、别名、运行时命令和行为。不能用重建后的程序冒充 A0。

以下是原生 macOS / Linux 的本地命令。使用项目固定工具链、已初始化的 Studio 子模块和全新输出目录。设 `anchor`、`acp_anchor` 为以下两条 Cargo 命令返回的目标测试的 `executable` 字段。它们用于给原集成测试重链接相同的依赖，Rust 不进入候选包。

```sh
cargo test --locked --no-run -p aster --test tui_913_real_llm --message-format=json
cargo test --locked --no-run -p aster-acp --test acp_conformance_stdio --message-format=json
```

先固定同一版本后缀。A 与 B 分别使用自己的 BUILD_ID 和二进制摘要。若构建期间输入发生变化，保留失败证据并从新快照重建。

```sh
export GROK_COMMIT=$(git rev-parse --short=12 HEAD)
D="$PWD/target/k-tui-local"
E="$D/evidence"
mkdir -p "$E"
A=$(just build | tail -n 1)
B="$D/candidate/bin"
just k-tui-inventory "$anchor" "$A/.." "$D/registry.json"
just k-tui-build "$D/candidate"
TUI_ANCHOR="$anchor" just k-tui-test "$D/candidate" "$E/native"
```

## 离线检查

下列命令独立执行并记录退出码。每轮使用新的证据目录。验收读取同一目录下各项的 `report.json` 和关联文件。任何未完成、未测量、输入不匹配、结果缺失或有差异的项目都不得放行。

```sh
just k-tui-formal --candidate "$B" --anchor "$anchor" --out "$E/formal"
just k-tui-diff --baseline "$A" --candidate "$B" --registry "$D/registry.json" --anchor "$anchor" --out "$E/diff"
just k-tui-e2e --baseline "$A" --candidate "$B" --anchor "$anchor" --acp-anchor "$acp_anchor" --out "$E/e2e"
just k-tui-perf --baseline "$A" --candidate "$B" --anchor "$anchor" --out "$E/perf" --pairs 30 --stepped
just k-tui-matrix --out "$E/matrix" --pair darwin-arm64 "$D/candidate" --package
just k-tui-qualify --baseline "$A" --candidate "$B" --registry "$D/registry.json" --anchor "$anchor" --acp-anchor "$acp_anchor" --evidence "$E" --out "$D/audit"
```

- 原生检查构建测试探针，检查配对、资源、许可文本、编辑器、内容块、权限、取消、排队、模式切换、恢复及真实回环服务。拒绝不支持的斜杠命令只能证明没有误发给模型。这些命令仍计为替代缺口。
- 形式化检查在两个固定编译器上核对生产谓词、契约锁、主入口证明及证书。独立 Z3 重放全部导出的 SMT 条件，删除授权身份判断、放过第 5,000 个事件的等待、把三键多行输入阈值改为四键的变异必须各自只暴露指定反例。另执行后端证明和模型检查。TuiFollowup 在保持当前轮活跃的条件下，沿深度不超过 5 的输入前缀，将实际 K 草稿、光标、队列、焦点和编辑状态与 TLC 投影比较。12 个输入符号包含 Ctrl+U 与 Ctrl+K，单行模型含空前缀共 271,453 条。多行边界、粘贴和 Ctrl+Y 另由 K 测试与 PTY 检查。Rust TextArea 只比较共同编辑子集。旧的独立模型通过不代表程序已精化到这些模型。FFI 和系统行为由真实端到端测试覆盖。
- 差分先运行 A/A，再运行 A/B。比较退出码、两路输出、模型请求、文件树、环境和会话往返。单轮 JSON 先验证 UUID 与事件顺序，耗时和临时路径按脚本约定处理。首段 SSE 可见后才释放下一段。A/A 的动态时间、动画、文件名漂移也须保留。
- 终端在每个输入阶段结束时及每次同步输出结束时重放 VT 状态。字符、样式、光标、回滚区和标题逐帧比较，允许等效 ANSI 编码。每阶段必须捕获至少一帧，两端帧数、各帧摘要、最终检查点都相同才算通过。未闭合或嵌套的同步输出判为错误。同步区以外的输出会进入 VT 状态，尚未独立测量这些字节在屏幕上可见的时刻。
- 原始 CLI 与 ACP 套件各自链接目标配对。将 Cargo 目标与[分类表](../../scripts/kact/tui_e2e_inventory.py)逐个核对，再与每个可执行文件的默认及忽略名单和原始日志逐项核对。另跑历史目标超时测试。忽略、链接错误、超时和未观察项均单列。使用 `--suite shipped_tui_e2e --exact session_controls::queue_drains_three_follow_ups_in_order_once` 可在新目录单独复现，不能替代全量验收。
- 全量离线套件还会启动 [Cursor 回放](../../scripts/kact/tui_cursor.py)和 [DeepSeek 回放](../../scripts/kact/tui_deepseek.py)。前者以本地 Connect 服务驱动三个终端用例行及一个真实 ACP 工具用例行，保留所选模型、自动模型、Composer 2.5、工具时序和文件字节断言。工具行走配对进程，Rust SDK 在线路径单列。后者使用本地模型响应重跑原始目标绑定、暂停、恢复、完成、幂等重开与清除断言。独立回放与相关集成断言都要通过。
- 性能测量单独执行，避免与编译竞争。每组交错运行 A/A 与 A/B，核对实际请求摘要、按键、首段、末段、CPU、客户端峰值和进程树采样。以完整四次启动为重采样单位，记录分位数差值上界及 A/A 噪声。P50、P95、P99 分别至少需要 30、200、1,000 组匹配样本。30 组只用于诊断。持续吞吐和整个进程树峰值仍需独立证据。
- 示例矩阵命令只提供一台机器，预期报告五个目标缺失并退出非零。完整验收对 [.kact/products.json](../../.kact/products.json) 中每个 CLI 平台分别传入 `--pair TARGET DIR`、`--archive TARGET FILE` 和 `--native TARGET RECEIPT`，验证必需文件、摘要、解包启动、同包会话及跨平台版本一致性。还需在原生系统演练安装、更新、完整配对回退和旧数据恢复。

## 真实模型

仅在固定输入端到端、原生检查、生产契约和有界检查全部成功后，才运行既有受控 Kimi 套件。运行前逐名核对该平台名单，macOS 共 21 项。其他四项真实账号测试单独列出，固定回放不消耗账号额度。使用原始任务、工具、恢复用例、模型和请求限额，不把远端模型输出当逐帧基准。若有 LSP 夹具，传入仓库测试要求的 `--lsp` 目录。实时请求会消耗额度。

```sh
cargo build --locked -p aster-core --example acl_env_config
just k-tui-live --baseline "$A" --candidate "$B" --registry "$D/registry.json" --anchor "$anchor" --acp-anchor "$acp_anchor" --evidence "$E" --out "$D/live-audit" --helper "$PWD/target/debug/examples/acl_env_config"
```

报告只用于本地判定。默认构建、安装及发行入口的切换仍要求全部覆盖和原生平台证据。
