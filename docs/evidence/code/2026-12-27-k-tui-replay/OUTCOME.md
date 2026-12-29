# 033 交互回放与会话持久化

在 macOS 27.2.1 arm64 上检查 main 的 7cf2f5fe1，父提交为 882d0f229。Studio 子模块为 4972a2260。使用仓库指定的 Rust 1.97.1、Python 3.12、K v0.9.3 和 v1.0.1-rc.1。没有切换默认配对。

## 输入与复现

变量 A 指 Rust CLI 与 K ACP 的 bin，配对摘要为 `0b6d68da76342c972b8a9a735c43099199f376cd`。B 指修改前完整 K 配对的 bin，摘要为 `07684d6cbdee4b6c147c02d37fd45bc7c52abb5c`。两者的 K 输入摘要均为 `628959372faefc18496880bca9b9d325810df03b4ec5e19d7dfb67ad9681bc25`。R 为本机忽略的 `target/tui-resume-27`，C 为 `$R/candidate/bin`。新构建与证明使用同一份冻结的工作目录输入，包含采集时并行开发的 K CLI/ACP 代码。原配对的输入已改变，`tui_inventory.py` 拒绝重新签认 A。未用旧注册表代替新基线。

```sh
git fetch origin main
git pull --ff-only origin main
cargo test --locked --no-run -p aster --test tui_913_real_llm --message-format=json-render-diagnostics
cargo test --locked --no-run -p aster-acp --test acp_conformance_stdio --message-format=json-render-diagnostics
export PYTHONPATH=scripts/kact
ASTER_K_PAIR="$B" python3.12 -B scripts/kact/test_k_tui_hints.py -v
ASTER_K_PAIR="$B" python3.12 -B -m unittest -v test_k_tui_display.Display.test_layout_changes_preserve_turn test_k_tui_selection.Selection.test_managed_modes_and_cycle
ASTER_K_PAIR="$B" python3.12 -B -m unittest -v test_k_tui_selection.Selection.test_unsubmitted_draft_keeps_profile_effort_unset
python3.12 -B -m unittest -v test_tui_proof test_tui_frames test_tui_matrix test_tui_qualify test_tui_state test_tui_followup
```

- [修改前的提示测试原样输出](hints-original.log)保留 4 项中 2 项失败、4 个子用例失败。旧测试把 Shift+Tab 和 /compact-mode 列为未实现，还要求不存在的退出提示。真实 PTY 下布局切换和模式循环 2/2 通过。更新断言时仍区分普通发送和立即发送。
- 旧 K 的草稿退出用例 0/1 通过。隔离 HOME 和工作区，输入 Frame7界 后清空并退出。Rust 首次输入出现 Starting session…，K 在进入编辑循环前已经建立会话。两边各有一条 session-store 记录、一份 summary.json 和锁文件，消息数均为 0，没有提交草稿。旧 K 额外写入 reasoning_effort_uses_default=true，可能把继承的设置解释成显式重置。调整初始写入，保留后续显式重置。
- 验收工具的 36 项单测初次有 1 项依赖未入库的 B05-visual/manifest.json。改用临时目录构造只有检查点的旧格式单测输入，分别验证缺失更新、错用欢迎页代替流式回放和插入不同中间帧都会被拒绝。复测 36/36 通过。评分器未改动。

## 新配对与交互测试

```sh
(cd "$C" && cat BUILD_ID && ./aster --build-id && ./aster-acp --build-id && shasum -a 256 -c SHA256SUMS)
ASTER_K_PAIR="$C" python3.12 -B -m unittest -v test_k_tui_hints test_k_tui_selection test_k_tui_display
ASTER_K_PAIR="$C" python3.12 -B -m unittest -v test_k_tui_display.Display.test_file_export_and_reply_copy
ASTER_K_PAIR="$C" python3.12 -B -m unittest -v test_k_tui_hints.HintTests.test_live_click_queues_or_interrupts
ASTER_K_PAIR="$C" python3.12 -B -m unittest -v test_k_tui_hints.HintTests.test_live_click_queues_or_interrupts test_k_tui_hints.HintTests.test_narrow
python3.12 -B scripts/kact/tui_matrix.py --out "$R/matrix" --pair darwin-arm64 "$R/candidate" --package
python3.12 -B scripts/kact/tui_test.py "$R/candidate" --out "$R/native"
```

