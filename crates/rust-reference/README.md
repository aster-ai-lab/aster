# Rust 兼容实现

终端、Aster Desktop 和 ToWork 的发布构建使用 [K Core](../../k/packages/aster_core) 和 [K ACP](../../k/apps/aster-acp)。这两个 Rust 源码目录供 SDK 兼容、历史 Studio 宿主和新旧后端对照使用。

| 源码 | 保留的 Cargo 入口 |
| --- | --- |
| [core/src](core/src) | [aster-core](../code/core/Cargo.toml) |
| [acp/src](acp/src) | [aster-acp](../code/acp/Cargo.toml) |

原清单继续管理测试、示例、提示词和资源。这样既保留 Cargo 的集成测试发现机制，也保留已有嵌入方的路径依赖。两个清单都属于根工作区。使用 `just build-rust` 可显式构建对照，`just build` 生成独立的 K 配对。运行 `python3 tests/workspace_dependencies.py` 检查默认客户端依赖图。

回退测试需要单独固定参考可执行文件的摘要。在隔离目录使用完整配对验证会话读写，不要把对照文件覆盖到安装目录。发布约束见[发布治理](../../docs/release-governance.md)。
