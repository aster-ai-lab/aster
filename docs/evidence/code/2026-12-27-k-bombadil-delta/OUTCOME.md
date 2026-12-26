# K 版 Aster 的标题请求、帮助页与终端回归

2026-12-27，macOS arm64，K 0.9.3，Python 3.12，Bombadil 0.9.0。两次构建分别保存了 [主候选](pair.json) 和 [B13](b13-pair.json) 的客户端、ACP 身份与摘要。逐项比对 341 个构建输入，只有 `k/packages/aster_tui/screen.k` 的内容不同。B13 包含并行开发的忙碌时退出处理。各自的结果见 [汇总](summary.json)。

## 核心结果

- 主候选 `a3f32b06f276d17818e33366b12681ac16e08f8d` 使用本机已配置的 `kimi-03/k3.2-flash` 进行了两轮真实对话。模型先调用 read 读取临时文件，返回随机值，再依靠对话历史返回大写值。3 次流式请求和 5 次辅助请求均为 HTTP 200。辅助请求均未携带工具，自动标题已保存。[真实模型报告](kimi.json) 仅保留计数、元数据与摘要。
- 原版 B12 在两种提供商名称下都先发出强制标题工具请求，收到 400 后改发 JSON。固定回环测试连续三轮复现。修复只针对 OpenAI 兼容协议中精确匹配的 `k3.2-flash` 会话标题。普通工具使用、相近型号、其他模型的 400 和 422 回退以及 403 停止重试均经过检查。每轮 4 个测试方法覆盖 6 个场景，主候选 18/18，B13 6/6。[标题测试](title.log)
- 新增本地 `/help`。空闲时 Ctrl+p 和 Ctrl+x 分别打开命令和快捷键，Tab 切页，Esc 关闭。实测保留草稿、阻止面板内误发送、按 ACP 能力展示命令。首页和编辑提示随状态变化。B12 的提示测试曾出现 14 项断言失败。修复后主候选在 108×24、48×16 和 38×9 三种窗口共通过 9 次，B13 通过 3 次，含小窗口翻页和退出时恢复终端。[提示与翻页](hints.log)
- 终端测试核对编号审批、选择导航、粘贴和无效数字、实际文件结果、剪切恢复以及帮助页。旧测试仍等待未编号的审批文案。更新选择断言后，终端轨迹核对具体选项及文件变化。帮助页切换和插话的画面检查也考虑了增量重绘及一次读取多个事件的情况。

## 主候选的 Bombadil 记录

每组 external 测试做三轮探索和三轮官方 `--reproduce`。轨迹独立，回放顺序与对应探索一致。动作数包含重复与预期拒绝。

| 范围 | 每轮动作 | 含回放动作 |
| --- | ---: | ---: |
| [命令行](cli.json) 和 [回放](cli-reproduced.json) | 142 | 852 |
| [恢复](recovery.json) 和 [回放](recovery-reproduced.json) | 20 | 120 |
| [斜杠命令](slash.json) | 110 | 660 |
| [ACP](backend-acp.json) | 17 | 102 |
| [工具](backend-tools.json) | 29 | 174 |
| [能力目录](backend-catalog.json) | 3 | 18 |
| [操作结果](backend-effects.json) | 26 | 156 |
| 合计 | 347 | 2,082 |

斜杠命令每轮有 9 个本地命令或别名、3 个 ACP 查询和 98 个预期拒绝。共 72 次正向与 588 次拒绝检查。未支持的输入应被拦截且不发给模型。[后端四组](backend.json) 合计 450 次动作，另有 [26 份独立操作回执](effects.json)，覆盖 29 个工具，24 次完成、2 次按预期拒绝。

[终端组](terminal.json) 单独使用 Bombadil terminal 驱动真实 K 客户端与同构建 ACP。23 个场景各运行三次，69/69，432 次输入，4,227 个状态。另有 [K 原生单测与探针](native.json) 45/45、ACP 7/7、PTY 4/4，[注册表及聊天子集](native-extra.json) 10/10 和 9/9，[本地命令表](local-slash.json) 覆盖 107 个名称。原生脚本首次误读了探针额外输出的成功提示，修正输出解析后重跑两个探针。上述计数互有覆盖，不能相加作为独立功能数。

[审计测试](controls.log) 25/25，包含 7 项真实模型回执的离线检查，覆盖标题丢失、辅助响应缺失、错误工具、HTTP 失败、用量缺失、错误模型和追问重复首个答案。

