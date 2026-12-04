# Core and ACP 9.4.1 and Aster CLI 0.5.1

- Preserve the identities, order, and result bytes of retained tool calls when a session compacts its history. Earlier sessions with missing identities get a diagnostic naming the affected compaction. Explicit compaction can recover the surviving conversation. [Issue #363](https://github.com/aster-ai-lab/aster/issues/363)
- Show the specific cause when Run cleanup cannot finish. ACP returns a typed error, the terminal exits the active turn, and a follow-up explains when the previous Run still holds the permit. [Issue #360](https://github.com/aster-ai-lab/aster/issues/360)
- Keep the fullscreen follow-up input's top and bottom padding stable while a reply streams. Normal-height windows preserve the same spacing when typing or clearing a draft. [PR #365](https://github.com/aster-ai-lab/aster/pull/365)
- Detect image media types from the actual file signature when it disagrees with the filename. ACP preserves the original image bytes. [Issue #364](https://github.com/aster-ai-lab/aster/issues/364)

Core 9.4.1 is the Rust SDK source at the `aster-acp-v9.4.1` tag and is embedded in ACP 9.4.1. CLI 0.5.1 ships the paired `aster` and `aster-acp` binaries with offline embedding assets. [Release and update channels](../../../docs/release-governance.md)
