# Aster Core 与 ACP 的 K 实现

`apps/aster-acp/main.k` 是标准输入输出服务入口。`packages/aster_core` 负责对话、模型、计划、执行、授权、会话、记忆和工具。应用层持有 ACP 会话与调度状态，工作线程经队列回传事件。会话目录中保留 Aster 的事实日志、快照和预写日志。跨版本恢复由同一目录上的双向切换测试验收。

TUI 的生产依赖检查会拒绝 Rust 的 `aster-core` 和 `aster-acp`。Desktop 和 ToWork 保留 React 与 Tauri 窗口层，默认核心进程是 K Desktop Host。Host 通过独立的 `ASTER_K_DESKTOP_HOST` 或 `TOWORK_K_DESKTOP_HOST` 环境变量接入，也可使用发行包内的 `aster-desktop-host`。找不到 Host 时窗口层直接失败，不再回退到 Rust `aster-core`。Tauri 壳不再链接 `aster-core`。Aster 与 ToWork 使用独立 token、品牌字段和数据目录。

## 本地默认入口

在父仓库根目录运行。先初始化 `apps/desktop` 和 `apps/work` 子模块。需要项目固定的 Rust 工具链及 Python 3.11+。系统 Python 过旧时，入口会尝试通过 uv 查找本机已有的解释器。首次构建需要获取锁定的 K 工具链和依赖。

| 客户端 | 只构建 | 构建并启动 |
| --- | --- | --- |
| Aster TUI | `just build` | `just code --cwd /path/to/project` |
| Aster Desktop | `just build-desktop` | `just desktop` |
| ToWork | `just build-towork` | `just towork` |

配对目录位于 `target/k-local/<平台>/<源码指纹>/bin`，包含两个可执行文件、构建标识、校验清单和离线嵌入资源。开发入口会校验当前源码、二进制摘要和两个入口返回的构建标识。重复启动同一构建可直接运行该目录内的 `aster`。校验失败时停止，不会回退到 PATH 中的其他 ACP。

`just build-rust`、`just code-rust` 保留 Rust 终端对照。本地构建不会替换系统安装或修改发布渠道。

要在源码树启动 K Desktop Host，可先构建前端和 Host，再把 Host 路径传给对应窗口层：

```sh
just k-desktop-host build
ASTER_K_DESKTOP_HOST="$PWD/target/k-desktop-host/aster-desktop-host" just desktop
TOWORK_K_DESKTOP_HOST="$PWD/target/k-desktop-host/aster-desktop-host" just towork
```

两条命令分别使用 Aster 和 ToWork 的 token、品牌标识及 `.aster`、`.towork` 数据目录。默认 `just desktop` / `just towork` 会构建并捆绑该 Host。尚未实现的协议方法返回 `unsupported_method`。默认桌面检查走 `just desktop-check` 与 `python3.12 scripts/kact/desktop_rpc_matrix.py`。Host 只读列出 Claude / Codex 本机会话，`workspace.openExternal` 按文件夹、终端或编辑器打开工作区路径。Computer Use 仅在窗口层提供回环桥时接通。语音安装、局域网配对、通知和更新检查由 Host 与窗口桥承接。

## 纯 K 终端候选

候选使用 [K 入口](apps/aster/main.k)、[KTUI 终端](packages/aster_tui/screen.k) 和同目录的 K ACP。构建器从已校验的 KTUI v1.0.0 发布包提取源码和许可证。在隔离副本中保留原始 CR 与 LF 的区别，生成依赖锁后用宿主工具链编译。首次构建需要访问 GitHub Release，离线复用 `target/k-toolchain/ktui-v1.0.0-linux-x64.tar.gz` 时也会重新核验摘要。包名中的平台对应源码所在的上游归档。

从仓库根目录运行，输出目录须为新目录。候选会正常读取工作区和用户配置，并把会话写入本机。自动检查使用临时目录和回环模型。运行测试前按[验收步骤](../specs/033-pure-k-aster-tui/e2e-plan.md)设置 `anchor`，用于编译测试专用的 VT 观察器。

```sh
just k-tui-build target/k-tui-local
TUI_ANCHOR="$anchor" just k-tui-test target/k-tui-local
target/k-tui-local/bin/aster --version
target/k-tui-local/bin/aster --third-party-notices
target/k-tui-local/bin/aster
```

候选只供本机验证，管理命令、交互、存储和性能尚未全部对齐。默认入口和发行配对保持原状。详见[实施范围](../specs/033-pure-k-aster-tui/plan.md)、[差分与形式化验证命令](../specs/033-pure-k-aster-tui/e2e-plan.md)、[冻结基线](../docs/evidence/code/2026-12-26-pure-k-aster-tui/OUTCOME.md)和[前轮验收](../docs/evidence/code/2026-12-26-k-tui-qualification/OUTCOME.md)和[最新实测结果](../docs/evidence/code/2026-12-27-k-tui-pair/OUTCOME.md)。

## 发布入口与兼容边界

K 编译器冻结的 `k.lock` 提供后端版本，构建时要求它和 `k.kcl` 一致。根目录 Cargo 默认仅选择终端客户端，正式 CLI 使用 `scripts/kact/release_cli.py` 构建匹配的 K 后端。K Desktop Host 使用 `just k-desktop-host smoke` 构建并验证传输层、协议对照和壳层不再链接 `aster-core`。正式桌面归档仍需补齐尚未实现的 RPC 面。

独立 ACP 归档使用 `python3 scripts/kact/release_acp.py macos --output target/k-acp-release`。输出目录必须是新目录。按本机平台选择 `macos`、`windows`、`linux`、`linux-musl` 或 `linux-musl-arm64`。独立归档只交付一个程序，使用 `aster-k-acp-v1` 构建标识。CLI 配对使用 `aster-cli-pair-v1`，离线开发候选使用 `aster-k-candidate-v1`。三者不能互换。实际发布需遵守[发布治理](../docs/release-governance.md)。

Rust 对照实现已迁入 [crates/rust-reference](../crates/rust-reference)。原有 Cargo 清单、测试和资源路径保留给 SDK、旧版 Studio 和跨版本回归测试。正式客户端不得从这些入口获取 ACP。运行 `python3 tests/workspace_dependencies.py` 可检查默认依赖图和源码位置。