## B13 补充验证

构建 `5d7207737be6c5781ebe5b13ed3cae98d97491de` 再次通过 [69 条终端轨迹](b13-terminal.json)，432 次输入，5,554 个状态，以及 [660 次斜杠命令动作](b13-slash.json)。使用 `--ktui-screen` 直接解析完整同步帧，[17 项聊天检查](b13-chat.log) 均通过，含原生换行、恢复、排队、插话、审批和回复中的 `/quit`、`/exit`。后两项还核对关闭时没有提交第二条消息。[本地命令](b13-local-slash.log)、[提示](b13-hints.log) 和 [标题](b13-title.log) 均通过。

## 复核与复现

从 Aster 根目录运行。以下本机复核使用保存的轨迹，完整校验脚本包含 CLI 和恢复的回放、两套终端和命令结果、Kimi 回执、25 项审计测试及后端四组。无需再次访问模型。

```sh
export X="$PWD/target/k-bombadil-delta" PYTHONPATH="$PWD/scripts/kact"
P="$PWD/target/k-dev/web-driver/bin/python3"
sh "$X/audit-final.sh"
(cd docs/evidence/code/2026-12-27-k-bombadil-delta && shasum -a 256 -c SHA256SUMS)
```

下列命令可在新的输出目录重建和运行当前源码的重点测试。只需 K 产品二进制，终端画面使用 Python 读取 KTUI 同步帧。使用已有的锁定工具和依赖缓存。

```sh
set -eu
P="$PWD/target/k-dev/web-driver/bin/python3"
D=$(mktemp -d "$PWD/target/k-verify.XXXXXXXX")
"$P" -Bu scripts/kact/tui_pair.py "$D/pair"
export ASTER_K_PAIR="$D/pair/bin"
"$P" -Bu scripts/kact/test_k_title_requests.py -v
"$P" -Bu scripts/kact/test_k_tui_hints.py -v
"$P" -Bu k/verification/terminal/chat_checks.py --ktui-screen "$ASTER_K_PAIR/aster"
"$P" -Bu k/verification/terminal/slash_checks.py --ktui-screen "$ASTER_K_PAIR/aster" "$D/local.json"
for mode in run audit; do
  set --
  if [ "$mode" = audit ]; then set -- --audit; fi
  "$P" -Bu scripts/kact/k_bombadil_terminal.py --pair "$ASTER_K_PAIR" --out "$D/terminal" --rounds 3 --hold 6 --seconds 40 "$@"
  "$P" -Bu scripts/kact/k_bombadil_slash.py --pair "$ASTER_K_PAIR" --out "$D/slash" "$@"
done
```

本机主候选另运行 `"$P" -Bu "$X/standalone.py"`、`"$P" -Bu "$X/native/runner.py" "$X/pair"`、`"$P" -Bu "$X/native/runner.py" "$X/pair" --resume-probes` 和 `"$P" -Bu "$X/native/native_extra.py"`。这些本地脚本依赖当时的源码和输出目录。后端源码按输入摘要保存在 `$X/backend-source`，使用以下命令可独立复核。将 `--audit` 改为 `--label repeat1` 会另开一个目录重新测试。

```sh
(cd "$X/backend-source" && env -i HOME="$X/backend-home" TMPDIR="$X/backend-home" \
  PATH=/usr/bin:/bin LANG=en_US.UTF-8 PYTHONPATH=scripts/kact PYTHONDONTWRITEBYTECODE=1 \
  "$P" -Bu "$X/backend-run.py" --audit)
```

真实模型实跑沿用[配置域名的解析与 TLS 校验方法](../2026-12-27-bombadil-pure-k/REPRODUCE.md)，使用 `$X/pair/bin` 和 `$X/current/kimi`。本机 Python 无法直接解析该域名，启动脚本使用系统解析结果，保留原主机名和证书验证。重新实跑会消耗账号额度。历史候选的原始轨迹使用录制时的脚本单独审计，结果未计入本报告。

## Explicitly not claimed

本轮只验证 macOS arm64 的 K 版。真实 Kimi 实跑仅针对主候选，B13 的模型测试使用回环服务。本次未重新执行 SDK 全矩阵或银河麒麟虚拟机测试。98 个拒绝项仍未实现。画面读取器只支持本次 KTUI 使用的同步帧和控制序列。未验证全部终端模拟器、全部上游模型或发布资格。
