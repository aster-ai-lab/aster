# K 后端与终端验收记录

2026-12-25，macOS 27.2 arm64，rustc 1.97.1，`release_eligible: false`。

V5 的五套终端测试加单独的目标超时测试共 **91 项通过，0 项失败**。另测 Rust 与 K 双向恢复 6 步、旁路追问两组 ACP 断言和一个真实 PTY 场景。模型响应来自回环地址的合成服务。Rust ACP 只用于显式指定的恢复对照，其余用例使用同一配对目录的终端和 K ACP。

## 配对与输入

- 配对标识为 `aster-cli-pair-v1:6c377db73215e5817a3b2c0820437f7ce8149954:aarch64-apple-darwin`。
- 初次检查和复核均比对了 293 项 K 输入清单、配对收据、两个可执行文件摘要及双方报告的构建标识。
- 测试启动器以 `rustc --test` 重新链接已有集成测试，依赖取自本机 Cargo 集成测试产物。5 个测试程序、5 份原始日志和 22 项源文件指纹经复核一致，其中去重后有 14 个源码文件。

| 输入 | SHA-256 |
| --- | --- |
| K 源码清单 | `487f78361afea1816731afad7359ef162cfd0e8cd3aa6b7a24b8fcb73d4d1c03` |
| 终端 | `14150c5c658c9a359a06f2c5bd50e6e24a0bcbc0ee1fb2e41bab03f4993077ee` |
| K ACP | `61499604df1f3eba66238880e4c7f8dbb3d81c910b0cac67560a4bc302ccdabe` |
| 既有 Rust ACP 对照 | `2e1f401af40e1469a0cd8025b5129d177fe2666bd51fba9db56aea1694174ddd` |
| Cargo 集成测试产物 | `731c770107d1f746516de5ff988bb08a1eb5386a7d283e81c2be09ace0b21edb` |

## 实际结果

| 用例 | 通过 | 失败 | 本次忽略 | 运行秒数 |
| --- | ---: | ---: | ---: | ---: |
| `tui_913_hermetic` | 15 | 0 | 0 | 142.4235 |
| `shipped_tui_e2e` | 66 | 0 | 2 | 671.2595 |
| `account_model_tui_e2e` | 4 | 0 | 0 | 63.1087 |
| `cursor_account_tui_e2e` | 4 | 0 | 3 | 60.0313 |
| `tui_mouse_scroll_recovery_e2e` | 1 | 0 | 0 | 14.6158 |
| 单独运行 `goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal` | 1 | 0 | 0 | 135.24 |

五套测试的执行时间合计 951.4388 秒。单独测试设置了 120 秒的真实等待期限，从五套测试中默认忽略的 5 个用例中补跑 1 个，余下 4 个在线用例未运行。计时不包含构建、链接、双向切换、旁路追问和发布耗时。

- `switch.py` 通过 Rust → K → Rust 和 K → Rust → K 两条链路。每条链路新建一次并重载两次，每次验证回复、历史内容与出现次数。
- `btw.py` 通过主轮并发、线程隔离、禁用工具、取消及主日志不变断言，还通过压缩保留、切换与重载清理断言。主轮等待期间前后比对了 2,328 字节，SHA-256 为 `acfd79b21a624863195136e9721046d156744eb099cbde2e6b244b80ef7c4dad`。
- `btw.py --pty` 验证实际 ACP 子进程，并在主轮答复前看到旁路答案。`shipped_tui_launch_resume_and_visible_commands` 验证空闲时不显示旁路建议。`goal_setup_reports_progress_and_resumes_after_cancellation` 和独立超时用例均成功恢复。

早期配对曾出现旁路入口不可用、恢复会话后首帧无法识别 `/goal`、背压测试未及时就绪和空闲命令菜单不符合约定。V3 修复了菜单行为，后续又改为双端显式协商旁路能力。V4 校验时有三个 K 源文件已更新，输入一致性检查拒绝通过，后续仅做了部分二进制诊断。表中只统计重新构建后通过一致性检查的 V5。

## 复现

