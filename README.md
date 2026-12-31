<div align="center">
  <img alt="Aster" src="apps/web/public/tenant/aster/desktop.svg" width="144" height="144">

  <h1>Aster</h1>
  <p><strong>事实日志驱动的 Agent 执行与恢复内核（终端 · 桌面 · 云端集群 · 可嵌入）</strong></p>
  <p>把长程执行、崩溃恢复、危险操作防护、全链路观测与自我演进（RSI）建立在同一份不可变事实账本之上。</p>
  <p>简体中文 · <a href="README.en.md">English</a></p>

  <p>
    <a href="https://aster-ai-lab.github.io/aster/">官网与下载</a> ·
    <a href="#核心价值">核心价值</a> ·
    <a href="#适用场景">适用场景</a> ·
    <a href="#项目架构">项目架构</a> ·
    <a href="#快速开始">快速开始</a> ·
    <a href="#执行与恢复">执行与恢复</a> ·
    <a href="#上下文与知识">上下文与知识</a> ·
    <a href="#工具与扩展">工具与扩展</a> ·
    <a href="#客户端与长期任务">客户端与长期任务</a> ·
    <a href="#参与开发">参与开发</a>
  </p>
</div>

大模型擅长给出方案，但把方案真正安全落地——面对断电崩溃、危险命令不可重复执行、异步审批、文件冲突、大规模并发调度、成本归因与事后取证——需要一套确定性的执行内核（Harness）。
Aster 不靠易失的进程内存维护进度，而是用**只追加、可校验的事实日志（Fact Log）**统一驱动执行、恢复与验证。终端、桌面与嵌入式宿主共享同一套执行契约。

在项目中输入任务：

```text
修复配置解析的边界错误，只修改相关文件。
完成修改后运行相关测试。
最后列出改动、验证结果和仍未解决的问题。
```

| 使用方式 | 入口 |
| --- | --- |
| 终端编程 | Aster CLI：交互、项目工具、会话管理与断点恢复。 |
| 桌面工作区 | Desktop：任务交互、文件预览、文档与浏览器集成。 |
| 嵌入式与云端宿主 | Core / ACP：进程内嵌入或 stdio 协议接入、流式事件、运行控制与批量调度。 |

## 核心价值

传统 Agent 将执行进度保存在内存循环与挂起回调里，一旦崩溃、断网或并发重试，轻则前功尽弃，重则重复执行破坏性命令。Aster 将整个执行引擎收敛为一个**基于不可变事实日志的确定性状态机**：

```mermaid
flowchart LR
  L["不可变事实日志（JSONL + SHA-256 骑缝章）"] --> F["纯函数折叠 fold()：重建视图与债务"]
  F --> C["因果集合差 T \ C：跳过已完成动作"]
  C -->|"空集（静止 / 等审批 / 待核对）"| Q["安全退出，零内存占坑，随时恢复"]
  C -->|"两阶段工具执行（2PC）"| E["先刷盘 tool.prepared，再执行，最后落盘 tool.result"]
  E --> L
```

1. **执行与恢复同构，不怕崩溃、等待零占坑**
   每一步输入、推理、审批与工具结果都落盘为不可变事实。**正常推进与崩溃重启执行的是同一套 `resume` 逻辑**：从头折叠日志，按 `cause` 跳过已完成动作，直接接上下一步。等待人工批准或外部事件时无需常驻内存死等，随时关机、隔天批准即可无缝续跑。
2. **两阶段副作用提交（2PC），绝不瞎重试危险操作**
   工具调用先落盘 `tool.prepared` 并 `fsync`，真正执行后再写带 `prepared_digest` 与文件变化观测的 `tool.result`。若在执行窗口突然断电：只读工具（`replay_safe`）自动重放；危险写操作（`never_replay`）强制 **Fail-Closed** 停机拦截，必须由人类操作者核对现场后写入 `effect.reconciled`（模型永远无权伪造该事实）。
3. **密码学防篡改 + 改盘即废旧证，杜绝“假通过”**
   日志逐行计算增量 SHA-256 链式指纹（`LogCut`），任何 1 字节篡改或写残都会在重放时被拦截；工作区修改按路径字典序生成顺序无关的状态指纹（`effect_digest`），验证通过后只要再改哪怕一行代码，旧验证证据立刻自动失效，必须重新验证。
