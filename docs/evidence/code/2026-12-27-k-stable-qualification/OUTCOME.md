# 纯 K Aster 稳定版资格检查

评估提交 `575fcd6bfe004e5ce11c4c7f4747ca832247a200`，前一提交为 `e2925d0970e3f4c79bcb960aa810194f3eb4022f`。本次沿用仓库的 Core/ACP 9.5.1 与 CLI 0.6.3 版本字段，CLI 在版本中另带提交前 12 位。没有生成新版本号或发布标签。

**正式发布仍被阻止。** 107 个注册命令名和别名中，20 个入口在终端产生了预期行为，87 个收到了明确的拒绝。拒绝测试用于确认未实现的命令不会泄漏到模型。即便入口可用，参数、写入操作和原有交互的完整对等性仍需单独证明。

## 命令和证据的范围

- `/usage` 与 `/cost` 查询会话用量，`/tasks` 列出后台工作，`/mcps` 读取连接清单。`/memory` 及 `/mem` 支持列表与筛选。列表沿用现有的旧存储迁移逻辑，损坏的记录和不可用目录会显示错误，同时保留原会话。
- `/doctor` 与 `/terminal-setup`、`/terminal-check`、`/terminal-info` 打开本地诊断，未授权执行修复。`/queue` 展示空闲及活动会话的队列。帮助页在窄屏分多页检查，诊断页用完整屏幕复核局部重绘。
- `/goal` 在等待计划时显示规划状态，取消优先于进度提示。使用隔离上游检查了重启、继续和取消。顶层 `help env` 及其子命令走帮助路径，`version -- extra` 返回用法错误。
- [注册表](../2026-12-26-pure-k-aster-tui/registry.json) 以主命令和别名计数。Bombadil 另外检查三个 ACP 命令 `/goal status`、`/mcp`、`/tools`，共 110 个动作。历史报告复核需使用各自录制时的代码、规格与二进制。

## 构建和验证方法

每次在新目录运行。用 Git 归档隔离待核对提交，保留固定工具链校验，锁定 K 0.9.3、KTUI 1.0.0、Zig 0.17.1 和 Bombadil 0.9.0。下列命令在检出上述提交的仓库根目录运行。Linux 交叉编译使用 `--target`，每个目标的原生检查必须在同一操作系统及架构执行。

```sh
export PYTHONPATH="$PWD/scripts/kact" PYTHONDONTWRITEBYTECODE=1
python3 -B -m unittest -v test_tui_matrix test_tui_pair_musl test_tui_native_ci test_release_cli test_release_acp test_release test_cli_archive test_kylin_vm test_contract_receipts test_cli_matrix test_sdk_checks
python3 -B tests/cli_musl.py
python3 -B tests/acp_musl.py
python3 -B tests/release_governance.py
actionlint .github/workflows/qualify-k-native.yml

out="$PWD/target/k-stable-local"
python3 -B scripts/kact/tui_native_ci.py --target darwin-arm64 --out "$out"
export ASTER_K_PAIR="$out/pair/bin"
python3 -B scripts/kact/tui_test.py --ktui-screen "$out/pair" --out "$out/native"
python3 -B -m unittest -v test_k_tui_hints test_k_tui_recovery
python3 -B scripts/kact/test_k_long_session.py --pair "$ASTER_K_PAIR" --out "$out/long-session"
python3 -B scripts/kact/k_bombadil_long.py --pair "$ASTER_K_PAIR" --out "$out/long" --fixture
python3 -B scripts/kact/k_bombadil_long.py --pair "$ASTER_K_PAIR" --out "$out/long" --audit
for mode in cli slash terminal; do
  set --
  if [ "$mode" = terminal ]; then set -- --seconds 40 --hold 6 --rounds 3; fi
  python3 -B "scripts/kact/k_bombadil_$mode.py" --pair "$ASTER_K_PAIR" --out "$out/$mode" "$@"
  python3 -B "scripts/kact/k_bombadil_$mode.py" --pair "$ASTER_K_PAIR" --out "$out/$mode" "$@" --audit
done

for target in linux-x64 linux-arm64 linux-x64-musl linux-arm64-musl; do
  python3 -B scripts/kact/tui_pair.py "$out/$target" --target "$target"
done
python3 -B scripts/kact/formal.py --output "$out/proof-stable"
python3 -B scripts/kact/formal.py --rc --output "$out/proof-rc"
```

