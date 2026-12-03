# CLI 0.5.0 高优先级 Issue 复验

2026-12-03，macOS 27.2.1 arm64。实际运行的两个程序来自 `aster-cli-v0.5.0` 在 `522ae9c01f7f3e16bc73c6d33e856466d807d641` 的 `macos-bins` 制品 `15687591161`。Actions ZIP 为 55,557,684 字节，SHA-256 为 `fbd8766ee18be6432c6044bc16fbb51c33545b0ab9dac98441a7991c60d4c952`，与该制品元数据相同。两程序的原生版本分别为 `aster 0.5.0 (522ae9c01f7f)` 和 `9.4.0`。[GitHub Actions](https://github.com/aster-ai-lab/aster/actions/runs/47034229829)

配对 BUILD_ID 为 `aster-cli-pair-v1:6b491f767f3d84d3a584fd640e9adb0ddd3d7528:aarch64-apple-darwin`，与该提交的 13,605 个 Git 源码对象独立核算一致。

| 程序 | SHA-256 |
| --- | --- |
| `aster` | `b19fad2ba939eb771c1f426cec9214db97be3e824f44b0fa305afef97a213290` |
| `aster-acp` | `f7a6bcb8dcd3ce8944a1a30f1a50424c743e7546891dda8a27d670c9771f4bf1` |

| Issue | 验收条件 | 实测 |
| --- | --- | --- |
| #344 | 全屏 PTY 创建、删除工作区内的 Git worktree | 2/2。每次均核对磁盘与 Git 登记状态，收到两个成功工具回执及真实 ACP `end_turn`。 |
| #344 | 严格 ACP 创建、删除工作区内目录及绝对路径兄弟目录 | 原四场景 3/4。兄弟目录创建已登记并收到 `end_turn`，组合命令里的沙箱内 `git -C` 被拒绝并退出 128。单独执行精确路径 `test -d` 的严格控制通过两个工具回执及 `end_turn`，宿主侧另核对了目录、登记和分支。相同组合命令在前一候选也复现拒绝。 |
| #361 | mode-000 目录触发真实 Mac 沙箱预扫描拒绝，然后恢复权限 | 1/1。命令未启动，失败回执无退出码，副作用为空且记录完整。同一会话的下一次写入只产生一份标记，并收到 `end_turn`。 |
| #362 | 无压缩、工具之前压缩、工具之后压缩的分叉和冷重开 | ACP 3/3、全屏 PTY 3/3。读取成功和 Bash 失败的类型、输出及终态都保留。分叉及冷重开时新增前台模型调用为 0，子会话随后成功执行新 Bash。原会话记录在子会话执行前后完全一致。 |

使用仓库中的 `worktree_release.py`、`bash_scan_release.py`、`fork_release.py`、`fork_pty.py`。全屏工作树场景复用相同 provider fixture，通过只转发并记录子进程 stdout 的旁路观察 ACP 回执。每个场景均使用独立的临时目录和本地模型接口。原始会话与凭据未参与。

正式 Mac 包里的两个程序与复验程序逐字节相同。公开归档的 SHA-256 与 Actions 核验一致。[发布制品摘要](public-cli-assets.tsv) · [归档字节比对](issue-359/canonical-byte-equality.json)

## Explicitly not claimed

#344 的沙箱绝对路径兄弟目录仍有上述 `git -C` 拒绝。本记录覆盖列出的 macOS 路径和固定工具调用。