4. **面向长程任务的确定性守护，稳住真实环境成功率**
   在 Terminal-Bench 等 20–60 轮真实终端/容器长链路任务中，大量失败源于框架失忆、死循环、僵尸进程污染或提前假完成而非模型智力。Aster 基于事实日志提供**五重成功率防线**：压缩时提取确定性事实快照（不失忆）、`duplicate_tool_call` 与拒绝循环短路纠偏（不死循环）、有界输出 + artifact 分页（不撑爆上下文）、进程树级取消与副作用回执（不脏环境）、紧凑 KV Cache + PTC 批量编排（在限时/限步内走得更深）。
5. **K 后端与跨版本兼容验证**
   TUI 和独立桌面客户端通过 ACP 使用 K Core。Rust 实现保留给 SDK 用户和兼容性测试。两端沿用 ACP 协议和 JSONL 事实日志，切换前需要核对配对标识并验证会话恢复。参见 [K 开发说明](k/README.md)和[有界验证结果](docs/evidence/code/2026-12-25-scope-tree-hardening/OUTCOME.md)。

## 适用场景

| 场景 | 传统内存 Agent 的痛点 | Aster 事实日志 Harness 带来的优势 |
| --- | --- | --- |
| **Terminal-Bench 等长程真实环境评测与高难任务** | 多轮压缩后忘记改过什么；重复报错死循环耗干步数；超时留僵尸进程污染容器；测试后顺手再改一行却直接“假完成” | 确定性事实压缩不失忆、重复调用短路打断死循环、进程树回收不脏环境、`effect_digest` 堵死假完成；失败账本可按 `cause` 精确归因并截断重放，把框架掉分逐项清零 |
| **长程研发与高危运维** | 跑了几十分钟的大重构或迁移中途闪退/休眠即白干；重试脚本可能造成二次改库或删文件 | 断点精确续跑不浪费已耗 Token；危险操作半途断电自动刹车交由人工核对，宁停勿错 |
| **大规模云端 Agent 集群** | Worker 带状态不敢用廉价抢占式实例（Spot）；上万个等审批会话白占大量内存；重试风暴易引发脑裂双写 | Worker 彻底无状态、随时漂移；等待态 Scale-to-Zero 零占坑；双文件锁租约 + 幂等键 + 2PC 防脑裂；K 候选单进程峰值内存约 9 MB，显著提升单机密度 |
| **全链路观测、FinOps 与调试** | 监控日志与执行态割裂，出事只能翻碎文本猜原因；月底只见总账单、难拆浪费来源；难复现第 N 步偶发错误 | **账本即唯一真相源**：沿 `cause` 秒级根因归因；按轮次/工具/重试精准拆解 Token 成本；双锁支持无阻塞旁路只读监控；截断日志前缀即可做“时间旅行”定点复现与对照实验 |
| **RSI（递归自我改进）与数据飞轮** | 模型容易“先过测再偷改”或自我放行（Reward Hacking）；改坏环境后带着脏状态放大错误；多代演化难回溯血缘 | 改盘即废旧证、模型无权写入人工对账单；前缀分叉（`sessionPrefixFork`）零污染并行探索演化树；天然产出带客观盘面验证标签与人类纠偏（`steer`/审批）的高质量 RL/SFT 轨迹；新旧代内核凭形式化不变量安全热交接 |
| **企业合规审计与多 Agent 协作** | 事后无法自证日志未遭篡改，说不清谁批准了哪次变更；多 Agent 靠自然语言“传话”越传越失真 | 只追加账本 + SHA-256 骑缝章 + 文件变更前后哈希提供不可抵赖取证链；多 Agent 基于客观事实切片与盘面指纹无损交接 |

## 项目架构

<p align="center">
  <img src="assets/readme/aster-architecture.svg" width="100%" alt="Aster 架构：CLI 和 Desktop 经 ACP 调用 Core，Rust 宿主直接嵌入；Core 管理运行、知识、工具与完成判定。">
</p>

[K Core](k/packages/aster_core) 管理模型、工具、执行回执和完成判定，[K ACP](k/apps/aster-acp) 服务终端与独立桌面客户端。
[Rust SDK](crates/rust-reference/core/src) 保持嵌入接口，[Rust ACP](crates/rust-reference/acp/src) 用于对照测试。
命令执行默认通过宿主机工作区执行器直接运行，配合工作区路径与软链边界校验、有界输出捕获和进程树级取消清理。