- C 的两份二进制与 BUILD_ID 均为 `aster-cli-pair-v1:1c1a63d9ca2456780d76caeddb0d338b073959ff:aarch64-apple-darwin`。两份 SHA256 校验通过。矩阵验证了 darwin-arm64 配对、归档和原生探针，缺少 Windows 和 Linux 各目标。
- 首次 27 项 PTY 测试通过 26 项。8 项提示测试通过，包括相差一列时的截断、分隔线、可点击末列、取消、排队和立即发送、菜单选择、100 字节多字节粘贴和 ACP 拒绝工作树请求。实际 Shift+Tab、/compact-mode 和未提交草稿测试通过。两次独立的未发送输入 Frame7界 和 Unsent2，以及发送 Hello 的样本，两侧 summary.json 仅 info.id、created_at 和 updated_at 值不同。Rust 出现 Starting session…，K 的时序仍不同。Unsent2 两侧 session-store.ndjson 都是 2 行，没有输入文本。
- [导出用例的失败记录](export-original.log)来自单项复跑。旧用例期望 /export 显示 Saved to file 并保留末尾换行。K 专用测试解析器无法处理 Rust 的终端输出，改用通用 PTY 观察器。两端分别提交 Hello，收到本地回放回复后执行 /export saved chat.md，均显示 Conversation exported to saved chat.md，文件权限 0600，Markdown 逐字节相同，末尾无换行。参照实现 app/transcript_io.rs 也使用 Conversation exported to 和 trim_end。K 回归测试改为断言完整提示及文件字节，/copy 仍检查原行为。
- 两次复跑各有 1 个测试在关闭时报告 unexpected disconnect auxiliary，分别是排队点击和窄屏输入。排队单测独立复现。通过现有 suggestion 场景等到实际后续建议返回，再用 Esc 关闭建议。保留原始等待时间、服务器断连检查、用户消息顺序和键鼠断言。
- 同步后重新执行 3 个模块，27/27 通过。再单独执行原先发生断连的两项，2/2 通过。
- 记录截至本机 23 时 11 分。扩展原生检查 tui_test.py 的编辑器 6/6、输入 6/6 通过。余下用例仍在执行，完整结果见本地 $R/native.log。此处不计为原生套件通过。

## 固定回放

```sh
python3.12 -B scripts/kact/tui_e2e.py --baseline "$A" --candidate "$B" --anchor "$TUI_ANCHOR" --acp-anchor "$ACP" --out "$R/e2e"
PATH="/opt/homebrew/opt/python@3.12/libexec/bin:$PATH" python3 -B scripts/kact/tui_e2e.py --baseline "$A" --candidate "$B" --anchor "$TUI_ANCHOR" --acp-anchor "$ACP" --suite cli_update --out "$R/py312-cli-update"
python3.12 -B scripts/kact/tui_e2e.py --baseline "$A" --candidate "$C" --anchor "$TUI_ANCHOR" --acp-anchor "$ACP" --suite unattended_e2e --exact permission_modes::interactive_permission_modes_apply_to_each_prompt_and_preserve_denies --out "$R/pair-permissions"
for name in session_controls::resume_command_opens_and_restores_the_selected_session session_controls::resume_retries_after_the_selected_session_fails_to_load shipped_tui_launch_resume_and_visible_commands
do
    python3.12 -B scripts/kact/tui_e2e.py --baseline "$A" --candidate "$C" --anchor "$TUI_ANCHOR" --acp-anchor "$ACP" --suite shipped_tui_e2e --exact "$name" --out "$R/paired-$name"
done
```

- 修改前的 A、B 共用 K 后端。Cursor 固定回放 4/4 一致，DeepSeek 的本地回放各 1/1 通过。两边的逐轮授权模式、保留显式拒绝和拒绝后不执行、不学习授权测试均通过。
- 44 套原始集成测试每侧发现 752 项，均无遗漏。A 通过 680、失败 14、忽略 58。B 通过 678、失败 16、忽略 58。完整回放命令退出 1。
- 两边的 cli_update 都只有 2/10 通过。子进程使用的 Python 缺少 tomllib。让 python3 也指向 3.12 后仍各有 8 项失败。旧测试构造的临时发布目录缺少 release_cli.py 所需的 pair.json。workspace 测试各 1/2 通过，原断言要求 Rust aster-acp 是默认 Cargo 成员，当前清单只默认构建客户端，由 just build 配对 K 后端。保留这些冲突和原始标准。
- 两边 unattended_e2e 均为 36/37，失败用例要求越界写返回 Workspace boundary，收到 Write failed。两边 v912_seam 均为 10 项通过、3 项失败、1 项忽略，涉及写入后文件缺失和未验证写入的完成条件。以上结果不代表候选 C。
- shipped_tui_e2e 的主测试在 A 侧通过 65 项、失败 1 项、忽略 2 项。A 侧没有出现授权卡片，但切换 YOLO 后未检测到 side-effect.txt。B 侧通过 63 项、失败 3 项、忽略 2 项。配对客户端恢复会话时用标题、时间和 ID 过滤本地列表，无法按历史消息内容命中。两项恢复会话的测试在等待 search: 前缀时超时。另一项在 /jump 停下，B 使用通用搜索框，缺少参照端按轮次排序的 Jump to which turn? 选择器。两个客户端在同一场景停在不同步骤。
- A 和 C 的单项重放都通过了逐轮模式切换和保留显式拒绝。对上述 3 个失败场景逐一复测，A 通过 2 项，C 通过 0 项。两边的停止位置均与首次记录一致。

