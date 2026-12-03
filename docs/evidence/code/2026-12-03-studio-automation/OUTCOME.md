# Studio 自动化 issue 核验

在 Studio `990086871` 上保留已有工作区改动，使用 macOS arm64、Rust 1.97.1、Node 26.13.1 和 pnpm 12.6.0。重新读取五条 issue 及维护者回复。保持 issue 开放。

| Issue | 本轮实测 | 待验证 |
|---|---|---|
| [#354](https://github.com/aster-ai-lab/aster/issues/354) | 现有原生测试确认 `39 20 * * *` 加 `Asia/Tokyo` 得到 `2026-11-27T11:39:00.000Z`。另复现详情和 Cron 表单漏标时区。现在表单和详情标注 Cron 求值时区，详情另标下次运行的显示时区。无声明的旧 Cron 仍按 UTC 求值，MCP 字段说明和界面均如实标注。两个渲染回归从 0/2 到 2/2，Tokyo 环境再通过 2/2。 | Agent 的确认预览目前由模型生成，调度器在保存时计算并返回 `nextRun`。尚无证据证明预览来自调度器。仍需在桌面包中实际创建、确认并验证周期触发。 |
| [#355](https://github.com/aster-ai-lab/aster/issues/355) | 当前实现已支持带显式偏移的 RFC3339 `once`，与 `cron` 互斥。原生 MCP 测试确认保存为 `kind=once`，`20:42+09:00` 产生 `11:42Z`。调度测试覆盖错过任务和启动失败后的自动重试约束。 | 尚未在桌面发布包中观察 Agent 创建的成功任务准时执行、完成和后续不再触发。 |
| [#356](https://github.com/aster-ai-lab/aster/issues/356) | 当前原生 Studio 测试启动模拟 ACP，确认真实表单提交以后沿用同一个回合并将答案保存在原助手消息。独立的原生 HTTP 测试确认调用 `create_scheduled_task` 后产生回执，并可查到持久化任务。 | 历史 issue 只记录界面提交提示、该次无创建调用，以及后续手工重试的结果。缺少同一执行中的 native 表单接纳、ACP 回答、后续模型输出和 MCP 创建回执，无法定位原回合在哪一跳停止。尚未端到端重放当次 GLM 过程，也未证明重试幂等。 |
| [#357](https://github.com/aster-ai-lab/aster/issues/357) | 当前渲染测试给暂停任务输入旧 `nextRun`，标题不再显示即将运行时间。原生调度测试确认暂停期间不触发，恢复重新得到下次运行时间。 | 等桌面包中分别复跑 Cron 与间隔任务的暂停、重开详情和恢复。 |
| [#358](https://github.com/aster-ai-lab/aster/issues/358) | 在真实渲染数据层复现首次预热暂时失败，状态曾发布 `pending → invalidated → pending`。调整为保持加载状态直到自动重试得出结果，成功后显示可用模型，第二次拒绝后才携带真实错误进入恢复状态。两个重试结果均由失败变为通过。 | 尚未在实际历史 GLM 会话或当前桌面发布包中复核首次打开。 |

## 检查

从仓库根目录运行原生聚焦回归，23 通过、0 失败、0 忽略。[原生测试](native-focused.log)

```sh
CARGO_TARGET_DIR=target/studio/aster CARGO_BUILD_JOBS=4 cargo test --locked -p aster-studio --lib -- \
  agent_plane::schedule agent_plane::tasks agent_plane::turns::question_recovery_tests \
  messages_catalog_names_tools_and_submits_one_user_message schedule_task_skill
```

在 `apps/studio` 运行四个相关渲染测试文件，181 通过、0 失败、1 个既有跳过。另用 `TZ=Asia/Tokyo` 单独复跑两项时区回归，2 通过。[渲染测试](renderer-final.log) · [#354 修复前](354-red.log) · [Tokyo 时区](354-tokyo.log) · [#358 修复前](358-red.log) · [#358 修复后](358-green.log)

```sh
pnpm test:renderer src/renderer/pages/settings/__tests__/TasksSettings.test.tsx \
  src/renderer/data/__tests__/studioAgentPlane.test.ts \
  src/renderer/pages/agents/__tests__/useAgentConversationBootstrap.test.ts \
  src/renderer/pages/agents/__tests__/useAgentChatRuntimeState.test.tsx
TZ=Asia/Tokyo pnpm test:renderer src/renderer/pages/settings/__tests__/TasksSettings.test.tsx \
  -t 'labels the Cron and next-run display zones'
```

`git diff --check` 与本轮 Rust 文件的 `rustfmt --check` 通过。全工作区 `cargo fmt --all -- --check` 退出 1，仅列出未改动的 `runtime_components.rs` 两处格式差异。`pnpm typecheck:web` 退出 2，共 309 条诊断，修改的四个前端文件中无诊断。聚焦 Oxlint 唯一错误为原有 `studioAgentPlane.ts` 未使用的解构变量 `_`。原文件的另两处既有格式差异保留。[工作区 Rust 格式](workspace-fmt-paths.log) · [类型检查](typecheck-web.log) · [Oxlint](oxlint.log)

## Explicitly not claimed

本轮运行渲染组件、Studio 原生宿主和隔离的模拟 ACP。没有运行桌面 GUI、历史 GLM 会话、Windows 或 Linux 原生场景。没有发布、提交或关闭 issue。保留并发源码和用户修改。
