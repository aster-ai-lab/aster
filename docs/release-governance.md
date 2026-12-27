# 构建与发布规范

本仓库在一个 Git 历史中维护多个产品。Git tag 只标识源码提交，不自动标识产品；因此每个发布流程必须使用自己的标签命名空间和更新通道，不得依赖仓库级 GitHub Latest 发现产品更新。

## 标签与 Latest

| 产品或用途 | 标签 | 发布内容 |
| --- | --- | --- |
| Aster 桌面版 | `vX.Y.Z` | 桌面安装包；通用 `v*` 命名空间只属于 Aster 应用 |
| Aster CLI | `aster-cli-vX.Y.Z` | 同源码构建的 `aster` 与 `aster-acp` 成对归档及 `latest.json` |
| Core／ACP | `aster-acp-vX.Y.Z` | Core／ACP 源码版本与 ACP 平台归档；标签与归档前缀一致 |
| 桌面滚动通道 | `desktop-updates` | `desktop-latest.json` 指向版本化的签名更新归档 |
| CLI 滚动通道 | `aster-cli-stable` | 指向当前版本化 CLI Release 的 `latest.json` |

历史标签 `a3s-code-v*` 与短暂使用的 `aster-v*`（Core／ACP）不再接收新发布；既有归档可按「已发布内容的修正」迁到 `aster-acp-v*`，且必须保持同一提交与同一 SHA-256。迁移完成后删除旧 Release 与旧 tag，不得并存两套同版本地址。

禁止创建名为 `latest` 的 Git tag 或 Release。GitHub 的「Latest」是 Release 标记，不是标签名；字面 tag `latest` 与 `/releases/latest` 语义冲突，属于历史错误入口，发现即删。

只有 Aster 桌面版的版本化 Release 可以标记为仓库 Latest。Core／ACP、CLI 和滚动通道发布必须显式使用 `--latest=false`，不得改变 Latest。

GitHub Latest 上的 `latest.json` 是旧版 CLI 安装器和更新器的兼容入口。新版客户端不得读取该地址。每次发布新的 CLI stable 版本时，必须同时更新 `aster-cli-stable/latest.json` 和当前 Aster Latest Release 上的兼容 `latest.json`；清单始终指向版本化 `aster-cli-vX.Y.Z` Release，不指向滚动通道中的二进制。

## 保留与清理

每个产品线的**版本化** Release 默认只保留当前版与上一版（共 2 个），便于回滚；更早的版本化 Release 与对应 tag 应删除。滚动通道 tag（`desktop-updates`、`aster-cli-stable`）永久保留，但通道上的历史二进制同样只保留当前与上一版所引用的归档。

| 保留 | 删除 |
| --- | --- |
| 当前与上一版 `vX.Y.Z`（桌面，含仓库 Latest） | 更早的桌面版本化 Release／tag |
| 当前与上一版 `aster-cli-vX.Y.Z` | 更早的 CLI 版本化 Release／tag |
| 当前与上一版 `aster-acp-vX.Y.Z` | 更早的 Core／ACP 版本化 Release／tag；全部 `a3s-code-v*`／`aster-v*`（Core／ACP） |
| `desktop-updates`、`aster-cli-stable` 及各自当前清单 | 字面 tag／Release `latest`；通道内超出保留窗口的旧归档 |

清理顺序：先确认通道清单与仓库 Latest 仍指向保留窗口内的版本与 SHA-256，再删 Release，最后删远程 tag。清理后必须复核公开下载地址、Latest 归属和两个更新通道。

## 构建边界