[原生工作流](../../../../.github/workflows/qualify-k-native.yml) 在匹配的 GitHub runner 上构建六个 CLI 配对和五个独立 ACP 包。下载后检验提交、输入摘要、运行记录以及每个归档成员，拒绝遗漏和替换。该工作流只有读取权限，没有发布步骤。现有发布、清单和自动更新检查保持不变。

## 实测结果

[macOS 报告](macos.json)列出二进制、归档和原始记录的 SHA-256，以及单测、终端和会话结果。[Linux 报告](linux.json)列出四个交叉构建的架构、文件摘要和链接检查。两个报告对应同一提交与 K 源摘要。

| 检查 | 实测结果 |
| --- | --- |
| 构建与发布检查 | 构建脚本 55 项、两套 musl 检查器各 4 项、发布治理 20 项通过。actionlint 1.7.9 通过 |
| macOS arm64 | CLI 配对与独立 ACP 均构建、解包和启动成功，验证会话建立和提交版本。7 组 K 用例共 52 项通过，0 跳过 |
| Linux x64 与 arm64 | 四个配对归档各通过 7 个成员检查。动态链接程序最高引用 GLIBC_2.29，musl 两组静态链接检查通过。在禁网容器中核对实际版本、帮助和构建标识，执行 ACP 初始化和新建会话 |
| Bombadil CLI | 3 轮各 142 次操作，独立复核通过 |
| Bombadil 终端 | 23 种场景各 3 轮，共 69 条轨迹、9436 个状态，独立复核通过 |
| Bombadil 命令 | 3 个独立随机顺序和 3 轮复现，逐动作核对 660 次。每轮 14 个本地入口、9 个 ACP 查询、87 个明确拒绝 |
| 长程终端 | 模拟上游，12 轮，2 次重启，3 次读文件，复核 708 个终端状态 |
| 长程 ACP | 模拟上游，100 轮，10 次读取，5 次重载，第 60 轮错误恢复后重复读取 0 次 |
| 目标生命周期 | 本地专项驱动运行 6 组共 27 个提示、54 次工具结果，含 3 次中断。终端另查取消时未写文件，重启后仅接受一个计划 |
| 终端诊断 | 本地专项驱动核对 70 个顶层调用、19 组诊断、3 种终端模式。另核对无效记忆存储恢复及真实 stdio MCP 清单 |
| 形式检查 | K 0.9.3 和 1.0.1-rc.1 各核对后端 292 个证明义务和 14 个有界模型，每套共 257336 个不同状态。客户端策略各 26 项获独立 Z3 复核，每套 3 个负控按预期失败。应用层各 158 个外部函数假设 |

补充复核使用相同的原始记录。目标、诊断、容器和客户端形式检查用本机专项驱动完成，记录不代替 CI 凭据。客户端策略复核使用本机已有的 `scripts/kact/tui_proof.py`，后端汇总使用 `scripts/kact/formal_audit.py`。这两份辅助脚本未随本次功能提交。Linux 归档用仓库的 `tui_matrix.assess` 生成，使用固定的 Python bookworm 容器逐个解包运行。独立的负控和复核命令如下。

```sh
K_BOMBADIL_RESULTS="$out" python3 -B -m unittest -v test_k_bombadil_terminal test_k_bombadil_cli test_acp_readback test_acp_runtime_audit test_pair_runtime test_linux_archive
```

这些复核 27 项全部通过。另在 `e2925d097` 的脚本快照上读取[既有真实上游记录](../2026-12-27-k-long-session/OUTCOME.md)，历史负控和复核 42 项通过，12 轮 Kimi 历史轨迹独立复核 3060 个状态。没有发出新上游请求。

## Explicitly not claimed

- 六个 CLI 目标中只有 macOS arm64 具备本次原生证据。Linux 四个包通过交叉编译和容器检查，仍缺匹配的原生 runner。Windows x64 在该提交没有配对包。六平台矩阵按预期返回失败。
- 87 个命令名和别名仍未支持。部分可用入口只有只读路径。未验证交互全量对等、所有持久化兼容性、性能资格或当前构建的在线模型表现。
- 没有运行旧版客户端、触发 GitHub Actions、推送发布标签、更新稳定通道或发布任何版本。现有正式发布流程仍需完成纯 K 切换。
