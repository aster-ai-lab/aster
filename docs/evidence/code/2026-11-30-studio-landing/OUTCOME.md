# Studio 候选修复落地 — 2026-11-30

## 结果

`apps/studio` 从 `a1a8d5d10` 推进到 **`990086871`**（已推送 `aster-ai-lab/studio` `main`，fast-forward），父仓库 gitlink 同步 bump。7 个提交按 Issue 分组：

| 提交 | Issue | 内容 |
| --- | --- | --- |
| `a636df8fd` | #324 | 首次启动组件准备阶段不再挂载 `FirstRunPermissionsDialog`，权限按需请求 |
| `e14de3d8c` | #325 | `provider.grok` / `provider.modelscope` 显示为 xAI / ModelScope（魔搭社区）；附带 #327 的 `reasoning_efforts.label` 键 |
| `1a1572608` | （编译修复） | `BrowserBackend::Quark` 分支处理：Core 9.3.3（`3c70dff6d`）新增该变体后 `aster-studio` 对当前 `main` 不可编译 |
| `7c9b30d22` | #326 #327 | 上游错误脱敏后透传到渲染层；同步模型保留工具/模态/思考强度元数据；模型抽屉可编辑思考强度；launcher 渲染 `reasoning_control`；多端点 `endpointConfigs` |
| `d69a05f01` | #335 | 非输入区文件拖放不再让 webview 导航覆盖 UI |
| `5f9455c3f` | #354 #355 #357 | Cron 按声明 IANA 时区求值；原生 RFC3339 `once`；暂停任务不显示旧 `nextRun` |
| `990086871` | #311 | 打包 tenant 标记按 Windows/Linux/macOS 布局逐位置查找，34 字节有界读取，非法标记显式报错 |

**未落地**：`src-tauri/src/agent_plane/turns.rs` 1 行 CORS 放行 `message-metadata` 头。无 Issue 授权、无对应验收，保留为 dirty 未提交。

## 落地前验证（dirty 工作区，macOS arm64，Rust 1.97.1，node 26.13.1）

- diff 触及的 renderer 测试 7 文件：**222 passed**。
- `shared` schemas models 测试：**2 passed**。
- `studio-contracts` 同一组 9 个 perf/layout 契约文件（直接调用 `node_modules/.bin/vitest`，命令与 `studio_land_guard.py contracts` 一致）：**183 passed**。
- `i18n-check`：**25268 条通过**。
- `oxfmt --check` diff 触及的 19 个文件：通过。
- `cargo test -p aster-studio --lib` 定向到 diff 触及的模块（`agent_plane::schedule`、`schedule_mcp`、`launcher`、`tasks`、`providers`、`providers_local_tenant_tests`、`tenant::tests`、`agent_browser_runtime`）：**156 passed / 0 failed / 1 ignored**。
- 推送前对 HEAD `990086871` 树（`git stash push` 临时移除 turns.rs 后）：`cargo check --locked -p aster-studio --lib --tests` 退出 0；随后 `stash pop`，`git diff` md5 前后一致。
- `python3 scripts/studio_land_guard.py messages --old a1a8d5d10`：clean。`pointer`：advances `a1a8d5d10 -> 990086871`。

## Studio `main` 基线已存在的红项（非本批引入，未修改）

- `cargo test --locked -p aster-studio --lib` 全量（含未改动模块）：**429 passed / 22 failed / 18 ignored**。失败集中在 `model_control::tests::translation_tests::*`（11，`protocol_incompatible`，ToYou 翻译路由）、`agent_plane::turns::review_*` / `session_launch_announces_presenton` / `tenant_plane_points_cloud_runtime_at_the_member_org_mount`（11，Word/Presenton/云路径）。失败测试均不引用 diff 改动的代码路径；`turns.rs` diff 为 1 行 CORS。
- `typecheck:web`（`tsc --noEmit -p tsconfig.web.json --composite false`）：约 100 个文件报错，全部位于 `migrationV2` / `workInbox` / `org` 等未改动路径；diff 触及的文件无报错。
- 上一轮（`2026-11-30-open-issues`）记录的 broader Vitest 9 个既有失败未重新分类。
- 以上均未通过删测试、放宽断言或跳过获得通过。

## 环境说明

宿主 `pnpm` 12.6.0 自动切换损坏（`~/Library/pnpm/.tools/pnpm/12.6.0` 符号链接指向不存在的 `12.6.0_tmp_16670`，ENOEXEC），因此直接调用 `node_modules/.bin/{vitest,tsx,oxfmt,tsc}`，命令参数与 `package.json` scripts 保持一致。

## Explicitly not claimed

- 没有宣称 Studio `main` 全绿；上述 22 个 Rust 失败、~100 个 typecheck 错误和 9 个 Vitest 既有失败保留并报告。
- 没有做 Desktop GUI E2E、`just build-studio`、原生 Windows NSIS 安装或任何发布动作。
- 没有提交 `turns.rs` 的 CORS 改动；它仍在 `apps/studio` 工作区中。
- Desktop 发布包最新仍为 v0.2.4（Windows x64）；本批修复需随下一个 Desktop 版本发布并由真实窗口验收后，相关 Issue 才能关闭。