- 从仓库根目录使用固定 Rust 工具链和锁文件构建。
- CLI 的 `aster` 与 `aster-acp` 必须从同一干净提交构建、验证并成对发布；归档同时携带共享 `BUILD_ID` 和 `SHA256SUMS`。
- CLI Linux 归档按架构拆分：`linux` 为 x86_64，`linux-arm64` 为 aarch64；二者均以 glibc 2.31 为基线。同时发布静态 musl 配对归档 `linux-musl`（x86_64）与 `linux-musl-arm64`（aarch64）：两者与 glibc 归档来自同一提交、携带同一 `BUILD_ID`，但不依赖宿主机 glibc。发布前用 `tests/cli_musl.py` 验证两个二进制均无 `PT_INTERP`、动态依赖表与 `GLIBC_*` 引用，保留 RELRO 和不可执行栈，并真实启动 `--version`／`--help`。
- `kylin-x86_64` 是银河麒麟桌面 V10 SP1 x86_64 的具名分发通道，不是第二种二进制：由 `release-aster-cli.yml` 从同一 `linux` 归档字节级复制产生，`publish-aster-cli.sh` 校验两者 SHA-256 相同，禁止在该名称下发布不同 ABI 或不同构建身份的产物。`scripts/install.sh` 在麒麟 x86_64 上优先选择该键，清单不含该键时回退 `linux`，以便继续安装旧版 Release。
- 桌面版从 `apps/desktop` 构建并更新 `desktop-updates`；安装包版本与 Core／ACP 版本相互独立。
- Core／ACP 通过 `release-code.yml` 构建。只有 `aster-acp-vX.Y.Z` tag 可以触发该流程，tag 版本必须与两个 Cargo 包版本一致，并存在对应的 `crates/code/manual/RELEASE_X.Y.Z.md`。归档文件名使用同一前缀（`aster-acp-vX.Y.Z-<platform>.*`）。
- Core／ACP 的 `linux` 归档保留 x86_64 glibc 构建作为兼容回退；`linux-musl` 与 `linux-musl-arm64` 分别是 x86_64、aarch64 的静态 musl 产物，不依赖宿主机 glibc。发布前必须验证产物没有 `PT_INTERP`、动态依赖表或 `GLIBC_*` 版本引用，保留 RELRO 和不可执行栈，并在对应架构的 Linux 上真实运行 `--version` 与 `--help`。
- 不得从有未提交修改或未完成指定平台验证的工作树发布。发布记录必须能定位到准确源码提交。

## 发布顺序

### Core／ACP

1. 在干净提交上完成 Core／ACP 验证并更新版本与发布说明。K Core 和 ACP 共用 `k/k.kcl` 的项目版本。更新后用固定 K 编译器重新生成 `k/k.lock`，核对 ACP 的版本输出与 Rust 兼容版本。分支验收运行 K 原生单测、冻结证明、TLC 和原生传输测试。
2. 推送 `aster-acp-vX.Y.Z`，不要推送裸 `vX.Y.Z`，也不要再使用已退役的 `aster-vX.Y.Z` / `a3s-code-vX.Y.Z`。
3. 由 `release-code.yml` 完成平台构建和 Release 创建；该流程固定 `--latest=false`。五个原生目标均使用 `scripts/kact/release_acp.py` 构建独立 K ACP，解包核对唯一成员、源码标识、许可和版本，并执行真实的本地回环对话。Rust 兼容构建保存在独立目录，禁止上传。

### Aster CLI

1. 用 `release-aster-cli.yml` 构建平台归档。Aster CLI 包含 `aster`、`aster-acp`，以及离线 Model2Vec 资产目录 `embedding/`（`aster-acp` 发行构建关闭 `bundled-embedding`，运行时从该目录加载）。命令执行由 Core 内置的本地宿主执行器（进程组回收与有界输出捕获）提供，不再依赖 ksandbox、sandbox companions 或 kbox MicroVM。
   CLI 正式构建通过 `scripts/kact/release_cli.py` 使用 K 与 KTUI 编译终端，并配对 K Core 和 K ACP。打包和回读时核对构建提交、源码清单、客户端锁文件与原生回执。每个平台必须原生运行配对探针，再解包校验摘要、K 许可声明及 ACP 新建会话。交叉构建产生的 `native-required` 记录不能作为发布依据。旧版 Studio 和 Rust 对照保留独立构建入口。
   在发布机上下载同一构建 run 的归档到 `dist/`，设置 `GH_REPO`、`BUILD_SHA`、`ARTIFACT_RUN_ID`，从干净的对应提交运行 `bash scripts/publish-aster-cli.sh`。
   发布脚本先核对归档来源提交的分支资格与归档成员，再生成草稿。当前版本要求六个标准归档（四个原有平台加 musl 双架构），带 `kylin-x86_64` 具名别名时为七个；musl 归档缺失或只缺一种架构均禁止发布。任一失败均禁止创建或上传 Release。
2. 检查草稿的提交、归档成员、版本和 SHA-256 后，发布 `aster-cli-vX.Y.Z`。
3. 运行 `release-aster-cli-channel.yml`，输入相同的 `X.Y.Z`。该流程拒绝草稿或预发布版本，验证清单后更新 `aster-cli-stable` 和 Aster Latest 上的旧客户端兼容清单。