从仓库根目录用 Bash 执行。原机使用 `bash target/k-ga/terminal/test-new.sh v5 target/k-ga/paired-v5` 和 `python3 -B target/k-ga/terminal/check-v.py v5`，两者均退出 0。下列命令展开原机临时脚本，改用新输出目录和可归档的[复核脚本](terminal_check.py)。本次测试沿用已有 Rust 对照和 Cargo 测试产物。若测试产物不存在，可先运行 `cargo test --locked --no-run -p aster-acp --test acp_conformance_stdio` 并将 `A` 设为实际生成路径。复现双向切换需有表中指定的历史 Rust 二进制。新编译的测试程序和日志可能因工具链、路径和会话标识产生不同摘要。

```bash
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
export PATH="$PWD/target/k-dev/web-driver/bin:$PATH"
T=docs/evidence/code/2026-12-25-k-backend-promotion
B=docs/evidence/vibe-adoption/2026-12-25-phase1
P=$(just build)
R="$PWD/target/k-dev/scope-rust-baseline/aster-acp"
A=target/debug/deps/acp_conformance_stdio-6d1400fb4f9924de
D=$(mktemp -d "$PWD/target/k-terminal-XXXXXX")
mkdir "$D/tmp" "$D/goal-home" "$D/goal-state"
export TMPDIR="$D/tmp" TMP="$D/tmp" TEMP="$D/tmp"
test -x "$R"
test -x "$P/aster"
test -x "$P/aster-acp"
test "$(shasum -a 256 "$R" | cut -d ' ' -f 1)" = 2e1f401af40e1469a0cd8025b5129d177fe2666bd51fba9db56aea1694174ddd
python3 -B "$T/terminal_check.py" "$P"
shasum -a 256 "$R" "$P/aster-acp" "$P/aster" >"$D/inputs"
python3 -Bu docs/evidence/code/2026-12-25-k-parity/switch.py \
    "$R" "$P/aster-acp" >"$D/switch.log" 2>&1
python3 -Bu "$B/btw.py" "$P/aster-acp" >"$D/btw.log" 2>&1
python3 -Bu "$B/btw.py" --pty "$P/aster" >"$D/btw-pty.log" 2>&1
python3 scripts/kact/contracts.py --anchor "$A" --arm B "$P/aster-acp" \
    --arm-client B "$P/aster" --output "$D/pty" --timeout 1200 \
    tui_913_hermetic shipped_tui_e2e account_model_tui_e2e \
    cursor_account_tui_e2e tui_mouse_scroll_recovery_e2e >"$D/suites.log" 2>&1
env -i PATH="$PATH" HOME="$D/goal-home" USERPROFILE="$D/goal-home" \
    ASTER_STATE_HOME="$D/goal-state" ASTER_ACP_BIN="$P/aster-acp" ASTER_TUI_BIN="$P/aster" \
    ASTER_DISABLE_CURSOR_ACCOUNT=1 ASTER_DISABLE_GROK_ACCOUNT=1 ASTER_DISABLE_CODEX_ACCOUNT=1 \
    TMPDIR="$D/tmp" TMP="$D/tmp" TEMP="$D/tmp" LANG=en_US.UTF-8 \
    "$D/pty/B/shipped_tui_e2e" --ignored --exact \
    goal_setup::goal_setup_deadline_returns_control_and_preserves_the_goal >"$D/goal.log" 2>&1
shasum -a 256 -c "$D/inputs"
python3 -B "$T/terminal_check.py" "$P" --results "$D" --anchor "$A"
```

原机还执行了以下独立复核，结果为退出 0，覆盖表中的 91 项及双向切换和旁路检查。

```bash
target/k-dev/web-driver/bin/python3 -B \
    docs/evidence/code/2026-12-25-k-backend-promotion/terminal_check.py \
    "$(cat target/k-ga/paired-v5)" --results target/k-ga/terminal/v5 \
    --anchor target/debug/deps/acp_conformance_stdio-6d1400fb4f9924de
```

## Explicitly not claimed

未运行 `shipped_bound_goal_real_llm`，也未运行 Cursor 的 `live_cursor_tools_read_write_and_verify_actual_workspace_bytes`、`live_native_tui_auto_and_composer_return_assistant_text` 和 `live_tui_turn_returns_assistant_text`。此处只报告 macOS arm64 上的终端结果，不涵盖其他架构、Windows 或 Linux 原生终端、桌面安装包、在线服务稳定性、全部命令覆盖率或发布资格。
