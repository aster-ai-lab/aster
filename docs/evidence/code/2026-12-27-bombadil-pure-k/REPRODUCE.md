# 复现纯 K 版 Aster 的 Bombadil 测试

从 Aster 仓库根目录执行。测试使用仓库锁定的 K 编译器、KTUI、嵌入模型和 [Bombadil 0.9.0](https://github.com/antithesishq/bombadil/releases/tag/v0.9.0)。原始结果来自 macOS arm64 和 Python 3.12。请预留编译缓存和测试轨迹空间。

## 在静止的源码上新建候选和运行测试

以下命令的前两步会构建 K 客户端与 K ACP 服务端。入口校验两者的 build ID、清单、源文件、嵌入资源和工具哈希。使用全新的输出目录，防止新旧结果混合。五个组完成后，入口再从二进制轨迹读取并审计。默认使用本地隔离模型，无真实模型费用。

```sh
P="$PWD/target/k-dev/web-driver/bin/python3"
D=$(mktemp -d "$PWD/target/k-bombadil-run.XXXXXXXX")
"$P" -Bu scripts/kact/tui_pair.py "$D/pair"
"$P" -Bu scripts/kact/k_bombadil.py --pair "$D/pair/bin" --out "$D/results"
"$P" -Bu scripts/kact/k_bombadil.py --pair "$D/pair/bin" --out "$D/results" --audit
K_BOMBADIL_RESULTS="$D/results" PYTHONPATH="$PWD/scripts/kact" \
  "$P" -B -m unittest -v test_k_bombadil_terminal test_k_bombadil_cli
```

如需在全新结果目录内加入真实上游测试，在运行和审核时均加 `--live`。单独运行可用下列命令。每次实际运行使用本机 `~/.aster/config.acl` 的 `kimi-03/k3.2-flash`，发出两轮合成任务，最多十个上游请求，包括辅助请求。仅本机代理读取并使用凭据，测试子进程使用一次性代理配置。只读审计不会打开账号文件或向模型发送请求。运行需要能通过系统网络解析并验证配置中的 HTTPS 服务。

```sh
"$P" -Bu scripts/kact/k_bombadil_live.py --pair "$D/pair/bin" --out "$D/results/kimi" --live
"$P" -Bu scripts/kact/k_bombadil_live.py --pair "$D/pair/bin" --out "$D/results/kimi" --audit
```

本机 Python 解析配置中的域名时返回 `gaierror 8`。这次真实模型实跑使用了本机保存的启动脚本。它只对配置的提供商域名使用系统 `dig` 的解析结果，先按原域名验证 TLS 证书，再让本次进程用该地址连接，保留 HTTPS 主机名和证书验证。若在同一环境中需要再次实跑，可以用下面的命令。它也会消耗模型额度。

```sh
H="$PWD/target/k-bombadil-pure"
L="$PWD/target/k-comprehensive/issues-20261226/kylin-2503/k-live" \
  PYTHONPATH="$PWD/scripts/kact" "$P" -Bu "$H/live.py" --live \
  --pair "$H/candidate/bin" --out "$H/kimi-new"
```

## 复核 2026-12-27 保存的测试

测试期间另有源码编辑。冻结的候选和验证代码、工具、原始轨迹、重放及回执在本机 `target/k-bombadil-pure`，由下列命令复核。后端从冻结源码独立执行，入口核验冻结目录的后端脚本与录制时的测试脚本相同。后续的命令清单和终端场景已变化，历史结果要用本机保存的 `recorded-source` 驱动复核。已有结果只需 `--audit`。本目录的摘要可与复核输出比较，单独的摘要无法恢复原始轨迹。

```sh
P="$PWD/target/k-dev/web-driver/bin/python3"
H="$PWD/target/k-bombadil-pure"
S="$H/backend-source"
A="$H/recorded-source"
PYTHONPATH="$A/scripts/kact" "$P" -Bu "$A/scripts/kact/k_bombadil.py" \
  --pair "$H/candidate/bin" --out "$A/target/output" \
  --backend-root "$S" --backend-out "$S/target/backend" --audit --live
K_BOMBADIL_RESULTS="$A/target/output" PYTHONPATH="$A/scripts/kact" \
  "$P" -B -m unittest -v test_k_bombadil_terminal test_k_bombadil_cli
```

## 如何读结果

* CLI、恢复和斜杠组使用 external 生成动作，按实际退出、会话、PTY 及文件校验。检查斜杠拒绝时要求无模型请求。源码中的命令清单仅用来枚举，支持情况以实测为准。
* 终端组由 terminal 直接控制真实子进程。每条轨迹必须依次抵达目标屏幕、完成计划输入并以零退出码结束。仅达到时间上限无法通过。随机窗口和提示词应匹配终端实际尺寸和模型收到的内容。
* 命令行、恢复、ACP、工具、效果、能力目录、SDK 和斜杠命令组使用官方 `--reproduce` 复跑。SDK 另有独立的操作覆盖表。操作表中标明只检查拒绝和只检查回放的项。不启动浏览器。不能将目录声明、负向用例或录制重放解释为在线服务的正向运行。
* 本轮不签发发布资格。文件内容或测试环境变化后需要针对新候选重新执行。

## 在银河麒麟 V10 SP1 2503 x86_64 内复测终端子集

用 kact 启动该版本的虚拟机。下列命令假定已在来宾中完成 [K 版本地编译和安装](../2026-12-27-kylin-k/OUTCOME.md)。使用本机 `target/k-bombadil-pure/recorded-source` 内与旧候选匹配的文件。把 `scripts/kact/k_bombadil_terminal.py`、`tests/bombadil/k_terminal.ts`、`.kact/bombadil-v0.9.0.sha256` 按原相对路径复制到来宾数据盘的新目录，同时放入锁定的 `bombadil-x86_64-linux`。无需将用户配置复制进虚拟机。运行目录与 `k-work` 同级。脚本校验 Linux 版 Bombadil 与安装包的哈希。

```bash
set -eu
umask 077
export PATH="$PWD/../k-work/python/bin:/usr/bin:/bin" TMPDIR="$PWD/tmp" LANG=C.UTF-8
mkdir tmp paired
cp -R ../k-work/install/bin paired/
cp ../k-work/results/pair.json paired/
chmod +x bombadil-x86_64-linux
grep '^dist_id' /etc/.kyinfo
uname -m
suite() {
  python3 -IBu scripts/kact/k_bombadil_terminal.py \
    --pair paired/bin --binary "$PWD/bombadil-x86_64-linux" \
    --rounds 3 --seconds 65 --hold 18 --out out \
    --case resize --case editor --case permission-allow --case permission-reject \
    --case permission-session --case scroll --case history-revert --case interject \
    --case cancel-retry --case permission-deny --case suggestion "$@"
}
suite
suite --audit
```

麒麟已安装版本的队列只支持一条待发消息，且不具备 macOS 本次测试版本的会话信息弹窗。该组不套用多消息排序和弹窗的断言，也不把 macOS 的结果计入麒麟。
