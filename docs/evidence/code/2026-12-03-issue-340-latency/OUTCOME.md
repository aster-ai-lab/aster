# Issue #340 arithmetic latency through native ACP

Three fresh `kimi-01/k3.1-pro` sessions returned the correct result, 69. The median from prompt send to first nonblank ACP assistant text was 5,990.6 ms. The median to ACP completion was 6,016.6 ms. `glm-01/glm-5.3` opened its ACP session and produced a provider rate or quota diagnostic 570.3 ms after submission. It emitted no assistant text. The campaign stopped requests to that route at the first provider diagnostic.

| Configured model | Sample | ACP session created after process launch (ms) | First ACP assistant text after submit (ms) | ACP completion after submit (ms) | Outcome |
| --- | ---: | ---: | ---: | ---: | --- |
| `kimi-01/k3.1-pro` | 1 | 268.3 | 5,990.6 | 6,016.6 | 69, end turn |
| `kimi-01/k3.1-pro` | 2 | 112.5 | 4,477.7 | 4,752.5 | 69, end turn |
| `kimi-01/k3.1-pro` | 3 | 105.1 | 6,576.9 | 7,102.3 | 69, end turn |
| `glm-01/glm-5.3` | 1 | 88.9 | — | — | Rate or quota diagnostic at 570.3 ms |

The designated relative `./config.acl` was absent in the checkout. The native parser accepted the adjacent ACL at `/Volumes/GXF-Q-8T/config.acl` and the home ACL at `~/.aster/config.acl`. Unoverridden launches through either file failed ACP `initialize` with code `-32603` because the configured default model was absent from the merged provider catalog. The adjacent file declared `kimi-01/k3.1-pro`, `kimi-02/k3.1-pro`, `glm-01/glm-5.3`, and `glm-02/glm-5.3`; the home file declared the two Kimi routes. The campaign used the adjacent ACL by reference and chose each `-01` route explicitly with `--model`. `-02` routes were outside this measurement. ACL files were read without changes.

## Verification

- macOS 27.2.1 (26B131), ARM64. Native `aster-acp` 9.3.9 from the current staged Studio app, build ID `aster-cli-pair-v1:c11bd556f067fdfcd4561bf93deea296f424839f:aarch64-apple-darwin`.
- Ran `aster-acp --cwd <fresh-workspace> --config <adjacent-acl> --model <exact-provider/model>` with a disposable home, profile and workspace per sample. The stdio client issued `initialize`, `session/new` and `session/prompt`. Every prompt used the exact historical arithmetic text `帮我计算(1+1+4)/2*23等于多少` and had a 100-second deadline.
- The timing records include the monotonic ACP measurements and the generation duration exposed by `model_info`. Generation duration measures the window after the provider's first token. All four attempts recorded zero ACP tool steps and permission requests. The records omit the provider address, secrets, raw errors and response prose. [Sanitized timing records](acp-arithmetic-timings.jsonl)

## Explicitly not claimed

These numbers measure the ACP boundary. Studio uses its own provider inventory and a generated ACP launch ACL, so the CLI ACL reference did not exercise the Studio session list, painted assistant text, or render overhead. The historical Desktop timing uses a different boundary and cannot establish a regression or improvement from these observations. The fixture did not record provider `firstTokenMs` or a numeric HTTP status for the GLM diagnostic. A comparable song-request website run still requires the exact original prompt, the initial workspace snapshot, and acceptance for playback, lyrics, and upload. The available samples do not support a performance change or closure of #340.
