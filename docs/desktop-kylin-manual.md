# 银河麒麟 V10 原生 Desktop 手动构建与排错

本文记录一套已在银河麒麟 V10 SP1 2503 x86_64 上验证的 Aster Desktop 0.8.1 手动方案：在 Ubuntu 24.04 容器中编译 Tauri 主程序，再打包为使用 GNOME 50 运行时的 Flatpak。它适用于只有麒麟 Linux 构建机、暂时不能运行官方 kact 工作流的情况。

需要完整产品发布物（包括同源 ACP、Office、前端资源和双架构检查）时，优先使用[官方原生候选包工作流](desktop-kylin-native.md)。本文的手动路径只构建 Desktop 主程序，不能替代完整发布验收。

## 问题定位

这类故障主要发生在用户态图形库及其 ABI，不要求升级内核或显示驱动。实测麒麟系统提供 GLib 2.64 和 WebKitGTK 4.0，而 Desktop 0.8.1 的锁定依赖启用了 GLib 2.70，并要求：

- `webkit2gtk-4.1`
- `javascriptcoregtk-4.1`
- `libsoup-3.0`
- GTK 3 和 Ayatana AppIndicator

这些依赖不是改几个 pkg-config 文件名就能互相替代的。WebKitGTK 4.0 与 4.1、libsoup 2 与 3 的 ABI 不同，强行链接会把故障推迟到启动阶段，或者造成窗口、输入法和进程退出异常。

先在宿主机记录实际情况：

```sh
cat /etc/os-release
uname -m
ldd --version | head -n 1
pkg-config --modversion glib-2.0
pkg-config --modversion webkit2gtk-4.0
pkg-config --modversion webkit2gtk-4.1 javascriptcoregtk-4.1 libsoup-3.0
flatpak --version
docker --version
```

最后一条 `pkg-config` 在缺少新库的机器上应当报错，这正是容器和 Flatpak 要解决的问题。

## 解决思路

```text
Desktop 源码
    │
    │  Ubuntu 24.04 构建容器
    │  Rust + GLib 2.80 + WebKitGTK 4.1 + libsoup 3
    ▼
原生 Aster 二进制
    │
    │  Flatpak 打包
    │  GNOME 50 运行时 + Ayatana 托盘库
    ▼
麒麟上的原生窗口
```

编译容器提供头文件、pkg-config 元数据和链接环境；Flatpak 在运行阶段提供同一套新 ABI。宿主机继续保留原内核、系统编译器、glibc、GTK 和 WebKitGTK，不需要替换 `/usr/lib` 中的库。

不要采用以下做法：

- 把 `webkit2gtk-4.0.pc` 复制或改名为 `webkit2gtk-4.1.pc`。
- 给 WebKitGTK、libsoup、GLib 或 glibc 建立跨版本符号链接。
- 用其他发行版的系统库覆盖麒麟的 GTK、glibc 或显示驱动。
- 只在宿主机安装新开发头文件，却仍让程序加载旧运行库。

## 构建前准备

本文命令针对 x86_64，并假设已安装 Docker、Flatpak、Node.js 24 和 pnpm 10。Node.js 与 pnpm 只用于生成嵌入二进制的 Web 前端；可以使用用户目录中的版本，不必升级系统包。

```sh
git clone https://github.com/aster-ai-lab/desktop.git aster-desktop
cd aster-desktop
```

需要逐项复现实测版本时，检出本次验证的提交；构建其他版本时跳过这一步，并根据仓库的工具链配置调整下文 Rust 版本。

```sh
git checkout 82ad0fb8db2cbf4e95d141fbef1c525e1957eb7c
pnpm --dir apps/web install --frozen-lockfile
pnpm --dir apps/web build
```

确认前端产物存在，再开始 Rust 构建：

```sh
test -f apps/web/dist/index.html
```

## 在 Ubuntu 24.04 容器中编译

