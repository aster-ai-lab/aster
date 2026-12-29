# K/KTUI P95 performance diagnostic

This is the second 200-block interleaved A/A and A/B PTY run using the current
K pair and the pinned Rust TUI test anchor. It is diagnostic evidence and does
not qualify a release.

## Run

`python3.12 scripts/kact/tui_perf.py --baseline target/k-stable/verified/target/native/pair/bin --candidate target/tui-current-pair-1/bin --anchor target/k-native-ready/pinned/target/observer/debug/deps/tui_913_real_llm-d3734b1f6aa9c1c1 --out target/tui-perf-current-200b --pairs 200 --stepped`

All 800 launches completed with exit code zero. Every four-launch block had
matching requests and a matching request digest. The one unmatched A/A block
from the first 200-block run did not recur. The report is
`target/tui-perf-current-200b/report.json`.

## Result

P95 results were within the measured A/A noise for first frame, key response,
first reply, full reply, client RSS, tree RSS, wait4 RSS and CPU. The
`release_to_full_ms` P95 interval was inconclusive. The aggregate diagnostic
remains `inconclusive` and `performance_parity` remains null. P50 results were
also within noise.

## Explicitly not claimed

P99 is not measured because it requires 1,000 complete blocks. This does not
measure native Windows, sustained throughput, display scanout or a full
process-tree memory peak. No release eligibility is claimed.