## 逐帧对照

```sh
python3.12 -B scripts/kact/tui_visual.py --baseline "$A" --candidate "$B" --anchor "$TUI_ANCHOR" --turn --out "$R/turn"
python3.12 -B scripts/kact/tui_visual.py --baseline "$A" --candidate "$A" --anchor "$TUI_ANCHOR" --turn --out "$R/turn-aa"
python3.12 -B scripts/kact/tui_visual.py --baseline "$A" --candidate "$C" --anchor "$TUI_ANCHOR" --turn --out "$R/turn2"
```

60×20、80×24、120×40 各回放启动、输入、流式首段、完整回复。保留标题、计时、样式、光标、滚动历史和每次同步更新。下表中三个数字分别统计 12 个检查点。

| 对照 | 光标位置相同 | 终态相同 | 更新序列相同 |
| --- | ---: | ---: | ---: |
| A 与修改前 B | 12 | 0 | 0 |
| A 与 A | 12 | 4 | 3 |
| A 与修改后 C | 12 | 4 | 2 |

A/A 的三个启动序列一致。60 列输入的两次采样分别有 3 和 4 次更新，终态相同。80、120 列流式首段先在标题处不同。机器同时有多项编译任务，不能据此放宽验收门槛。

新配对 3 个宽度的输入终态均一致，另一个相同终态为 80 列启动。60 和 120 列启动各差 20 个单元格。独立逐帧诊断看到了模型名后的 (detecting…)、标题和状态栏转圈字符、阶段计时、用量速率及跨分钟的时间戳差异。未做归一化，逐帧检查仍未通过。

## 同机交错测量

```sh
python3.12 -B scripts/kact/tui_perf.py --pairs 30 --stepped --baseline "$A" --candidate "$C" --anchor "$TUI_ANCHOR" --out "$R/perf"
```

共 30 组、120 次启动。第 29 号组的 A/A 中一次 A 和 A/C 中一次 C 均在退出时超过 5.3 秒。第 27、29 号组工作量不匹配，报告标为 inconclusive。测量起止的一分钟负载分别为 76.19、74.87。保留失败样本，不能据此判定任何性能指标达标。

## 生产谓词和状态机

在冻结输入目录运行。E 指本记录所在目录，GROK_COMMIT 为 7cf2f5fe1110。TLC 使用项目校验的 1.7.4 工具包和 Java 21。最初的临时目录漏拷了 verification，补齐后发现仓库本身也缺少 formal_state.py 引用的 BtwSideChannelIsolation。新增模型和配置后单独重跑失败的检查。

```sh
python3.12 -B scripts/kact/tui_pair.py "$R/candidate"
python3.12 -B scripts/kact/tui_formal.py --out "$R/formal" --candidate "$C" --anchor "$TUI_ANCHOR"
python3.12 -B scripts/kact/formal_state.py --output "$R/formal/backend-state"
python3.12 -B scripts/kact/tui_state.py --out "$R/formal/tui-state" --anchor "$TUI_ANCHOR"
python3.12 -B scripts/kact/tui_state.py --out "$R/state-retry" --anchor "$TUI_ANCHOR"
python3.12 -B scripts/kact/formal_audit.py "$R/formal/stable" "$R/formal/rc"
python3.12 -B "$E/compare_btw.py" "$R/btw-compare"
```

