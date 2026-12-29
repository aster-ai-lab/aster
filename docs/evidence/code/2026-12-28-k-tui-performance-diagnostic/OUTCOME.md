# K/KTUI performance diagnostic

This is an A/A and A/B POSIX PTY diagnostic using the current K pair and the
pinned Rust TUI test anchor. It is diagnostic evidence, not release approval.

## Run

`python3.12 scripts/kact/tui_perf.py --baseline target/k-stable/verified/target/native/pair/bin --candidate target/tui-current-pair-1/bin --anchor target/k-native-ready/pinned/target/observer/debug/deps/tui_913_real_llm-d3734b1f6aa9c1c1 --out target/tui-perf-current-30 --pairs 30 --stepped`

All 120 launches completed with exit code zero. Every workload had four
matching requests and the same request digest. There were no unmatched blocks.
The report is `target/tui-perf-current-30/report.json`.

## Result

The 30-block P50 diagnostic was inconclusive overall. Reply-full latency and
all sampled memory and CPU metrics were nonpositive for K versus the same-block
A/A control. First-frame, key, first-reply and release-to-full intervals were
within the measured A/A noise. The p50 quantile result was `within_noise` for
every metric. No performance regression was observed in this diagnostic.

## Explicitly not claimed

The report remains `diagnostic_only: true` and `performance_parity: null`.
There are no P95 or P99 results. The required thresholds need at least 200 and
1,000 complete blocks respectively. This run does not measure native Windows,
sustained throughput, display scanout or a full process-tree memory peak.