如果已有 CLI 标签运行的 macOS 冷构建超时，在 `main` 上手动运行
`release-aster-cli.yml`，将该运行 ID 填入 `artifact_run_id`，并启用
`warm_macos_cache`。这个分支以原标签的源码预热 macOS 缓存。预热通过后，
重跑原标签运行中失败的 macOS 作业，再使用该标签运行的完整归档走发布流程。

#### CLI 更新器兼容

- **通道清单**：`latest.json` 的 `assets` 可增加新平台键；已发布更新器必须忽略未知键，不能因未知平台拒绝整份清单。musl 双架构现为新版本的必需键，`release-aster-cli-channel.yml` 检查六个标准平台齐全，只允许 `kylin-x86_64` 作为可选键。`scripts/install.sh` 在 Linux 上优先选择 musl 归档，旧清单缺键时回退 glibc；`aster update` 按运行二进制的 libc 选择配对通道。
- **具名通道与更新器**：`kylin-x86_64` 只影响 `scripts/install.sh` 的资产选择；`aster update` 按 `channel_for()` 继续使用 `linux`，因为两个归档字节相同。不要为具名通道改动更新器的平台映射，否则会破坏「未知键可忽略」这一兼容承诺。
- **归档成员**：新增*必需*成员（如 `embedding/`）会使更旧的更新器无法解包。不要假设 `aster update` 能跨越这类布局变更；公告中写明用 `scripts/install.sh` / `scripts/install.ps1` 重装，或先发过渡版本。
- **禁止**为迁就旧更新器而跳过未知归档成员后仍报告成功：会装出缺文件的半套 pair。

### Aster 桌面版

从 v0.7.0 开始，桌面版基于 `apps/desktop`，自 v0.7.1 起 macOS 包内置 Aster ACP，其他智能体仍使用本机安装。Studio 的 `desktop-stable` 通道和 `release-aster-desktop.yml` 发布工作流已停用。不要从旧通道回退或把新包发送给旧客户端。

v0.8.0 起，Aster Desktop 和 ToWork 分别构建 macOS、Windows、Linux 的 ARM64 和 x64 安装包。各自使用独立名称、图标、应用标识、配置和发布仓库。旧版发布仍保留当时的目标集合。

1. 在签名机上核对干净的客户端提交、父仓库 gitlink 及 ACP 源码标识。运行各自的 Rust 和前端检查、`just desktop-shared-check`，使用本地 kact 工作流 `.kact/desktop-release.yml`、`.kact/desktop-windows.yml` 和 `.kact/desktop-linux.yml` 构建。每个目标均需核对主程序、内置前端、Office 资源、同架构 ACP 和 AsterDive。核对 ToWork 的 `towork.acl`，该配置不得进入 Aster 包。
2. macOS 逐架构核对版本、架构、应用标识、图标、麦克风权限及 Aster 的 Assets.car。使用 Developer ID、时间戳及 hardened runtime 签名内置 ACP 与 AsterDive，再使用项目 entitlements 签名外层应用。公证、装订并验证应用后，制作带 Applications 链接的 DMG，单独签名、公证并装订。只读挂载并核对签名、Gatekeeper 与三个可执行文件的内容。
3. 将同一应用以产品名对应的 .app 为唯一根目录打包为 `产品-X.Y.Z-macos-架构.app.tar.gz`，解包复核签名、公证票据与可执行文件。安装包文件名中的架构使用 `arm64` 或 `x64`。
4. 解包 Windows NSIS 安装包与 Linux Debian 包，检查安装路径、版本、架构、主程序内容及内置组件。主程序允许 Tauri 的包类型标记从 UNK 变为 NSS 或 DEB。核对 ACP 的 SHA-256、版本与构建标识。安装包分别使用 `产品-X.Y.Z-windows-架构-setup.exe` 与 `产品-X.Y.Z-linux-架构.deb`。
5. 分别计算六个安装包的 SHA-256。对 macOS 更新归档、Windows 安装包和 Linux 安装包用本机私钥执行 Tauri `signer sign --app-version X.Y.Z -f "$KEY_PATH" "$ARCHIVE"`，用应用内置的 `updater.pub` 验签。Tauri 更新签名与 Authenticode 独立。私钥不进入仓库和发布资产。
6. 在父仓库对应提交创建 Aster 的 `vX.Y.Z` 草稿，上传六个安装包和校验文件、两个 Mac 更新归档、六份 .sig 和来自 `aster-cli-stable` 的 CLI 兼容 `latest.json`。逐一比对资产摘要后发布为 Latest。ToWork 的草稿和资产只提交至 ToWork 私有仓库，使用独立的 `desktop-latest.json`，保留该客户端的更新策略。
7. 公开下载验证后，最后更新 Aster 的 `desktop-updates` 中的 `desktop-latest.json`，保持 `--latest=false`。清单包含 `version`（无 v）、`notes`、`pub_date`（UTC）和 `platforms`。平台键由 `darwin`、`windows` 或 `linux` 与 `aarch64` 或 `x86_64` 用连字符连接。每项的 `url` 指向版本化 Release 的更新包，`signature` 使用对应 .sig 文本。复核线上清单、签名和 CLI 兼容入口，再刷新官网快照。通道失败时重用已发布字节。