下面的镜像配置保留了本次成功构建所使用的系统包。镜像约 2.4 GB，后续不再需要构建时可以删除。

```sh
docker build --platform linux/amd64 \
  --build-arg RUST_VERSION=1.97.1 \
  -t aster-kylin-build:24.04 -f - . <<'EOF'
FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG RUST_VERSION=1.97.1

RUN apt-get update && apt-get install -y --no-install-recommends \
    binutils bubblewrap build-essential ca-certificates cmake curl \
    dbus dbus-x11 extra-cmake-modules fcitx-bin fcitx-module-dbus \
    fcitx-pinyin fcitx-ui-classic file flatpak git \
    libayatana-appindicator3-dev libclang-dev libdbus-1-dev \
    libgdk-pixbuf-2.0-dev libglib2.0-dev libgtk-3-bin libgtk-3-dev \
    libjavascriptcoregtk-4.1-dev librsvg2-dev libsoup-3.0-dev \
    libssl-dev libwebkit2gtk-4.1-dev libxkbcommon-dev \
    libxkbcommon-x11-dev make nasm patchelf perl pkg-config \
    protobuf-compiler python3 python3-pip xvfb xauth xdg-dbus-proxy \
    xz-utils \
    && rm -rf /var/lib/apt/lists/*

ENV CARGO_HOME=/opt/rust-toolchain \
    RUSTUP_HOME=/opt/rustup \
    RUSTUP_TOOLCHAIN=${RUST_VERSION}

RUN curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs \
    | sh -s -- -y --profile minimal --default-toolchain "${RUST_VERSION}" \
    && /opt/rust-toolchain/bin/rustup component add rustfmt \
    && /opt/rust-toolchain/bin/rustc --version

ENV PATH=/opt/rust-toolchain/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
WORKDIR /src
EOF
```

先检查实际参与构建的库，避免容器意外读取宿主机头文件：

```sh
docker run --rm --platform linux/amd64 aster-kylin-build:24.04 \
  pkg-config --modversion glib-2.0 webkit2gtk-4.1 \
    javascriptcoregtk-4.1 libsoup-3.0 gtk+-3.0
```

本次实测结果依次为 GLib 2.80.0、WebKitGTK/JavaScriptCoreGTK 2.52.6、libsoup 3.4.4、GTK 3.24.41。APT 软件源更新后版本可能变化，应以当次输出为准。

在 Desktop 仓库根目录执行：

```sh
root=$PWD
mkdir -p "$HOME/.cache/aster-desktop-cargo"

docker run --rm --platform linux/amd64 --user "$(id -u):$(id -g)" \
  -v "$root:/src:rw" \
  -v "$HOME/.cache/aster-desktop-cargo:/cargo:rw" \
  -e CARGO_HOME=/cargo \
  -e CARGO_TARGET_DIR=/src/target/desktop-kylin-x86_64 \
  -e CARGO_BUILD_JOBS=2 \
  -e RUSTFLAGS='-C target-cpu=x86-64' \
  -w /src aster-kylin-build:24.04 \
  bash -euo pipefail -c \
  'export PATH=/opt/rust-toolchain/bin:$PATH; cargo build --locked --release -p aster-desktop'

test -x target/desktop-kylin-x86_64/release/Aster
```

`CARGO_BUILD_JOBS=2` 用于降低内存峰值，可按机器内存调整。挂载用户缓存和指定容器内用户可以避免在源码目录留下 root 所有的文件。这里只生成二进制，不调用 Tauri 的 deb/AppImage 打包器，因此不会把 Ubuntu 的包依赖写进麒麟安装包。

## 准备 GNOME 50 Flatpak 运行时

确认用户级 Flatpak 能取得运行时：

```sh
flatpak remotes --user
flatpak install --user flathub org.gnome.Platform//50
```

如果机器尚未配置 Flathub，先按本机软件源策略配置可信远程仓库。离线机器需要提前部署 `org.gnome.Platform/x86_64/50`；后面的单文件 `.flatpak` 不包含这套运行时。