## 源码与原生依赖

| 目录 | 职责 |
| --- | --- |
| `apps/aster-acp` | 参数、JSON-RPC、会话、事件、取消与后台任务 |
| `packages/aster_core` | ACL、供应商适配、模型循环、工具策略、Goal、上下文、历史、审查和持久化 |
| `packages/aster_packages` | 包会话绑定、带引用的知识查询、运行任务投影和分发 |
| `packages/aster_sdk` | 进程内 K 宿主、会话、流式事件、运行控制、工具、检索与记忆 |
| `aster_json`、`aster_schema`、`aster_form`、`aster_skills` | 结构化数据、校验、表单和技能 |
| `aster_http`、`aster_os`、`aster_sqlite` | HTTP、文件系统、原生子进程和数据库接口 |
| `aster_vec`、`aster_embedding` | 向量索引、分词与离线嵌入推理 |
| `aster_js`、`aster_web`、`aster_office` | 程序化工具、网页和办公文件 |
| `aster_browser` | 浏览器调试协议、回环地址校验、临时标签页与账号会话 |
| `tests`、`verification` | K 单测、独立验证程序、形式化模型、仅供测试的 Rust 对照工具 |

自研后端代码使用 K。允许的原生部分包含固定版本的 K 编译器及标准运行时、其生成的 C 代码、操作系统 API、系统 C 库、系统线程和数学库、SQLite、QuickJS-NG 和 OpenSSL。Windows 使用系统 WinHTTP 和相应系统库。原生依赖、许可证及固定摘要见 [产品清单](../.kact/products.json)、[K 工具链校验文件](../.kact/klang-v0.9.3.sha256) 与 [交叉编译脚本](../scripts/kact/cross.py)。模型权重、配置和分词器由 [构建脚本](../scripts/kact/candidate.py) 核对。命令行、Git、语言服务器、外部 MCP 服务、用户指定的命令和 Desktop 自身的采集助手按功能独立运行。测试所用 Python、Playwright、参考数据写入器和 Rust 断言程序均不装入 K 后端。

