# CLI 0.5.0 macOS 原生归档验收

官方 `aster-cli-v0.5.0-macos.tar.gz` 来自源码 `522ae9c01f7f3e16bc73c6d33e856466d807d641`、标签运行 `47034229829`、制品 `15686804935`。包内有七个普通文件，配对 SHA256SUMS、源码 BUILD_ID 以及三份 embedding 资产均通过核对。[GitHub Actions](https://github.com/aster-ai-lab/aster/actions/runs/47034229829)

Mac 归档 SHA-256 为 `5691c7694f0cf742a81f52c9b642e657d41c4b196c53561f65a1d3792da6ff72`。实际安装器在独立前缀完成全新安装。另一前缀从正式 `0.4.10 (ea450c930d99)` 经 `update --check` 和 `update` 升到 `0.5.0`。两种路径都用 `ASTER_RELEASE_BASE` 本地通道夹具读取该官方归档，夹具的版本、标签、文件名和 SHA-256 均与精确发行制品匹配。公开稳定通道上线后，两个版本另行运行了原生更新检查。[公开通道核验](public-cli-native-update.json)

安装和升级后的两份程序及三份 embedding 资产均与包内字节完全相同。执行 `--version` 得到 `aster 0.5.0 (522ae9c01f7f)` 和 `9.4.0`。两份程序的 `--build-id` 都是 `aster-cli-pair-v1:6b491f767f3d84d3a584fd640e9adb0ddd3d7528:aarch64-apple-darwin`。[结构化回执](cli-macos-native-install-update.json)