## 打包原生 Flatpak

继续在 Desktop 仓库根目录执行。脚本从同一个 Ubuntu 24.04 镜像提取 Ayatana/dbusmenu 托盘库，因为 GNOME Platform 不附带这些库。应用 ID 与 Desktop 的 Tauri 配置一致，均为 `ai.aster.client`。

```sh
root=$PWD
version=0.8.1
binary="$root/target/desktop-kylin-x86_64/release/Aster"
out="$root/target/desktop-kylin-flatpak"
work="$out/build"
repo="$out/repo"
bundle="$out/Aster-$version-kylin-x86_64.flatpak"
app_id=ai.aster.client

rm -rf -- "$work" "$repo"
rm -f -- "$bundle" "$bundle.sha256"
mkdir -p "$out"

test -x "$binary"
flatpak build-init "$work" "$app_id" org.gnome.Platform org.gnome.Platform 50
install -Dm755 "$binary" "$work/files/bin/Aster"
install -Dm644 "$root/apps/desktop/src-tauri/icons/128x128.png" \
  "$work/files/share/icons/hicolor/128x128/apps/$app_id.png"

install -Dm644 /dev/stdin "$work/files/share/applications/$app_id.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Aster
Comment=Desktop client for coding agents
Exec=Aster
Icon=ai.aster.client
Categories=Development;Utility;
Terminal=false
EOF

mkdir -p "$work/files/lib"
docker run --rm --platform linux/amd64 --user "$(id -u):$(id -g)" \
  -v "$work/files/lib:/out:rw" aster-kylin-build:24.04 \
  sh -c 'for name in \
    libayatana-appindicator3.so.1 \
    libayatana-indicator3.so.7 \
    libayatana-ido3-0.4.so.0 \
    libdbusmenu-gtk3.so.4 \
    libdbusmenu-glib.so.4; do \
      cp -L "/usr/lib/x86_64-linux-gnu/$name" "/out/$name"; \
    done'

flatpak build-finish "$work" --command=Aster \
  --share=network --share=ipc \
  --socket=x11 --socket=wayland --socket=pulseaudio --device=dri \
  --filesystem=home --filesystem=xdg-download \
  --env=PATH=/app/bin:/usr/bin:/bin:"$HOME"/.local/bin:"$HOME"/.kimi-code/bin \
  --talk-name=org.freedesktop.portal.Desktop \
  --talk-name=org.freedesktop.portal.Documents \
  --talk-name=org.freedesktop.portal.FileChooser \
  --talk-name=org.freedesktop.Notifications \
  --talk-name=org.kde.StatusNotifierWatcher \
  --own-name='org.kde.StatusNotifierItem.*'

flatpak build "$work" ldd /app/bin/Aster >"$out/ldd.txt"
cat "$out/ldd.txt"
! grep -q 'not found' "$out/ldd.txt"

flatpak build-export "$repo" "$work" 50
flatpak build-bundle "$repo" "$bundle" "$app_id" 50
(
  cd "$out"
  sha256sum "$(basename "$bundle")" >"$(basename "$bundle").sha256"
)
```

这里的 `--filesystem=home` 和 `--share=network` 权限较大，用于让 Desktop 找到用户已安装的官方 Agent CLI、项目及配置。安装或分发前应重新审查权限；不需要访问整个主目录的部署应进一步收紧。

`ldd` 必须在 Flatpak 构建环境中运行。直接在麒麟宿主机对二进制运行 `ldd`，只能反映宿主机的库，不能证明 Flatpak 内依赖完整。

## 安装和检查

```sh
cd target/desktop-kylin-flatpak
file=Aster-0.8.1-kylin-x86_64.flatpak
sha256sum -c "$file.sha256"
flatpak install --user -y "./$file"
flatpak info --user ai.aster.client
flatpak run ai.aster.client
```

另开终端检查进程和原生窗口：