## 已发布内容的修正

- 不得把已发布 tag 移到另一个提交，也不得替换已发布二进制来冒充原版本。
- 标签命名空间错误可以在保持同一提交、同一二进制和同一 SHA-256 的前提下迁移 Release；验证新地址后再删除旧 tag。
- 滚动通道和明确约定的兼容清单可以更新；版本化归档的历史校验值不得因此改变。
- 修正后必须验证公开下载地址、Latest 归属和两个更新通道，而不能只检查 Release 页面标题。

## 分支卫生

默认分支只有 `main`。远程功能／修复／杂务分支在对应 Pull Request **合并或关闭后删除**；已完成发布的 `release/*` 分支在版本化 tag 与 Release 就绪后删除（提交由 tag 保留，勿依赖长期 release 分支）。

| 保留 | 删除 |
| --- | --- |
| `main` | 已合并 PR 的头部分支 |
| 仍打开的 PR 头部分支 | 已关闭且不打算再开的 PR 头部分支 |
| （无长期 `release/*`） | tip 已包含在对应产品 tag 中的 `release/*`；`ahead=0` 的陈旧实验分支 |

禁止把 `release/*` 当作第二个长期集成线。发布专用修复应先回到 `main`，或确认已打进版本化 tag 后再删分支。仓库应开启「PR 合并后自动删除头部分支」，避免再堆积已合并分支。

`tests/release_governance.py` 固化上述命名空间、通道地址、保留策略和 CLI 通道发布行为；主 CI 与 CLI 发布预检都必须运行该测试。

## 运行时组件锁与打包链路

`package_runtime_components.py` 的 `COMPONENTS` 与所有 runtime component lock 必须**同步修改**：组件从清单移除时，lock 中对应条目必须删除，不能只改名。0.2.1 发布事故即由此产生——`99aa11588f` 移除了 sandbox 组件，却只把 lock 条目从 `aster-sandbox` 改名为 `kbox`，`validate_pin` 因组件集合不符在打包最后一步拒绝所有 lock。三份 lock 需保持一致：`apps/studio/resources/runtime-components.lock.json`、`plugins/registry/locks/runtime/darwin-arm64.json`（本地 registry 镜像）与官方 `aster-ai-lab/plugins` 仓库的 `registry/locks/runtime/darwin-arm64.json`；保留组件的 SHA-256 身份不得改动。

`tests/runtime_component_locks.py` 校验 lock 与 `COMPONENTS` 的组件集合、结构合法性以及各 lock 间 SHA 身份一致。调整组件清单时运行该测试，并用 `verify_runtime_registry.py` 对官方 Registry 的 Office 与 OCR 做真实匿名安装复验。轻量包仍保留内置文档组件的兼容 pin，并在成品归档中核验文档资产。

本机在智能体沙箱内打包时，SwiftPM 的嵌套 `sandbox-exec` 与批量删除保护属于**会话级环境限制**，不是产品缺陷，不得为此在产品构建脚本中加入沙箱绕过逻辑。可发布版本优先由 `release-aster-desktop.yml`（`macos-15` + Node 24.12）构建；本机应急只允许使用临时 fixture（构建进程 PATH 注入 `swift build --disable-sandbox`、把构建产物目录移走备份而不是删除），且 fixture 不得进入产品源码或已发布二进制。
