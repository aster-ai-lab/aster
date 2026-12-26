# 银河麒麟 V10 SP1 x86_64 上使用 Desktop 浏览器客户端

适用于无法安装 WebKitGTK 4.1、JavaScriptCoreGTK 4.1 和 libsoup 3 的系统。
原生 Tauri 窗口仍需要这些库。这里构建独立 Desktop 的 `aster-client`，
在本机运行同一套 Rust 服务和 Web 界面，使用已有浏览器打开。托盘、原生窗口和
桌面更新器不在此路径内。此方案仍需在 V10 SP1 2503 实机验证。

## 从 CI 获取候选包

维护者可手动运行 [Desktop Kylin browser candidate](https://github.com/aster-ai-lab/aster/actions/workflows/desktop-kylin.yml)。
仓库需分别配置仅可读取 Studio 和 Desktop 仓库的 `STUDIO_READ_TOKEN` 和
`DESKTOP_READ_TOKEN`。流程使用主仓固定的子模块版本，在 Ubuntu 24.04 上
验证静态链接、嵌入资源、本地认证和浏览器会话恢复。通过后保留 7 天构建产物，
不发布到更新通道。解压 Actions 下载的 ZIP 后，在空目录中执行

```sh
tar -xzf aster-client-kylin-x86_64.tar.gz
sha256sum -c aster-client.sha256
```

确认校验通过后，继续下方的麒麟目标机步骤。

## 在 Linux x86_64 构建机上

构建机可以与麒麟目标机分开。使用主仓固定的 Desktop 和 Studio 子模块，
需要对应的读取权限。准备 Rustup、Node.js 24、pnpm 10、Bun、Python 3.11+、
Zig 和 cargo-zigbuild。交叉构建检查使用了 Zig 0.17.1 和 cargo-zigbuild 0.24.1。
以 Ubuntu 24.04 为例，在主仓根目录执行

```sh
sudo apt-get install build-essential perl pkg-config
git submodule update --init -- apps/desktop apps/studio
rustup target add wasm32-unknown-unknown
(cd apps/desktop && rustup target add x86_64-unknown-linux-musl)
bash scripts/build-desktop-kylin-client.sh
```

脚本先构建 Office 和前端，再将静态资源嵌入客户端。它检查 Office 文件、
x86_64 静态链接、实际返回的首页和入口脚本，并在临时目录中验证本地登录。
成功后记下 SHA-256。默认输出为
`apps/desktop/target/x86_64-unknown-linux-musl/release/aster-client`。
只将这个文件复制到目标机，不要复制配置、会话或凭据。

## 在麒麟目标机上

使用支持 ES2022 的本机浏览器。在文件所在目录运行

```sh
sha256sum aster-client
```

与构建机输出核对一致后再运行

```sh
chmod +x aster-client
./aster-client agents
./aster-client serve --open
```

保持文件名 `aster-client`。使用内置 Aster 选项时，请先按
[CLI 安装说明](https://github.com/aster-ai-lab/aster/blob/main/README.md#安装)安装配套的 `aster` 和 `aster-acp`，
确保同一终端可以找到 `aster-acp`。也可选择 `agents` 已识别的其他本地代理。
模型配置和授权仍由所选代理管理。

如果浏览器没有自动打开，在同一台机器的浏览器中打开终端显示的完整地址。
地址包含本地登录令牌，切勿转发、截图或放入日志。服务使用本机回环地址，
无需开放端口或配置远程访问。关闭网页后，在原终端按 Ctrl+C 停止服务。

验收时打开一个测试项目，创建会话并确认能收到回复，重启后检查会话恢复。
反馈问题时可提供系统版本、客户端 SHA-256、浏览器版本和失败步骤，
请移除登录地址、令牌、对话内容和个人目录。

## 可选浏览器回归测试

在已安装 Python Playwright 和对应 Chromium 的 Linux x86_64 构建机上，
从主仓根目录执行

```sh
python3 tests/desktop_kylin_browser.py apps/desktop/target/x86_64-unknown-linux-musl/release/aster-client
```

测试使用临时目录和模拟 ACP 代理，在 Chromium 内打开中文路径项目，输入两条
中文消息，刷新页面并重启客户端检查会话恢复。它不调用实际模型。麒麟上的
系统输入法、默认浏览器启动和真实代理授权仍需实机验证。
