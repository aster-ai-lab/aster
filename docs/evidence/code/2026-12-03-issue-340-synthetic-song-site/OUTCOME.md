# Issue #340 synthetic song-site benchmark

Both `k3.1-pro` routes emitted initial assistant text and used tools, then exhausted the 178-second process budget without creating the website files. The second `glm-5.3` route rejected the arithmetic viability prompt with a provider rate or quota diagnostic at 676.8 ms. No song-site prompt was sent to either GLM route. The earlier `glm-01/glm-5.3` arithmetic check had also reached a rate or quota diagnostic. [Earlier arithmetic receipt](../2026-12-03-issue-340-latency/OUTCOME.md)

| Native ACP route | First assistant text from submit | Tool call observations from submit | Disposition |
| --- | ---: | --- | --- |
| `kimi-02/k3.1-pro` | 8,113.2 ms | Five settled calls at 8,176.1, 11,375.7, 22,779.3, 71,991.0 and 171,342.3 ms. Last call failed. | Deadline at 177,496.9 ms from submit. Zero of four required files, zero permission requests. |
| `kimi-01/k3.1-pro` | 10,304.5 ms | Four settled calls at 10,972.4, 14,081.4, 24,312.6 and 97,266.2 ms. Sanitized facts show `update_plan`, `ls`, `search`, `update_plan`. | Deadline at 177,446.7 ms from submit. Zero of four required files, zero permission requests. |
| `glm-02/glm-5.3` | — | One arithmetic viability attempt. ACP session opened, then the provider returned a rate or quota diagnostic. | Stopped this route after 676.8 ms. |

## Frozen inputs and checks

The synthetic scenario used a new brief and an empty initial workspace. It required four local files, a generated one-second 440 Hz waveform, timed lyrics, and local WAV and LRC uploads. The brief, acceptance checklist, and owner-controlled upload WAV and LRC were hashed before contacting the models. [Brief](fixtures/prompt.txt) · [Acceptance and SHA-256](fixtures/acceptance.json)

The runtime was the current staged macOS ARM64 `aster-acp` 9.3.9, build ID `aster-cli-pair-v1:c11bd556f067fdfcd4561bf93deea296f424839f:aarch64-apple-darwin`. The native stdio driver launched `aster-acp --cwd <fresh-workspace> --config <adjacent-acl> --config-overlay <offline-tools.acl> --model <exact-id>`, opened a fresh session, selected Auto permission mode and submitted the frozen prompt. Each song-site run used a disposable profile and workspace, a process budget of 178 seconds including startup, and network denial for tools. The client rejected permission requests and stopped a route on its first rate or quota diagnostic. [Offline tool overlay](fixtures/offline-tools.acl) · [Kimi-02 measurements](kimi02-song-sanitized.jsonl) · [Kimi-01 measurements](kimi01-song-sanitized.jsonl) · [Kimi-01 tool fact snapshot](kimi01-tool-fact-snapshot.json) · [GLM-02 viability measurement](glm02-viability.jsonl)

A separate self-test passed for the acceptance verifier on a known-good local control. It used Python `wave` and macOS `afinfo` for WAV validation, then Node with an isolated DOM to check the audio control, upload object URL, and lyric selection at 0.1 and 0.75 seconds. No model-produced website reached this gate.

## Explicitly not claimed

The reporter's exact song-request scenario is still pending. The pauses between tool events lack model and host attribution. Website acceptance, a comparable GLM timing, the GLM HTTP status, browser audio playback, and Studio rendering time remain unmeasured. The issue remains open.
