# Aster TUI release qualification

Baseline CLI 0.4.8 and ACP 9.3.8 reproduced the missing composer padding and the duplicate Goal checklist in macOS Terminal. The candidate preserves one row above and below the draft at 17 rows and taller. At 16 rows and shorter it preserves the existing height budget. The live Tasks pane owns the automatic checklist. Explicit `/goal status` and terminal Goal reports still show the full details.

## Local acceptance

The host was macOS arm64 with `rustc 1.97.1`. The native fixtures used a loopback model server and disposable profiles. The final Bash bridge adjustment was exercised with a fresh local CLI and ACP pair. Its shared identity was `aster-cli-pair-v1:6dd524b8df21135b97b9e6148693fce12086c5d5:aarch64-apple-darwin`.

| Command or fixture | Observed result |
| --- | --- |
| `cargo build --locked -p aster -p aster-acp --bin aster --bin aster-acp` | Both binaries built and reported the same build ID. |
| `cargo test --locked -p aster-core --lib run_resource_settlement -- --test-threads=1` | 11 passed, including four run-cleanup regressions detected in the preceding candidate. |
| `cargo test --locked -p aster-core --lib coalesce_tests -- --test-threads=1` | 3 passed. |
| Paired native PTY execution fixtures | 9 Fullscreen and 1 Minimal scenario passed. A quiet-tail Bash command streamed output before settlement. Cancellation stopped a delayed write, settled one failed receipt, and allowed another prompt. |
| Paired macOS Terminal with Fira Code before the final Bash bridge adjustment | 10 passed. Included Chinese draft, 96-column and 68-column frames, resize, active Tasks and child state, and the full Goal snapshot on request. |
| Paired recovery fixtures before the final Bash bridge adjustment | 10 passed. Included known and unknown side effects, cold Goal recovery, cancellation and reopening, and the cause shown for a corrupt fact record. |

## Explicitly not claimed

The local checkout contained other pre-existing changes. Published artifact qualification and local native fixtures have independently recorded identities. The visual observations cover the recorded macOS Terminal font and dimensions. Live streaming was exercised for built-in Bash in the supervised invocation path. The run-owned background-task fixture reached its running state, and the HTTP 429/503 fixtures entered their retry paths. Their terminal UI states were outside the observed runs.
