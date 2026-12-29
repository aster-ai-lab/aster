# 银河麒麟 V10 SP1 原生桌面候选包

本地 kact 工作流为 x86_64 和 ARM64 构建独立的 Tauri 桌面安装包。每个产品有自己的应用 ID、图标、启动命令和配置。安装包使用 GNOME 50 Flatpak 运行时提供 WebKitGTK 4.1，不需要系统浏览器。

只有麒麟 x86_64 构建机、只需要 Desktop 主程序或需要逐项排查旧图形库时，可参考[手动 Docker 构建与 Flatpak 排错指南](desktop-kylin-manual.md)。该社区路径只补充主程序打包方法，不替代这里的完整产品构建和验收。

## 构建

在 Apple Silicon macOS 上准备 仓库 [.kact/products.json](../.kact/products.json) 指定版本的 kact、已初始化的产品子模块、Bun、pnpm、Python 3、Zig、cargo-zigbuild、pkg-config 和仓库固定的 Rust 工具链。安装所选的 Rust GNU/Linux 目标和 Office 所需的 WASM 目标。使用能通过 kact SSH 和 SCP 访问的本地 Debian 或 Ubuntu 虚拟机，首次构建需要可用的 APT 索引和网络。虚拟机可用于两个架构的打包，无需模拟执行目标程序。

从仓库根目录运行，先把变量改成实际虚拟机名和用户名。已启动的虚拟机可跳过启动步骤。

```sh
vm=linux-builder
login=ubuntu
kact vm start "$vm"
kact vm ssh --user "$login" "$vm" 'uname -m'
kact workflow_dispatch -W .kact/desktop-kylin.yml -j kylin \
  -P self-hosted=-self-hosted --action-offline-mode --env PATH="$PATH" \
  --env KYLIN_VM="$vm" --env KYLIN_USER="$login" \
  --env KYLIN_STAGE=build --env DESKTOP_ARCH=all
```

仅构建单个目标时，把 `all` 改为 `x64` 或 `arm64`。如果虚拟机是专为这次任务启动的，结束后运行 `kact vm stop "$vm"`。

首次运行从 Debian 12 签名索引解析目标架构依赖，按 SHA-256 校验下载并缓存到 `target/desktop-linux/sysroot-<arch>`。既有 Linux 编译缓存可复用。虚拟机中缺少 Flatpak 或 OSTree 时，工作流把工具解包到临时目录，退出时清理。全流程不需要 Docker。

`KYLIN_STAGE=package` 只打包已有的主程序、前端资源、ACP 和引擎。打包前会检查对应架构的 `target/desktop-acp/linux-<arch>/`。这里需要从当前源码构建、内置嵌入模型的 K ACP 和配套构建记录。可在仓库根目录单独检查已有产物。

```sh
python3 scripts/build-desktop-acp.py linux-x64 --verify
python3 scripts/build-desktop-acp.py linux-arm64 --verify
```

只打包一个架构时只需检查该架构。若源码已变化、构建记录缺失或出现 `Source closure mismatch`，请用 `KYLIN_STAGE=build` 重新构建。

## 安装和验收

产物目录为 `dist/kylin-x64/` 和 `dist/kylin-arm64/`。在对应架构的麒麟机器上确认 Flatpak 可用，且能取得 `org.gnome.Platform//50`。单文件包不包含运行时，离线环境须先部署运行时。以下命令以 x86_64 为例，版本号换成实际构建版本。

```sh
cd dist/kylin-x64
file=Aster-0.8.2-kylin-x64.flatpak
sha256sum -c "$file.sha256"
flatpak install --user "./$file"
flatpak run ai.aster.client
```

安装包允许访问用户主目录和网络。安装前请核对来源和权限。构建会重新导入安装包，校验文件、架构和启动入口。发布前还需在两种架构的麒麟桌面上分别验证启动、输入法、模型对话、托盘及 Office 文档读写。本工作流不更新现有发布通道。