Linux musl 的静态 ELF 不能依赖运行时动态加载。仅对 `linux-x64-musl` 和 `linux-arm64-musl`，[构建脚本](../scripts/kact/static_tls.py) 用已校验的编译器引导构建带[本地运行时补丁](../scripts/kact/klang/0001-static-openssl.patch)的 [K 0.9.3](https://github.com/kense-labs/klang/blob/v0.9.3/src/runtime/runtime_os.h)，核验生成的运行时，然后链接 [OpenSSL 3.5.10](https://openssl-library.org/source/) 的目标架构静态库。补丁位于工具链层，尚未合入上游。构建还需 CMake、Perl、make 和 patch。缓存按源文件摘要、架构和编译选项区分，每次复用时核对文件清单。Linux GNU 与 macOS 走动态 TLS 路径。

Windows 的普通请求走 WinHTTP。需要双向流的连接使用 Winsock 和系统 Schannel。[握手](https://learn.microsoft.com/en-us/windows/win32/secauthn/initializesecuritycontext--schannel)及[凭据结构](https://learn.microsoft.com/en-us/windows/win32/api/schannel/ns-schannel-sch_credentials)见 `packages/aster_http/schannel.k`。代码保留[同一缓冲区中未消费的后续数据](https://learn.microsoft.com/en-us/windows/win32/secauthn/extra-buffers-returned-by-schannel)，并在写入应用数据前调用系统 API [构建证书链](https://learn.microsoft.com/en-us/windows/win32/api/wincrypt/nf-wincrypt-certgetcertificatechain)和[校验证书策略与目标主机](https://learn.microsoft.com/en-us/windows/win32/api/wincrypt/nf-wincrypt-certverifycertificatechain)。Wine 下的协议结果单列，不作为 Windows 真机的证书库、代理或休眠恢复证据。

仅在明确导入 `quark` 账号时连接本机的浏览器调试端点。可通过 `ASTER_QUARK_CDP_URL` 指定回环地址，默认 `http://127.0.0.1:9222`。浏览器测试启动独立 Chromium，使用临时配置和合成页面，只核验测试创建的页面与真实 Kimi 请求。请勿给测试指定个人浏览器的数据目录。

## 本机开发

在仓库根目录运行。需要 Python 3.11 以上、Just、kact 0.7.2 和宿主原生编译工具。首次构建下载 K 0.9.3 和 QuickJS-NG 0.18.0，校验后使用本地缓存。修改 K 依赖后用该版本的 `k lock --offline` 在本目录更新锁。构建时要求锁已生效。构建 TUI 或 Rust 对照工具另需仓库指定的 Cargo 工具链和工作区清单。

```sh
just k-doctor
just k-build
just k-test
just k-unit
just k-formal
just k-release-test
just k-cli-pair
```

- `k-build` 生成独立 ACP。配对包的 `bin/` 包含 `aster` 和 `aster-acp`，两者 `--build-id` 必须完全相同。输入清单、编译器、依赖图和产物摘要见配对目录下的 `cli-input.json`、`agent.json`、`pair.json`。
- `k-test` 使用回环回放。`k-unit` 在冻结的源树上逐项编译并核对测试清单。`k-formal` 需要 Z3、Java 和固定版本的 TLC。可通过 `ASTER_JAVA` 和 `ASTER_TLA_JAR` 指定。它核验策略与搜索截止时间两个模块的证明证书，使用 Z3 独立重放导出的 SMT 查询，并核对 ACP、SDK 和 Agent 协议入口引用的契约。每个入口依赖的外部函数假设单列。十四个有界模型分别检查队列、优先级、子任务结算、崩溃恢复、控制回执、运行事件的分页与保留窗口、包上下文调度、协议重放、Moli 缓存发布、搜索回退、熔断、用量回执、缓存诊断投递和 Scope Tree 折叠与恢复。DiagnosticDelivery 检查单文档版本 1 的版本过滤、取消、截止时间与缓存投递前活性校验。UsageReceipts 检查两个会话阶段，每阶段最多四次回执，区分缺失、显式零值、缓存读取与写入。SearchCircuit 以两个并发请求槽和四次准入检查旧回执隔离、半开探测互斥和请求最终排空。SearchCascade 使用 0 到 7 个时间单位和抽象的结果充分性，检查执行顺序、预算、终止与取消。该模型不推断搜索相关性，也不证明网络调用能在指定时间内完成。修改契约后需审查并重新冻结 `verification/policy.lock`。
- 正式版先用 K 内建证明器在无缓存模式下核验冻结契约，再交叉验证内建证明器与 Z3 的结论，按函数、条款和表达式核对两轮结果。每个 SMT 导出还需独立验证见证可满足、变异可被发现、原命题不存在反例。
- `just k-formal-state` 用 K 探针对照生产恢复策略和日志序号，枚举 0 至 8 字节的所有记录分割及保存边界，同时运行五个补充模型、变异测试和 Memory Top 证明复审。
- 要复核两版结果，在未使用的输出目录依次运行 `just k-formal-native`、`just k-formal-differential` 和 `just k-formal-audit`。前两项分别写入 `target/k-quality/stable` 和 `target/k-quality/rc`。若使用自选目录，可分别调用 `python3 scripts/kact/formal.py --output <稳定版目录>` 和带 `--rc` 的命令，再执行 `just k-formal-audit <稳定版目录> <RC目录>`。审计核对源码、编译器、锁、证书、各入口的证明结果及 TLC 完整日志，重新导出 SMT 逐字节比较并用 Z3 复算。
- 执行 `python3 scripts/kact/formal.py --rc --output target/k-proof-rc` 可独立对照 [K 1.0.1-rc.1](../.kact/klang-v1.0.1-rc.1.sha256)。输出目录须未使用。RC 只在输出目录的副本生成依赖锁，沿用正式版的冻结契约，拒绝依赖图差异。由于 [K 的工程加载器](https://github.com/kense-labs/klang/blob/v1.0.1-rc.1/src/k/project_graph.k) 只比较数字版本，副本声明 `1.0.1`，运行前另行校验下载包的 SHA-256 和编译器的完整版本。检查 `report.json` 的 `lane`、`compiler_version`、`k_sources` 与 `project_lock_sha256` 可区分两者。RC 结果仅供对照。
- `just ab-protocol` 使用已有调试版 Rust 配对程序，对照 stdio、非交互 CLI 和 PTY。macOS 的 `just ab-desktop-companions <Rust-ACP路径> <已冻结的SHA256>` 在应用副本中回放 Desktop 参数，原始应用不变。该检查不驱动窗口。

## 进程内 SDK

K 宿主示例在 [verification/sdk/main.k](verification/sdk/main.k)。调用 `sdk::program_worker()` 处理隔离的程序执行入口，正常启动时用 `sdk::create` 加载 ACL，再调用 `sdk::session`。同一进程使用一个 Agent 事件队列。多个会话用 `Update.owner` 分流，同一会话只允许一个活跃请求。异步宿主使用 `sdk::send` 和 `sdk::stream`，按请求标识回复授权。同步 `sdk::run` 自动拒绝交互审批。结束后等待记忆抽取落盘，再调用 `sdk::save`、`sdk::close_session`、`sdk::close`。独立工具与托管工具共用执行器，前者不会生成对话消息。外层程序的授权不能传给嵌套的文件写入。

发送更正或中断前读取 `sdk::run_control_snapshot`。请求可绑定当前运行实例、运行标识和轮次修订号。每次使用唯一请求标识，重试保留相同内容，重复提交只返回原回执。每个会话至多保留 64 个未结请求和总计 256 个回执。用 `sdk::control_receipt` 区分已接收、已应用、结束时结算和拒绝。显式拒绝写入会立即结束该工具批次，已接收的更正在完成标记之前写入，供恢复后的下一轮读取。

用 `sdk::runs` 和 `sdk::run_snapshot` 查看运行状态，`sdk::run_event_page` 按游标回放。宿主可调整保留上限。等待授权的请求列在 `sdk::pending_confirmations`，开始执行后列在 `sdk::active_tools`。宿主在会话空闲时注册 MCP、技能、工作代理、预算和钩子，或通过 `sdk::set_lane_handler` 接管外部查询与执行。外部任务按会话与任务号结算。示例见 [dispatch.k](verification/sdk/dispatch.k)。

用 `sdk::set_concurrency` 设定并发上限，`sdk::set_task_priority` 调整等待顺序。任务调度与模型生成分别由 `sdk::task_scheduler_stats` 和 `sdk::model_generation_pool_health` 观测。项目命令可从 `sdk::verification_presets` 读取，宿主选定具体命令后用 `sdk::verify_command` 或 `sdk::verify_commands` 执行，`sdk::verification_reports` 读取结果。预设发现只检查项目文件。

宿主通过 `packages::context` 注入绑定和提供方。恢复带绑定的会话时，需要把同一绑定和已连接的提供方传给 `sdk::resume_session`。会话日志保存绑定身份，不保存通道句柄。宿主通过 `packages::receive` 获取查询，再用 `packages::reply` 返回响应。SDK 会检查摘要、引用、代次和容量，只有验证通过的包文档才能进入模型上下文。

用 `sdk::set_use_runtime_tasks` 把宿主提供的任务清单和目录摘要注册到单个空闲会话。调用的 `argv` 逐项传递，宿主负责实际执行、限时和资源隔离。模型发起的调用须逐次审批。SDK 检查返回值中的提供方、包、代次、能力名和退出码。宿主需在所有关联会话结算后关闭并释放通道。示例见 [运行任务测试](tests/sdk_runtime_tasks_test.k)。

## A/B 验收

A 为冻结的 Rust 配对目录，B 为 K 配对目录中的 `bin`。每组使用不同的输出目录。记录双方二进制摘要、输入定义、计数、失败和原始测量。不得用重跑覆盖原始失败，也不要把不同源码或配对标识的数据相加作为同一次验收。

先用 Cargo 的 `--message-format=json` 从以下两个命令的 `executable` 字段取得集成测试程序路径。把它们分别赋给 `ACP_ANCHOR` 和 `TUI_ANCHOR`。必须保留相应 Cargo 的依赖目录与指纹。

```sh
cargo test --locked --no-run -p aster-acp --test acp_conformance_stdio --message-format=json
cargo test --locked --no-run -p aster --test tui_913_real_llm --message-format=json
just k-fixtures "$ACP_ANCHOR" "$TUI_ANCHOR" target/test-fixtures
just k-agent-release-test "$ACP_ANCHOR" target/evidence/agent-release
just k-agent-protocol-test "$ACP_ANCHOR" target/evidence/agent-wire
just k-sdk-test "$ACP_ANCHOR" target/evidence/sdk-inventory
```

在 `target/` 中创建本机路径配置。示例中的路径需对应实际构建。配置仅接收路径，禁止包含地址、密钥、单价和模型覆盖。

```json
{
  "baseline": "target/reference/bin",
  "candidate": "target/replacement/bin",
  "out": "target/evidence/run-01",
  "fixture": "target/test-fixtures/fixture",
  "publisher": "target/test-fixtures/publisher",
  "helper": "target/test-fixtures/helper",
  "anchor": "target/debug/deps/tui_913_real_llm-REPLACE_WITH_HASH",
  "test": "target/debug/deps/tui_913_real_llm-REPLACE_WITH_HASH",
  "lsp": "target/test-lsp/node_modules/.bin",
  "desktop_host": "apps/desktop/target/debug/aster-client",
  "browser_python": "target/playwright/bin/python",
  "browsers": "target/test-browsers",
  "browser": "target/test-browsers/REPLACE_WITH_PATH_TO_CHROMIUM_EXECUTABLE"
}
```

`anchor` 与 `test` 均可指向上面的 TUI 测试程序。前者用于链接终端视图观测器，后者直接运行仓库原有测试。LSP 目录需要 TypeScript 5.9.3 和 typescript-language-server 4.3.4。Desktop Web 验收使用本次检出中重新构建的前端和宿主，以及独立环境中安装的 Playwright 和 Chromium。应用原生签名与窗口级操作另行验收。

```sh
profile=target/profile.json
just k-replay protocol "$profile"
just k-replay providers "$profile"
just k-replay sessions "$profile"
just k-replay effects "$profile"
just k-retrieval-test "$ACP_ANCHOR" "$RUST_ACP" target/evidence/retrieval
```

以上为确定性回放。下列命令会使用真实模型并产生用量。只允许 `~/.aster/config.acl` 的 `kimi-03/k3.2-flash`。计量进程只向选定上游发请求，子进程在临时 HOME 和合成工作区使用一次性回环凭据。真实测试不得使用个人会话或工作区。图像、文档、代码、审批与错误样本均由测试生成。公开网页的可用性可能影响结果。

真实浏览器搜索通过单独的 kact 任务验收。A 需要启用 headless-search 的 Rust ACP，B 为 K ACP。四对任务分别选择 Google、百度、Bing 浏览器模式和 Brave 浏览器模式，使用临时受信任的 `search.headless.browser_path`，关闭自动下载。K 端在受信任配置明确指定浏览器、关闭自动下载且没有代理时使用普通网页读取权限。测试要求两端都没有额外授权提示。其他浏览器请求仍通过权限策略检查。普通搜索仍默认使用 Bing RSS 与 Wikipedia。外部引擎没有可用结果时保留失败。

```sh
just k-search-circuit "$ACP_A" "$ACP_B" target/evidence/search-circuit
just k-search-cascade "$ACP_A" "$ACP_B" "$MOLI_ARCHIVE" target/evidence/search-cascade
python3 scripts/kact/feature_report.py target/evidence/search-cascade --out target/evidence/search-cascade-summary
just k-search-headless "$ACP_A" "$ACP_B" "$MOLI_ARCHIVE" target/evidence/browser-search
python3 scripts/kact/feature_report.py target/evidence/browser-search --out target/evidence/browser-search-summary
```

即使任务发生引擎失败，仍应检查其封存记录并执行第二条命令。汇总记录模型使用量、浏览器和归档摘要、引擎选择、链接与结果数量。临时浏览器配置不能来自工作区 ACL。浏览器并发上限在单次搜索中生效，暂不共享跨会话标签池。

ACP 和 SDK 为每个会话分配独立的搜索熔断状态。每个引擎连续失败三次、连续返回空结果三次或出现限流、权限拒绝等特定错误时暂停。最近 20 次调用至少有 10 个样本后，失败率达到 50% 或至少 80% 的调用耗时达到 5 秒也会触发暂停。到期后只接纳一个探测，过期请求的结果不能重置当前状态。受信任配置可通过 `search { health { max_failures = 1 suspend_seconds = 120 } }` 调整连续错误和空结果阈值以及基础暂停时间。上游返回的重试提示优先。计数窗口固定为 20 次，不跨进程恢复。k-search-circuit 以真实 Kimi 模型连续调用工具，代理只拒绝指向合成测试所指定目标的 CONNECT，核验第四次调用没有建立连接且新会话不受影响。

受信任的搜索配置支持 `search { engine { wiki {} bing { enabled = false } } }` 与 `engine "wiki" { ... }` 两种写法。省略 engines 时按配置权重降序、同权重按名称排序。显式选择不会重新启用已禁用的来源，全部禁用时不会回退到内置引擎。回执用 selected_engines 记录选择，engine_outcomes 记录实际尝试。没有 search 块时全局超时默认 10 秒，有块但未填超时时默认 20 秒。单引擎上限受全局截止时间约束。配置中最多容纳 32 个引擎，每个名称最多 64 字节。当前覆盖 Aster、Bocha、AnySearch、Tavily、Firecrawl、TinyFish、Cloud Search（Exa/Brave/Serper）、DeepSeek、Doubao 全部 10 类原生搜索 API（21 路独立熔断槽位）、公开 HTTP/RSS（含 Bing / Bing China HTML 回退与反爬/主页校验）和 Moli 浏览器三层。

混合选择时按 API、公开 HTTP/RSS、浏览器的默认顺序执行所选引擎。受信任配置可用 `cascade_order = ["headless", "http", "api"]` 或 `cascadeOrder` 改变顺序。首次出现决定位置，遗漏的层级按默认顺序追加。各层平分剩余时间，每层在剩余时间允许时为结果汇总预留 100 毫秒。可用结果数达到 min(limit, 5)、独立主机数达到 min(limit, 3)、贡献引擎数达到 min(limit, 2) 时停止。浏览器只在执行该层时准备，权限仍按所选引擎提前检查。

选择 `engines = ["bocha"]` 时，在可信 search 块内配置 `engine "bocha" { api_key = env("BOCHA_API_KEY") }`。请求会发送至 `https://api.bochaai.com/v1/web-search`，可能产生费用。请求携带独立 Bearer 密钥、summary=true 和 count=10。设置 full_text_bytes 时会保留受限长度的摘要。缺少密钥会在请求前返回 provider_not_ready。自定义地址只能指向可信 HTTPS 或回环 HTTP 服务。

Bocha 对照试验使用隔离的 Rust 测试构建。Rust ACP 不转发该引擎的自定义地址，测试构建仅将 Rust 提供方默认地址替换为回环地址。只在本机运行该构建，不可作为发行基线。下面的命令需要新的输出目录、空闲的本机 48932 端口、可离线编译的 Cargo 依赖。模型请求使用真实 Kimi，搜索服务器只接受合成凭据。

```sh
just k-bocha-reference target/bocha-reference
just k-bocha-live target/bocha-reference/target/debug/aster-acp "$ACP_B" target/evidence/bocha
python3 scripts/kact/bocha_live.py target/evidence/bocha
```

选择 `engines = ["aster"]` 时，在可信 search 块内配置 `engine "aster" { api_key = env("ASTER_GATEWAY_KEY") }`。默认地址为 `http://127.0.0.1:8080/v1/search`，自定义 endpoint 仅接受 HTTPS 或回环 HTTP。查询和凭据会发送给配置的网关。缺少密钥时在发起请求前报告 provider_not_ready，不占用熔断器探测机会。收到 HTTP 401 时记录 provider_authentication。真实模型回归使用回环端点与独立合成密钥，覆盖单引擎、三引擎并用和局部配额失败。

指定 `engines = ["anysearch"]` 会通过 JSON-RPC tools/call 把查询发送给 AnySearch。默认地址为 `https://api.anysearch.com/mcp`。省略密钥会匿名请求。可在受信任的 search 块内添加 `engine "anysearch" { api_key = env("ANYSEARCH_API_KEY") }`。仅应将 endpoint 指向受信任的服务，使用密钥可能产生费用。AnySearch 解析结构化结果或编号 Markdown。HTTP 200 响应中的 JSON-RPC 错误、工具声明错误和嵌套配额提示也会影响对应引擎的健康状态。限流后等待重试窗口结束，允许一次探测请求，成功后恢复。四个 API 在同层顺序执行，平分剩余预算，使用独立的密钥、重试状态和截止时间。

显式指定 `engines = ["tavily"]` 或在可信配置中启用 Tavily 会向该服务发送公开查询，可能产生费用。默认端点为 `https://api.tavily.com/search`，未提供密钥时使用匿名模式。可在受信任的配置中使用以下写法。自定义端点只接受 HTTPS 或本机回环 HTTP。密钥和项目标识会发送到配置的端点，请先核对接收方。不会跟随重定向。

```hcl
search {
  engine "tavily" {
    api_key = env("TAVILY_API_KEY")
    project = env("TAVILY_PROJECT")
  }
}
```

以下测试使用真实 Kimi 模型，供应商响应和代理由本机夹具提供。每次运行使用新目录。覆盖匿名与合成凭据请求、429 后暂停、API 命中后停止、HTTP 失败后回退、响应中途超时和两个 API 的凭据隔离。审计只读取保留的计量记录。

```sh
just k-gateway-readiness-live "$ACP_A" "$ACP_B" target/evidence/gateway-readiness
python3 scripts/kact/gateway_readiness_live.py target/evidence/gateway-readiness
just k-anysearch-errors-live "$ACP_A" "$ACP_B" target/evidence/anysearch-errors
just k-anysearch-recovery-live "$ACP_A" "$ACP_B" target/evidence/anysearch-recovery
python3 scripts/kact/anysearch_errors_live.py target/evidence/anysearch-errors
python3 scripts/kact/anysearch_recovery_live.py target/evidence/anysearch-recovery
just k-anysearch-live "$ACP_A" "$ACP_B" target/evidence/anysearch
just k-anysearch-limit-live "$ACP_A" "$ACP_B" target/evidence/anysearch-limit
just k-mixed-provider-live "$ACP_A" "$ACP_B" target/evidence/mixed-provider
just k-tavily-body-live "$ACP_A" "$ACP_B" target/evidence/tavily-body
python3 scripts/kact/anysearch_live.py target/evidence/anysearch
python3 scripts/kact/anysearch_limit_live.py target/evidence/anysearch-limit
python3 scripts/kact/mixed_provider_live.py target/evidence/mixed-provider
python3 scripts/kact/tavily_body_live.py target/evidence/tavily-body
just k-tavily-live "$ACP_A" "$ACP_B" target/evidence/tavily
just k-tavily-limit-live "$ACP_A" "$ACP_B" target/evidence/tavily-limit
just k-tavily-cascade-live "$ACP_A" "$ACP_B" target/evidence/tavily-cascade
python3 scripts/kact/tavily_live.py target/evidence/tavily
python3 scripts/kact/tavily_limit_live.py target/evidence/tavily-limit
python3 scripts/kact/tavily_cascade_live.py target/evidence/tavily-cascade
```

用以下命令运行独立的六组真实 ACP 配对。场景在一次性计量 ACL 中写入合成配置，不修改用户配置。拒绝场景要求工具失败、引擎零执行和指定的模型回答。即使模型回答错误，仍能检查每组的 receipt_ok。

```sh
just k-search-settings "$ACP_A" "$ACP_B" target/evidence/search-settings
python3 scripts/kact/feature_report.py target/evidence/search-settings --out target/evidence/search-settings-summary
```

权重为 0、0.5、2.5 时分别测试指定文章和实际首条结果。两套任务分开运行，固定文章未出现时保留失败。首条任务同时检查三个名次的分数、引擎名、工具结果与回复。离线审计单列两臂首条链接是否逐字相同。下方第一条命令比较 Rust 与 K 排序器的默认和加权结果，两组均为离线合成输入。

```sh
just k-search-test "$ACP_ANCHOR"
just k-search-weights "$ACP_A" "$ACP_B" target/evidence/weights
just k-search-first "$ACP_A" "$ACP_B" target/evidence/first
```

离线复算已封存的浏览器配对可运行 `just k-browser-audit docs/evidence/code/2026-12-23-aster-k/B22-search`。输入目录应同时包含候选构建记录、形式化报告、证书与三份对照导出文件。审计核对两端模型、配对、回执、请求和令牌总量，并重算相对费用上界。审计通过只说明记录内部一致，外部引擎失败仍计入配对结果。

用 `just k-moli-archive "$MOLI_ARCHIVE" target/evidence/moli-release` 离线检查本机对应的真实发行包。使用 `crates/code/core/resources/moli-runtime-manifest.json` 中对应版本和架构的归档文件。测试对照 K 和 Python 独立读取的二进制摘要并重开缓存，不会执行浏览器。

Moli 组使用两端共享的发行清单和每对独立随机码。验证程序在隔离目录创建合成缓存和回执，关闭自动下载，检查 SDK 选择路径、版本、篡改拒绝，再将校验过的内容交给 Kimi 调用一次 read。合成文件不会执行。此组不覆盖下载、启动或网页渲染。MoliCache 模型假定回执目录可信，检查两个安装者的锁、发布中断和一次二进制损坏。它不证明验证后到执行前路径保持不变。

```sh
just k-agent-protocol-live "$ACP_ANCHOR" target/evidence/agent-live
just k-agent-protocol-cancel "$ACP_ANCHOR" target/evidence/agent-cancel
just k-agent-protocol-collision "$ACP_ANCHOR" target/evidence/agent-collision
# CORE_HEADLESS_RLIB 指向启用 headless-search 的 Cargo libaster_core-*.rlib，需保留同一次构建的 .fingerprint 和依赖
just k-agent-protocol-moli "$CORE_HEADLESS_RLIB" target/evidence/agent-moli
python3 scripts/kact/protocol_audit.py target/evidence/agent-moli
# 额外运行经发行清单校验的真实浏览器，只访问临时回环页面
just k-agent-protocol-render "$CORE_HEADLESS_RLIB" "$MOLI_ARCHIVE" target/evidence/agent-render
python3 scripts/kact/protocol_audit.py target/evidence/agent-render
python3 scripts/kact/protocol_audit.py target/evidence/agent-collision
python3 scripts/kact/protocol_audit.py target/evidence/agent-cancel
python3 scripts/kact/protocol_audit.py target/evidence/agent-live
just k-sdk-live "$ACP_ANCHOR" target/evidence/sdk-live 3
just k-sdk-report target/evidence/sdk-live target/evidence/sdk-redacted
python3 scripts/kact/sdk_report.py --audit target/evidence/sdk-redacted
just k-live smoke "$profile"
just k-live primary "$profile"
just k-live features "$profile"
just k-live protocols "$profile"
just k-live browser "$profile"
just k-live switch "$profile"
just k-live client-tui "$profile"
just k-live client-desktop "$profile"
just k-live native-tui "$profile"
just k-live-report target/evidence/run-01 target/evidence/run-01-export
just k-live-audit target/evidence/run-01-export
just k-endurance "$profile"
```

K SDK 的 `sdk::restrict_tools(app, id, names)` 只接受空闲会话及 JSON 字符串数组。名称按当前工具目录精确匹配，每次调用只能缩小范围。空数组关闭工具。重复、未知或无效名称使整次更新失败，原范围保持不变。限制同时应用于发给模型的工具定义和实际调用，不能替代参数检查与审批。宿主在重开会话后需重新设置范围。协议启动测试使用空数组，写入测试仅允许 `write` 和 `bash`，并单独检查文件、内容与命令。

协议重放冲突测试让普通启动提示词与恢复命令生成的文本完全相同。两端各执行三次真实对话。每次保存并重开会话，检查恢复请求被拒绝、原始命令仍可重放、没有多余的流式生成请求。冲突处理、回答精确性、计量完整性分别留证。

Agent 协议取消测试在工具开始运行后等待 200 ms 再发出取消，单独记录从发出请求到收到终态回执的耗时，并重新取消检查幂等性。另附的 Agent 协议实测包含启动和写入两类，每类三对，交换执行顺序。校验器在模型进程退出后使用 Rust 原协议读取两端回执与事件页。写入场景在临时 Git 仓库中预置已暂存、未暂存和未跟踪文件。模型写入单个合成文件后执行固定的只读校验。独立索引复算前后树摘要和二进制补丁，核对既有暂存内容。K 宿主将工作区补丁与运行记录写进同一份会话快照。写入试验在关闭和重开会话后再次读取补丁、核对字节并重放同一命令。K SDK 显式保存时将协议运行的有界事件窗口一并写入会话。写入测试还会在重开会话后对比事件页，忽略查询时刻。两端在保存前读取首条事件，重开后按游标每页续读三条直至空页。第二版报告记录页长和事件列表摘要，离线审计同时支持历史第一版报告。补丁上限为 4 MiB，读取时检查树标识、编码、字节数和摘要。离线审计复算脱敏账本中的模型、用量、配对、时延和结果，原始响应及工作区不会导出。

SDK 对照将 Rust 嵌入宿主和 K 嵌入宿主分别链接到各自实现。自动比对能力描述符仅确认目录一致。行为报告按场景列出配对结果、错误、模型响应、历史恢复、工具见证、计时和三类令牌。配对使用相同的合成输入。对照覆盖含连字符和纯字母数字的记忆任务，两个场景分开保留。缓存输入无拆分时保留原始总量。调试版 SDK 的时间只作诊断。`k-sdk-report` 先用逐次回执重算报告，再从导出白名单选字段并复算。`--audit` 离线校验导出文件、配对和指标，不读取 ACL。

`primary` 固定 200 个独立任务，各重复 3 次，每次随机分配两端的先后次序。按任务重采样，汇报配对差以及 95% 置信区间。单端 600 个样本不输出 P99。未缓存输入、缓存输入和输出分别计数。在两端共享非负单价、基线金额为正且无其他费用时，三类 B/A 比值的最大值是相对成本上界。没有单价不填写金额。缺失缓存拆分、整条请求缺失和零基线分别报告。未封存的 `primary`、`features`、`client-tui` 和 `client-desktop` 可在输入完全相同时追加 `resume` 参数。已封存的批次保持只读。

`switch` 在相同合成数据上运行 ABA、BAB。长测固定两端各一个进程和会话，每分钟采集健康与驻留内存，每两小时及首尾采集真实对话。可用第二参数指定调试秒数。短测或在输出的 `endurance/` 目录创建 `stop` 文件提前停止时，时长门槛保持关闭。

导出时校验构建身份、任务配对、模型和证据摘要。每次试验、每次请求与汇总分存为 `trials.csv`、`requests.csv` 和 `metrics.json`。缺失的用量不会按零计费。可用第三个参数指定已完成的阶段，例如 `"smoke switch"`。冒烟样本不能并入主测。

`k-live-audit` 可在没有模型配置的机器上只用上述三份文件复算。它校验 CSV 列、摘要、请求与试验的逐条对应、配对计数、令牌拆分、成本上界和按任务重采样的效果差。该步骤用于发现导出缺行和统计不一致。模型调用和构建身份仍需在测量主机上用 `k-live-report` 核对原始封存记录。

流式计量区分累计更新、字段缺省和显式 null。Messages 的输入按原始输入加缓存读写计算，Chat 和 Responses 的缓存属于输入总量。负数、倒退或超过输入总数的缓存拆分会拒绝整个更新。用回环协议适配器改变真实 Kimi 用量字段出现的帧，核对 ACP 回执。SDK 诊断单独记录允许的计数字段和缺失情况，不保存供应商返回的任意字段名或正文，不补零。SDK 若有失败，仍可导出已封存的数据。

```sh
just k-cache-delta-live "$RUST_ACP" "$K_ACP" target/evidence/cache-delta
python3 scripts/kact/cache_delta_audit.py target/evidence/cache-delta
just k-sdk-usage-live "$ACP_ANCHOR" target/evidence/sdk-usage 3
python3 scripts/kact/sdk_usage_trace.py --run target/evidence/sdk-usage target/evidence/usage-export
python3 scripts/kact/sdk_usage_trace.py target/evidence/usage-export
```

SDK 中间件按会话累计供应商返回的缓存读写量和报告次数。显式零计入报告次数，缺失字段和本地估算不计入。下面的核对覆盖首次会话和记忆提取，恢复后的请求属于新会话。A、B 任一端场景失败均返回非零，报告仍可复算。

```sh
just k-sdk-meter "$ACP_ANCHOR" target/evidence/sdk-meter 3
python3 scripts/kact/sdk_meter.py target/evidence/sdk-meter
```

SDK 对记忆提取事件用 `retention_error` 区分无错误（0）、模型输出结构错误（-2）、时间戳错误（-3）、存储提交失败（-4）、模型调用失败（-5）、拒绝或截断等不可用回复（-6）、取消（-7）。错误码不含用户正文。

从可信配置的 `search { engine "firecrawl" { api_key = "..." } }` 读取独立凭据。默认只查询搜索元数据。用下列命令构建仅供测试的 Rust 对照，复跑真实模型与回环搜索服务的端到端检查。

```sh
just k-firecrawl-reference target/firecrawl-reference
just k-firecrawl-live target/firecrawl-reference/target/debug/aster-acp "$K_ACP" target/evidence/firecrawl
python3 scripts/kact/firecrawl_live.py target/evidence/firecrawl
```

`protocols` 验收 Cursor 双向流、Gemini、Anthropic、OpenAI Responses、GLM、Kimi 与 OpenAI Chat 七条路径。`browser` 验收 Quark 的页面输入、读取工具、输出与清理。原生协议和页面适配器在隔离环境内将请求转成 Kimi 接口格式，GLM 保留消息体。推理全程使用上述 Kimi 模型。逐次绑定请求和响应的摘要，检查工具结果是否回到后续请求。两组只验证协议路径，无法证明第三方厂商在线服务可用，也不计入主测的延迟样本。单独调试可用 `just k-live-providers "$RUST_ACP" "$K_ACP" target/evidence/model-protocols` 和 `just k-live-browser "$RUST_ACP" "$K_ACP" "$CHROMIUM" target/evidence/browser`。

Desktop 以页面可见文本评分。额外记录渲染前消息、去空白结果和可见内容的摘要，在同一题上独立评分，用来定位 Markdown 等渲染差异。主测保留失败、连接断开和用量缺失。计量端记录上游响应摘要、结束帧与用量帧的写入结果。写入完成不能证明客户端已经消费了该帧。会话用量审计另用真实回执核对标题、结构化生成、子任务和并发后台任务，不能以会话中显示的数字代替全请求计量。

## 离线复算 ACP 对照

以下命令使用两个独立的 ACP 可执行文件和临时合成工作区。回放结果与真实 Kimi 对照分开统计。

```sh
just k-wire-test "$RUST_ACP" "$K_ACP" target/evidence/wire
just k-state-test "$RUST_ACP" "$K_ACP" target/evidence/state
just k-agent-test "$RUST_ACP" "$K_ACP" target/evidence/agent
just k-replay-audit target/evidence/wire
just k-replay-audit target/evidence/state
just k-replay-audit target/evidence/agent
```

每个目录保留 manifest.json、report.json 和 trials.jsonl。原始记录也可用 gzip 无损压缩为 trials.jsonl.gz。复算只接受完整样本，验证未压缩内容的摘要并核对配对、回包和汇总。报文检查从固定语料重建每条输入并校验回复，单列畸形输入的差异。会话和调度检查复核已记录的状态断言、两端轨迹、请求数和耗时。离线复算不能证明原始测试在哪台机器上执行过。

## kact 构建与发布演练

在 Apple Silicon 上用 kact 自托管执行本地打包，无需 Docker。K Core 作为库编入独立 ACP 和 CLI 随附的 ACP。两种包的构建标识和嵌入资源布局不同。

```sh
just k-dist                      # macOS、Windows、Linux GNU 各 x64 和 arm64，两种包
just k-dist standard acp         # 六个独立 K ACP 包
just k-dist native cli           # 本机 CLI 配对包
just k-dist win32-arm64 both     # 单个目标
just k-dist all both             # 另含 Linux musl 双架构
just k-dist kylin-x64 cli        # 沿用 Linux x64 CLI 归档别名
```

每次输出到新的 `target/k-dist-*`，全部回读校验后才写 `SHA256SUMS` 和 `manifest.json`。清单中的 `native: false` 需要目标机验收。所有本地包保留 `release_eligible: false`，不会更新线上渠道。交叉编译 CLI 还需要 cargo-zigbuild 和 cargo-xwin。

`.kact/products.json` 保留当前 CLI 六包、独立 ACP 五包及 Desktop 的 macOS ARM64 发行目标。Windows x64 Desktop 处于内部验证阶段。可另外构建 macOS Intel 与 Windows ARM64 的独立 ACP。交叉编译需 Zig 0.17.1、目标 Rust 标准库、对应平台 SDK 以及 Linux 的 llvm-readelf。K 版 Windows 使用 GNU ABI，配对的 TUI 使用 MSVC。Linux GNU 目标上限为 glibc 2.31，musl 另查静态 ELF。交叉编译成功本身不计原生平台通过。

```sh
just k-cross linux-x64
just k-linux-live "$LINUX_RUN" "$LINUX_EVIDENCE"
just k-account-live "$LINUX_RUN" "$ACCOUNT_EVIDENCE"
just k-wine-live "$WINDOWS_RUN" "$WINDOWS_EVIDENCE"
just k-runtime-audit "$LINUX_EVIDENCE"
just k-runtime-audit "$WINDOWS_EVIDENCE"
just k-windows-test
just k-cli-matrix target/cli-matrix
just k-cli-dist darwin-arm64 target/mac-pair
just k-pack-cli target/mac-pair target/mac-archive
just k-desktop-build darwin-arm64 target/mac-pair target/mac-desktop
just k-stage-acp "$ACP_RUN_DIRECTORIES"
just k-stage-cli "$CLI_ARCHIVE_DIRECTORIES" target/cli-rehearsal
just k-release-check aster-cli "$VERSION" "$STAGE" "$READBACK"
```

在 macOS ARM64 上运行 `just k-cli-matrix target/cli-matrix`，按产品清单串行构建六个 release-dist 配对，逐包解压验证后生成本地 rehearsal 目录。使用新目录重试时可运行 `just k-cli-matrix target/cli-retry target/cli-matrix`。构建失败的目标会重建，已完成的配对重新检查源文件、二进制、目标和 profile，再重新打包。已过期的配对会被拒绝。任何失败均阻止汇总更新清单。构建开始前检查 .kact/build.kcl 中的剩余空间下限，不会上传或写入公开渠道。

kact 的 Desktop 内部包从父仓库 HEAD 指向的 Desktop 提交导出临时快照，核对本机已安装的 pnpm 依赖锁与快照锁文件，构建后再次检查受版本控制的文件摘要。在客户端工作目录中尚未提交的修改不会进入该源码快照。Office 仍从父仓库构建，安装依赖的锁文件校验不覆盖所有安装文件。

macOS ARM64 上的 Windows CLI 配对探针分别使用两个无网络容器。TUI 使用 Wine 10，K ACP 使用 Wine 8。两次都只读挂载同一配对目录，检查两个入口的版本、帮助和构建标识。记录中的 wine64-separate 仅代表两个独立入口的兼容性，不能证明 Windows 同一宿主中的进程启动、终端或桌面联调。

Linux 与 Wine 测试在证据目录保存去除本机路径的 build.json 及其原始摘要。k-runtime-audit 离线核对候选身份、任务清单、模型、三类令牌、回复摘要和工具调用。执行架构、转译与 Wine 兼容层分别记录。

Linux 账号测试在无外部网关的临时容器里使用合成凭证、临时证书和测试地址。正向路径将请求转发到宿主 Kimi 计量端。两条负向路径分别检查证书域名不符和根证书不受信任，要求 ACP 返回错误、收到对应的 TLS 告警、无成功连接且无模型请求。正负两类单独计数。该验证不访问个人 Codex 或 Grok 账号，也不证明其线上服务可用。

目录列表在 POSIX 使用冒号分隔。独立 ACP 指向各目标含 `build.json` 的目录。CLI 指向各目标含 `receipt.json` 的目录。Linux 的 CLI 使用 cargo-zigbuild，Windows 的 CLI 使用 cargo-xwin。归档校验入口文件、同一 BUILD_ID、SHA256SUMS 及三份嵌入资源，拒绝多余文件。本地 CLI 发行矩阵使用外置 embedding，不启动 Docker。解包后在本机目标执行版本、帮助和构建标识探针。异平台仅检查内嵌标识，记录 `native-required` 并阻止整组进入发布演练。正式 CLI 工作流在各原生构建机执行探针和安装后新建会话检查。麒麟可选包复用 Linux x64 字节。Desktop 校验应用、ACP、采集助手、Office 资源和解包结果。

同一版本的本地回读可以使用 `just k-package-set` 复算。第一个参数是证据目录的公共前缀，脚本读取对应的 `-dist`、`-linkage`、`-packaged`、`-desktop-package` 与 `-smoke`。其余参数分别指向矩阵目录、两个 Desktop 制品目录和输出文件。命令校验制品摘要、配对身份及真实调用回执，已有的报告只核对、不覆盖。它不启动 GUI，也不检查生产签名。

```sh
just k-package-set docs/evidence/code/2026-12-23-aster-k/B57 target/k-dev/qa57-retry target/k-dev/qa57-desktop target/k-dev/qa57-win-desktop target/k-dev/qa57-set.json
```

若 Linux x64 客户端下载 ripgrep 失败，可将已验证的 15.0.0 静态 Linux x64 musl 可执行文件作为 `just k-cli-matrix` 第三个参数传入。使用新的输出目录，第二个参数指定先前矩阵目录。其他架构不会使用这个文件。

本地演练不会上传或改写正式渠道。GitHub 手动工作流 `k-candidate.yml` 复用构建脚本，可选六包构建和下载回查，只写验证制品。正式切换仍需按 [发布治理](../docs/release-governance.md) 完成签名、公证、制品和渠道验收。现有安装保留 Rust 基线。任何候选报告中的 `release_eligible=false` 都不能当作发布授权。