## 快速开始

### 安装

macOS / Linux：

```bash
curl -fsSL https://raw.githubusercontent.com/aster-ai-lab/aster/main/scripts/install.sh \
  | bash
```

安装器会将安装目录加入 zsh 或 Bash 的启动配置。打开新终端后运行 `aster --version`。
如果要在当前终端使用，可执行安装器输出的 `export PATH` 命令。
自动化安装可用 `bash -s -- --no-modify-path` 跳过修改启动配置。

Windows（PowerShell）：

```powershell
irm "https://raw.githubusercontent.com/aster-ai-lab/aster/main/scripts/install.ps1" -OutFile "$env:TEMP\aster-install.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\aster-install.ps1"
$bin = Join-Path $env:LOCALAPPDATA 'Aster\bin'
[Environment]::SetEnvironmentVariable('Path', "$bin;" + [Environment]::GetEnvironmentVariable('Path', 'User'), 'User')
$env:Path = "$bin;$env:Path"
aster --version
```

本版 CLI 为 `0.5.0`，配套 Core／ACP `9.4.0`。Core 随源码标签交付，独立 ACP 归档可从同一个发布页下载。[CLI 0.5.0](https://github.com/aster-ai-lab/aster/releases/tag/aster-cli-v0.5.0) · [Core／ACP 9.4.0](https://github.com/aster-ai-lab/aster/releases/tag/aster-acp-v9.4.0) · [发布说明](crates/code/manual/RELEASE_9.4.0.md)

安装器校验归档成员、`BUILD_ID` 和 `SHA256SUMS`，安装配套的 `aster`、`aster-acp` 与 `embedding/`。手动解压 CLI 归档时，将两个程序和 `embedding/` 保留在同一目录。用 `ASTER_ACP_AGENT_BIN` 指定 ACP 路径时，分别对 `aster` 和指定的 ACP 可执行文件运行 `--build-id`，核对结果一致。

Linux 归档分 x86_64 与 arm64。安装器优先选择静态 musl 配对包（`linux-musl` / `linux-musl-arm64`）。glibc 兼容归档基线为 2.31（`linux` / `linux-arm64`，另有与 `linux` 字节一致的 `kylin-x86_64` 具名通道）。独立 ACP 也提供双架构 musl 静态包。

| 需求 | 参数 |
| --- | --- |
| 固定版本 | Unix：`--version X.Y.Z`；Windows：`-Version X.Y.Z` |
| 修改安装目录 | Unix：`--prefix DIR`；Windows：`-Prefix DIR` |
| 下载桌面安装包 | [官网下载区](https://aster-ai-lab.github.io/aster/#download) |
| 麒麟 V10 SP1 x86_64 缺少 WebKitGTK 4.1 | [构建和运行 Desktop 浏览器客户端](docs/desktop-kylin.md) |

### 配置模型

在 `~/.aster/config.acl` 写入配置。Windows 路径为 `%USERPROFILE%\.aster\config.acl`。
下面以 OpenAI API 为例：

```acl
default_model = "openai/gpt-4o"

providers "openai" {
  base_url = "https://api.openai.com/v1"
  api_key = env("OPENAI_API_KEY")
  models "gpt-4o" {
    name = "GPT-4o"
  }
}
```

macOS / Linux：

```bash
export OPENAI_API_KEY="你的 API 密钥"
```

PowerShell：

```powershell
$env:OPENAI_API_KEY = '你的 API 密钥'
```

使用兼容服务时，按服务端配置修改 `base_url`、模型 ID 和 `default_model`。
完整配置见 [ACL 示例](crates/code/agent.example.acl)。

#### 独立 Desktop 的第三方账号导入

在设置的「订阅账号」中开启「禁止所有账号导入」，可清除 Desktop 的导入请求，
并阻止受信任 ACL 中的 `import_accounts` 生效。ACP 默认不导入账号。允许导入时，
受信任配置和 `--import-accounts` 的授权合并，工作区不能自行授权。
`--deny-account-imports` 与 `--import-accounts` 同时出现会拒绝启动。
环境变量可以禁用来源或选择已授权的模型，不能单独开启导入。

更改设置后请重新加载模型，在发送前打开模型选择器核对上次加载的凭据来源和
服务主机。未报告的主机会标为未知。进行中的请求可能继续，旧会话会在下次
发送时重新加载。此设置保留显式配置的 API 密钥，也不限制宿主命令、工具和
外部客户端访问文件。夸克使用本机浏览器登录状态，需要单独允许账号导入。

默认可在 `~/.aster/logs/aster-acp.*.log` 中查找 `aster_acp::account_access`，
查看导入授权、成功、不可用、失败和拒绝记录。设置了 `ASTER_LOG_DIR` 时请查看
指定目录。关闭文件日志或过滤信息级别日志会影响记录。请勿直接分享整份日志。

### 启动

```bash
cd /path/to/your/project
aster
```

终端负责绘制 Aster 的文字。如需使用 [Fira Code](https://github.com/tonsky/FiraCode)，请先在运行终端的机器上安装该字体，再为运行 Aster 的窗口选择它。

| 终端 | Fira Code 设置 |
| --- | --- |
| macOS 终端、iTerm2 | 在「设置 → 描述文件（Profiles）→ 文本」中，将该配置的字体设为 `Fira Code`。 |
| Windows Terminal | 在当前配置文件的「外观 → 字体」中选择 `Fira Code`，也可在该配置的 JSON 中设置 `"font": { "face": "Fira Code" }`。 |
| kitty | 运行 `kitty -o 'font_family=Fira Code' aster`，为本次启动的窗口指定字体。 |

在本仓库的 macOS 终端标签页中，也可运行 `osascript scripts/terminal-fira-code.applescript "$(tty)"`。脚本只为当前标签页设置字体，成功时输出 `FiraCode-Regular`。

调整全屏终端尺寸时，输入框保留草稿。窄屏上仍可查看子任务名称与状态。

终端会用首项任务生成会话标题，并更新终端标签和会话列表。回合完成后，输入框空闲时可能显示一条下一步建议。按 Tab 或右方向键将建议放入草稿，编辑后按 Enter 发送。按 Esc 忽略建议。

指定工作区、模型或初始任务：

```bash
aster --cwd /path/to/your/project
aster --model provider/model-id
aster --cwd /path/to/your/project "列出仓库结构并说明主要入口"
```

会话内通过 `/model`、`/config` 切换模型配置。

需要让内置文件工具读写工作区外的文件时，可在本机为当前会话授权最多 8 个已有目录。YOLO 仍保留工作区边界。

- 在终端空闲时输入 `/add-dir <目录绝对路径>`。路径包含空格时直接输入完整路径，无需加引号。用 `/clear-dirs` 撤销全部额外目录。

请在请求中使用授权目录的绝对路径。撤销从下一轮生效。授权不会写入会话历史供重启后复用，也不会授予其他会话或定时任务。保留目录、符号链接和现有拒绝规则仍然生效。交互式 Shell 工具会检查命令参数中直接写出的绝对路径和上级目录路径。命令仍以本机用户权限运行，这项检查无法隔离进程，也无法限制程序内部的全部文件访问。

指定配置文件时设置 `ASTER_CONFIG`。

### 更新与卸载

```bash
aster update --check
aster update
aster update --version X.Y.Z
```

`aster update` 通过 CLI 稳定通道检查版本，并沿用当前运行二进制的分发类型（静态 musl 或 glibc）。更新完成后重启 Aster。旧更新器无法处理新增归档成员时，重新运行安装器以安装完整的配对程序与资源目录。[CLI 稳定通道](https://github.com/aster-ai-lab/aster/releases/tag/aster-cli-stable)

macOS / Linux 卸载默认安装：

```bash
rm -f ~/.local/bin/aster ~/.local/bin/aster-acp
rm -rf ~/.local/bin/embedding
```

Windows（PowerShell）：

```powershell
$bin = Join-Path $env:LOCALAPPDATA 'Aster\bin'
Remove-Item -Force -ErrorAction SilentlyContinue "$bin\aster.exe", "$bin\aster-acp.exe"
Remove-Item -Recurse -Force -ErrorAction SilentlyContinue "$bin\embedding"
```

配置与会话数据保留在 `~/.aster`，可按需单独删除。

## 执行与恢复

<p align="center">
  <img src="assets/readme/core-execution.svg" width="100%" alt="Core 执行流程：运行准入后，FactRun 读写事实日志、调用模型与工具，完成判定核对当前变更和证据；取消与收尾由原运行负责。">
</p>

### 运行所有权与取消

- **场景**：命令还在写文件，用户停止后立即提交新任务。
- **为什么需要**：关闭输出流不会结束命令，旧任务可能干扰新任务。
- **原理**：准入时绑定运行身份与取消令牌，由原执行器收尾后释放许可。[源码](crates/rust-reference/core/src/agent_api/conversation_runtime/owned_worker.rs)

只读、幂等且声明可安全取消的工具即使一直挂起，取消也能结束等待。

### 事实日志与恢复

- **场景**：工具执行中途进程崩溃、机器被抢占、或需要异步等待人工审批后跨天续跑。
- **为什么需要**：只存对话文本无法确认工具是否已产生副作用，盲目重试会造成重复写入或数据损坏；内存挂起等待也会随进程退出而断裂。
- **原理**：`FactRun` 以不可变 JSONL 事实日志为唯一状态源，通过双文件锁（`run-owner` 运行租约 + 瞬时 `writer` 锁）隔离并发写并放行外部只读观测；执行工具前先落盘 `tool.prepared` 再写入绑定 `prepared_digest` 的 `tool.result`；重放时按 `cause` 跳过已提交动作，未决危险债务强制拦截直至宿主/操作者写入 `effect.reconciled`（模型无权调用），证据不足则记录负向溯源 `recovery.unproved`。[源码](crates/rust-reference/core/src/fact_control.rs) · [对账](crates/rust-reference/core/src/fact_control/effect_reconciled.rs) · [K 对等实现](k/packages/aster_core/effect_log.k)

用 `aster --resume <会话 ID>` 重开指定会话。事实记录或 `LogCut` 链式指纹损坏时停止自动恢复，TUI 会显示原因。工具副作用待核对时保留恢复状态，并暂停进一步写入。[ACP 恢复](crates/rust-reference/acp/src/agent/resume.rs)

TUI 重启无响应的 ACP 前会先关闭连接，给原进程留出结算回执的时间。回执仍缺失时，使用 `/recover` 在同一工作区打开一份可编辑的只读核对草稿。草稿会等待你发送，原会话和未确认的回执可继续查阅。

### Meta Harness

- **场景**：只读问答、代码修改和长程任务使用不同执行策略。
- **为什么需要**：复制多套循环会让权限、预算和完成规则分叉。
- **原理**：组件共享事实日志并组合动作，权限与完成检查由内核保留。ACP 只开放预定义组合。[源码](crates/rust-reference/core/src/meta_harness.rs)

### 配置与权限

- **场景**：打开陌生仓库，仓库配置声明了 MCP 命令和权限。
- **为什么需要**：项目内容不能替用户启动进程、使用凭据或扩大权限。
- **原理**：区分可信宿主层与工作区层；运行冻结权限，执行时优先检查拒绝规则。[配置](crates/rust-reference/acp/src/config.rs) · [权限](crates/rust-reference/core/src/permissions/policy.rs)

### 宿主机命令执行与工作区边界

- **场景**：允许模型运行本地构建、测试和 Shell 命令，同时防止越界访问或遗留僵尸子进程。
- **为什么需要**：工作区中的符号链接或越界路径可能指向外部敏感文件，异常中断后若不清理进程树会留下孤儿进程持续写盘。
- **原理**：内置宿主机执行器直接运行命令（不依赖 OS 进程沙箱），配合工作区路径与软链越界校验、权限姿态与拒绝规则、有界输出捕获，以及 Unix 进程组 / Windows Job Object 级取消清理。[源码](crates/rust-reference/core/src/sandbox/native.rs)

macOS 清理限于进程组，`setsid()` 脱离的后代不在回收范围。

### 工具回执与输出

- **场景**：调用超时，或工具返回大段错误与日志。
- **为什么需要**：未知效果不能盲目重试，长输出会挤占上下文。
- **原理**：按调用身份记录成功、失败、取消或未知；限制展示量，保留内容通过 artifact 分页取回。[回执](crates/rust-reference/core/src/fact_control/receipts.rs) · [输出](crates/rust-reference/core/src/tools/result_transform.rs)

### 完成判定

- **场景**：测试通过后，模型又修改了一行代码。
- **为什么需要**：旧测试结果不能证明最终文件通过，文字声明也不能充当证据。
- **原理**：验证或宿主豁免绑定当前 `effect_digest`，同时核对未决效果与子任务。无变更且无未决义务时允许答复结束。[源码](crates/rust-reference/core/src/harness_loop.rs)

### 工作策略与评审

- **场景**：修复者声称已处理评审意见，但被审查的文件已经变化。
- **为什么需要**：修复声明不等于复核通过，旧评审不能覆盖新内容。
- **原理**：意见绑定策略、目标内容与适用步骤；`addressed` 和 `accepted` 分别记录。[源码](crates/rust-reference/acp/src/engineering.rs)

### 模型适配与结构化输出

- **场景**：切换模型服务，或要求答案符合固定 JSON 结构。
- **为什么需要**：协议不匹配和输出格式错误都会使后续调用失败。
- **原理**：按协议创建客户端；JSON Schema 校验不通过时有限修复，任务完成另行判定。[协议](crates/rust-reference/core/src/llm/factory.rs) · [输出](crates/rust-reference/core/src/agent_api/structured_output_runtime.rs)

### 预算与调度

- **场景**：模型反复调用工具，或并行子任务占满模型容量。
- **为什么需要**：重复尝试会耗尽资源，后台工作也可能长期抢不到执行机会。
- **原理**：分别限制轮次、时间和静默等待；共享配额控制并发，等待较久的任务提升优先级。[预算](crates/rust-reference/core/src/fact_control.rs) · [调度](crates/rust-reference/core/src/task_scheduler.rs)

## 上下文与知识

<p align="center">
  <img src="assets/readme/knowledge-capabilities.svg" width="100%" alt="上下文与能力分开装配：指令、检索、记忆组成模型输入；Skill、MCP、Task 与程序化调用使用运行绑定的执行权限。">
</p>

### 上下文装配

- **场景**：项目指令、检索片段、记忆和工具结果同时进入输入。
- **为什么需要**：重复与过期内容会挤掉有效信息，单一来源可能占满上下文。
- **原理**：按来源更新、去重排序，分配条数与 token 预算；路径规则按目标注入。[装配](crates/rust-reference/core/src/context/assembler.rs) · [路径规则](crates/rust-reference/core/src/path_instructions.rs)

### 压缩交接

- **场景**：长会话接近模型窗口，任务仍有未完成步骤。
- **为什么需要**：直接删除历史会丢失约束和待核实操作。
- **原理**：摘要之外单独保留指令、目标与未决义务，原事实继续存储；摘要失败时使用有界回退。[源码](crates/rust-reference/core/src/fact_control/compaction.rs)

### 混合检索

- **场景**：既要按概念找实现，也要精确定位符号，文件还在变化。
- **为什么需要**：语义相近不等于名称命中，旧索引也不能代表当前源码。
- **原理**：融合精确、词法、结构与语义排名；返回前重读文件，校验摘要和片段范围。[查询](crates/rust-reference/core/src/workspace/retrieval/hybrid_query.rs) · [校验](crates/rust-reference/core/src/workspace/retrieval/verification.rs)

### 记忆

- **场景**：跨会话复用已确认的项目约定。
- **为什么需要**：过时版本和未经核实的推测会污染后续判断。
- **原理**：工作、会话和长期记忆分层；V2 按命名空间、修订号和激活证据控制召回。[分层](crates/rust-reference/core/src/memory.rs) · [V2](crates/rust-reference/core/src/durable_memory.rs)

## 工具与扩展

<p align="center">
  <img src="assets/readme/edit-verification.svg" width="100%" alt="编辑与验证：读取当前文件，用唯一内容块定位，在内存完成整组替换，经过版本检查写入，再为当前变更收集验证证据。">
</p>

### 内容块编辑

- **场景**：读文件后行号发生偏移，或同一代码块出现多次。
- **为什么需要**：按旧行号或模糊位置修改，可能误伤相邻逻辑。
- **原理**：默认唯一内容匹配，整组替换先在内存试应用，再携带读取版本写入。语法正确性由修改后的检查确认。[源码](crates/rust-reference/core/src/tools/builtin/edit.rs)

<p align="center">
  <img src="assets/readme/extensions-delegation.svg" width="100%" alt="扩展与委派：父运行冻结权限、能力和预算，Skill、Task、MCP 和 PTC 使用各自执行方式，子运行继承边界并回传结果与效果。">
</p>

### 子代理与工作流

- **场景**：并行查调用链、修改独立模块，再汇总结果。
- **为什么需要**：共享全部历史会相互干扰，独立授权又可能突破父任务限制。
- **原理**：子任务使用独立上下文，继承权限、沙箱、共享预算与取消；后台结果和写入仍需观察。[源码](crates/rust-reference/core/src/tools/task.rs)

验证子任务超时后，父任务会收到收尾阶段取得的副作用观察结果。副作用核对完整时，父任务可以继续写入。

### Skill

- **场景**：复用团队写作规范，或运行一套限定工具的检查流程。
- **为什么需要**：操作说明不需要额外代理，专用流程又需要收窄工具范围。
- **原理**：指令型 Skill 无工具声明时返回内容；声明工具时启动受限子运行，并组合父级权限。[源码](crates/rust-reference/core/src/tools/skill.rs)

### MCP

- **场景**：连接数据库、代码托管服务或本地辅助进程。
- **为什么需要**：外部工具接口不同，发现工具也不代表已获授权。
- **原理**：统一连接与工具投影，绑定服务器命名空间，再进入运行权限检查；仓库声明先取得信任。[管理器](crates/rust-reference/core/src/mcp/manager.rs) · [信任](crates/rust-reference/acp/src/config.rs)

### 程序化工具调用

- **场景**：读多个文件、筛选结果，再按固定规则调用下一项工具。
- **为什么需要**：确定的流程逐步交给模型，会增加往返与中间输出。
- **原理**：模板或 QuickJS 脚本调用允许列表内工具，保留运行上下文，并限制调用数、内存、输出与时间。[源码](crates/rust-reference/core/src/tools/program_tool.rs)

### 能力代际

- **场景**：任务执行期间，插件更新或 MCP 工具发生变化。
- **为什么需要**：同名工具更换实现后，原运行的授权与结果可能不再对应。
- **原理**：运行租用固定能力代际，按 Session、Run、Subtask、Turn 管理许可与清理；新代际供后续准入使用。[源码](crates/rust-reference/core/src/capability)

## 客户端与长期任务

<p align="center">
  <img src="assets/readme/acp-goal-lifecycle.svg" width="100%" alt="ACP 与长期任务：客户端提交请求，ACP 装配 Core 会话并转换事件；权限和表单返回客户端，长期目标按状态、预算与证据决定下一片，取消与收尾由原运行负责。">
</p>

### ACP 协议适配

- **场景**：终端与桌面共用内核，但显示与宿主服务不同。
- **为什么需要**：界面逻辑进入 Core，会让 Rust 嵌入者依赖桌面环境。
- **原理**：stdio 请求映射到 `AgentSession`，事件按身份转换为文本与工具状态；额外能力走闭集扩展。[协议](crates/rust-reference/acp/src/agent/protocol.rs) · [事件](crates/rust-reference/acp/src/agent/turn.rs)

### 审批与表单

- **场景**：同时等待命令授权和业务选择。
- **为什么需要**：普通聊天回复难以确定对应哪次调用，也不能直接形成永久授权。
- **原理**：请求与回答按 ID 配对；只有显式 `allow-always` 才按工作区保存受限命令规则。[交互](crates/rust-reference/acp/src/agent/permission_ask.rs) · [审批学习](crates/rust-reference/acp/src/approval_learning.rs)

### 宿主工具

- **场景**：桌面需要 Office、扫描页读取和浏览器面板，终端未必具备。
- **为什么需要**：展示宿主没有的能力，会产生无法执行的调用。
- **原理**：按宿主声明注册工具，再检查运行权限；Office 产物保存后重开验证，浏览器导航与页面控制分别授权。[源码](crates/rust-reference/acp/src/agent/session_open.rs)

### 长期目标

- **场景**：迁移任务跨多轮执行，中途还要等待确认。
- **为什么需要**：一轮回复结束不代表目标完成，重复尝试也不代表新进展。
- **原理**：目标拆为多个 Run，tick 按计划版本、等待条件、进展、验收证据和预算决定下一步。[源码](crates/rust-reference/core/src/goal_control/continuation.rs)

重开会话时，活动 Goal 恢复已接受的待办，已取消的 Goal 保留取消状态。TUI 用英文显示固定界面文案，用户内容保持原文。顶部显示 Goal 状态，收起 Tasks 后仍显示完成进度。用 `/goal status` 查看完整状态。

### 无人值守

- **场景**：批处理或评测运行，没有用户在场回答。
- **为什么需要**：交互等待会卡住任务，自动重试又可能无限消耗资源。
- **原理**：宿主提供明确的确认与问答策略，在总时限内有限重试并保存结果；运行结束不代替业务验收。[源码](crates/rust-reference/acp/src/unattended.rs)

## 构建特性与启用条件

| Core profile | 编译内容 |
| --- | --- |
| `minimal` | 执行循环、工作区工具、身份、事件与治理接口。 |
| `local-code`（默认） | 增加持久词法索引、grep trigram 候选过滤与网页 PDF 文本提取。 |
| `scientific` / `full` | 增加 SQLite 持久记忆向量与浏览器搜索。`full` 是 `scientific` 的别名。 |

构建特性只决定代码是否可用，运行配置与宿主绑定决定是否启用：

- ACP 显式依赖 Core 的 `local-code`。浏览器搜索使用 ACP 的 `headless-search` 特性。默认的 `local-code` 包含 `ptc`，用于编译 QuickJS 程序化工具调用。嵌入宿主可通过 `disable_builtin_tools` 接管工具集。
- ACP 默认构建包含 SVG 图像处理、账号导入代码和嵌入资产；账号导入仍需显式选择。
- CLI 发行构建从同目录 `embedding/` 加载资产，本地默认构建保留内嵌资产。
- ACP 工作区语义检索需要启用 `workspace_retrieval.local_cpu`；嵌入资产存在不代表语义索引已经启用。
- V2 记忆需要宿主提供存储、命名空间与召回策略。Office、浏览器和插件按宿主能力装配。

定义见 [Core Cargo 特性](crates/code/core/Cargo.toml)、[ACP Cargo 特性](crates/code/acp/Cargo.toml)与[发布规范](docs/release-governance.md)。

## 参与开发

从仓库根目录使用固定 Rust 工具链。

```bash
just build
just code --cwd /path/to/project
```

`just build` 构建原版 TUI 和内置 K Core 的 K ACP，输出配对目录。`just code` 校验源码和配对后启动。
独立桌面客户端的本地开发构建也使用这套后端。需要 Python 3.11 或更高版本，详见 [K 开发说明](k/README.md)。
`just build-rust` 和 `just code-rust` 显式选择 Rust 对照。根目录直接运行 Cargo 只构建终端客户端，不会生成可分发的配对包。正式渠道仍须完成[发布验收](docs/release-governance.md)。
桌面客户端按各自仓库的说明安装前端依赖和平台工具。

| 开发任务 | 命令或入口 |
| --- | --- |
| 启动独立的 Aster 桌面客户端（首次运行自动初始化 `apps/desktop`） | `just desktop` |
| 启动独立的 ToWork 客户端 | `just towork` |
| 嵌入 Core 与接口说明 | [Core](crates/rust-reference/core/src/lib.rs) · [手册索引](crates/code/manual/README.md) |
| 共享界面与文档工具 | [UI](packages/ui) · [Office 文档](apps/web/content/docs/office/current/) · [Form](packages/form) |
| 官网与文档 | [apps/web](apps/web) |

Aster Desktop 和 ToWork 分别管理品牌、数据及更新包。Studio 在[独立仓库](https://github.com/aster-ai-lab/studio)中维护。
开发约定见 [AGENTS.md](AGENTS.md)与[仓库宪章](.specify/memory/constitution.md)，交付规则见[发布规范](docs/release-governance.md)。

缺陷反馈提交到 [Issues](https://github.com/aster-ai-lab/aster/issues)，附操作系统、复现步骤、预期结果及去除凭据后的日志。

## 许可证

仓库根许可证为 [MIT](LICENSE)。各组件及第三方材料遵循各自许可证与来源声明。