- 两个 tui_proof.py 检查使用相同的 K 输入摘要 `b6dab4a134baec1bc41f042858be6bc557e1cd5044e084f4a7c791cab1cf2058`，客户端依赖锁摘要为 `6a0bd8be47f206efa0ab97ad3b3eb2a7077ab0a8f9aed9d606bb286f651495b4`。稳定版和候选版各有 54 项独立 Z3 验证，10 个反例，谓词本身 0 项外部调用假设，应用入口各 271 项。
- 后端两套编译器各完成 282 项策略和 20 项时限证明，独立复算 Z3 共 302 项，各自的 14 个有界模型遍历 257,336 个不同状态。formal_audit.py 核对上述 K 输入摘要通过。首次组合命令在后台状态检查退出，补齐模型后单项通过，TUI 探针两次超时，未生成组合通过凭据。
- 后台状态检查通过。256 组日志、1,536 个切分点、6,656 行转换、66,568 个生产决策，检出 5 种决策变异。5 个独立模型共 51,432 个不同状态。
- [侧问隔离模型](../../../../specs/tla/BtwSideChannelIsolation.tla)按 2 个具名线程、每个最多 50 轮、32 个槽位建模，其他已占用槽位取 0、31、32。TLC 生成 311,863 个状态，47,418 个不同状态，深度 202。临时副本中将 Finish 的条件从成功且仍在运行改为只看成功，TLC 以 13 退出。反例依次为 Ask、ChangeOwner、Finish，迟到回复写进了新会话。
- [实际 K 函数对照](compare_btw.py)用 k/verification/btw/main.k 调用 admitted 和 record，逐行对照 TLA+ 的 Admitted 及计数变化，510/510 一致。这个投影不覆盖模型服务或全部并发交错。
- TUI 的 11 个模型共 498,472 个不同状态。两个变异分别违反 NoDuplication、NoCrossDelivery。K 探针构建在 300 秒到期，原始总报告未通过。单独用同一 TLC 状态表核对 Rust 编辑器，19,608/19,608 个前缀一致。以 `k build state_probe.k --offline -O0 --debug` 编译同源诊断探针，使用 tui_state 的 parse_graph 和 replay 分别检查 TuiFollowup 的 271,453 个前缀和 AgentRouting 的 19,608 个前缀，均无差异。保留原超时结果，诊断探针不能替代正式通过记录。

## capture

```sh
rustc --edition=2024 crates/capture/build.rs -o "$R/capture-build"
mkdir -p "$R/helper"
DEVELOPER_DIR=/Library/Developer/CommandLineTools SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk CARGO_CFG_TARGET_OS=macos CARGO_CFG_TARGET_ARCH=aarch64 CARGO_MANIFEST_DIR="$PWD/crates/capture" OUT_DIR="$R/helper" "$R/capture-build"
DEVELOPER_DIR=/Library/Developer/CommandLineTools SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk CARGO_BUILD_JOBS=2 cargo check --locked --workspace --all-targets
DEVELOPER_DIR=/Library/Developer/CommandLineTools SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk CARGO_TARGET_DIR="$R/target-capture" cargo check --locked -p capture --all-targets
cargo fmt --all -- --check
```

26.5 SDK 的默认非 UI 构建脚本生成 1 个 arm64 capture-helper。有 Swift 警告，未出现 StateMacro 错误。仅对进程指定工具链，没有切换全局 Xcode。当前默认 SDK 已是 27.3，无法据此断定旧 27.2 SDK 的具体故障原因。脚本会把产物再复制到 OUT_DIR 的上三级目录，本次已将这份副本移回 R。再次复现时可使用 R 下的 build/capture/out 作为 OUT_DIR。

在独立 Cargo 目标目录使用 26.5 SDK 检查 capture 所有默认特性目标，命令退出 0，耗时 12 分 08 秒。新生成的 capture-helper 为 arm64 Mach-O 可执行文件。保留 3 项未使用代码警告及 block 0.1.6 的未来兼容性提示。父仓库格式检查通过。全工作区检查仍在执行，输出在本地 $R/workspace.log。

## Explicitly not claimed

没有证明整个应用等价、所有外部调用正确或性能无回退。未在 Windows、Linux 或其他架构做原生验收。未操作用户的 Desktop 窗口、工作树或真实账户。未运行受控 Kimi，未切换或发布产物。

2026-12-28 原生检查结束。队列 6/6 通过，headless 31/32 通过，test_tool_release_host_assets_need_an_unambiguous_product_and_pinned_origin 在 240093 ms 超时。tui_test.py 随即退出，后续套件未运行。未调整超时或判定条件。