```sh
flatpak ps --columns=application,pid
wmctrl -l
```

窗口标题应为 `Aster`。打开 About 页面核对版本，再检查项目历史、Skills 和设置页面是否能加载及切换。这些检查能区分原生 Tauri 窗口与浏览器打开的回环地址页面。

## 常见故障

### 容器编译仍提示 GLib 版本过低或找不到 WebKitGTK 4.1

在实际构建容器内重新运行 `pkg-config --modversion ...`。如果容器外成功、容器内失败，检查是否把宿主机 `PKG_CONFIG_PATH`、`PKG_CONFIG_SYSROOT_DIR` 或 `/usr` 挂载进了容器。Cargo 命令必须留在 Ubuntu 容器中执行。

### 启动时报 `GLIB_2.70`、WebKitGTK 或 libsoup 符号错误

确认启动命令是 `flatpak run ai.aster.client`，并检查：

```sh
flatpak info --user ai.aster.client
```

`Runtime` 应为 `org.gnome.Platform/x86_64/50`。直接执行 `target/.../Aster` 会重新使用宿主机旧库，不能用于验收 Flatpak 包。

### `ldd.txt` 出现 `not found`

先确认五个 Ayatana/dbusmenu 库已复制到 `$work/files/lib`，再检查运行时架构和应用架构是否都是 x86_64。不要从宿主机复制旧库凑齐链接结果；应使用构建 Ubuntu 24.04 二进制时相同 ABI 的库。

### `flatpak build-init` 或安装时提示没有 GNOME 50

列出已安装运行时：

```sh
flatpak list --user --runtime --columns=application,branch,arch
```

必须先安装 `org.gnome.Platform` 的 `50` 分支。单文件包只包含应用，离线导入不会自动补齐运行时。

### 进程存在但窗口不出现

检查桌面会话变量和打包权限：

```sh
printf 'DISPLAY=%s\nWAYLAND_DISPLAY=%s\n' "$DISPLAY" "$WAYLAND_DISPLAY"
flatpak info --user --show-permissions ai.aster.client
```

至少需要 IPC、当前会话对应的 X11/Wayland socket；图形加速需要 `--device=dri`。这些权限允许应用使用现有显示服务，不要求更换显示驱动。

### 窗口正常，但 Agent CLI 或真实会话不可用

检查 Flatpak 的 `PATH`、主目录访问权限和对应 Agent 的官方 ACP 命令。实测旧版 Aster ACP 9.2.7 不支持 Desktop 所需的 `--desktop-catalog`，仅启动窗口不能证明真实模型会话可用。升级或更换 Agent/ACP 前应单独核对版本兼容性，不要把它误判为图形库问题。

## 本次实机验证范围

| 项目 | 结果 |
| --- | --- |
| 系统 | Kylin Desktop V10 SP1 2503，20250430 x86_64 |
| 内核 | 5.4.18-142-generic |
| Desktop 源码 | `82ad0fb8db2cbf4e95d141fbef1c525e1957eb7c` |
| 应用版本 | 0.8.1 |
| 构建环境 | Ubuntu 24.04，Rust 1.97.1 |
| 运行环境 | GNOME Platform 50 Flatpak |
| 二进制 SHA-256 | `2dc9e0641e70ab661aedbb8387215a0a643a0af5899043e45306f4959a86a8e0` |
| Flatpak SHA-256 | `e40f9c94c3126b730011bf835532f32be49c7c54e8bf4f11a1abcd097be9071a` |
| 已验证 | 完整链接检查、用户级安装、原生窗口启动、About 版本、项目历史、Skills、设置页面加载与切换 |
| 待验证 | 真实模型会话、中文输入法、托盘、自动启动、自动更新、所有宿主代理的网络访问 |

以上校验值只对应列出的源码和当次手工包。换机后应重新构建、检查权限并完成实际 Agent 验收，不能仅凭相同 SHA-256 推断其他来源安装包可信。
