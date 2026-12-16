# Desktop stream rendering

macOS 27.2 arm64. A production renderer in the debug Rust browser host used the checkout's paired ACP and an isolated loopback SSE provider. Each workload sent 56 packets at 95 ms intervals, once before and once after the change. The viewport was 1280 × 800 in headless Chromium. Frame sampling tracks visible Markdown text length until the end marker. Task time is the CDP TaskDuration delta from send through 500 ms after the marker.

| Workload | Visible changes | P95 change interval ms | Frame intervals over 34 ms | Largest scroll step px | Main thread ms | Layout ms |
|---|---:|---:|---:|---:|---:|---:|
| Chinese prose | 56 → 318 | 100 → 17 | 0 → 0 | 34 → 19 | 777 → 648 | 16 → 55 |
| 280 paragraphs | 56 → 319 | 100 → 17 | 0 → 0 | 166 → 45 | 1034 → 930 | 31 → 84 |
| 504 lines of TypeScript | 54 → 321 | 150 → 17 | 12 → 0 | 352 → 49 | 3848 → 1714 | 313 → 549 |

More frequent updates increased layout time. Worst visible gaps were 117, 133 and 100 ms respectively. A separate test held scrollTop at 914 px for 900 ms as content grew by 1524 px. Jump to latest restored a zero bottom gap. All three final DOM text captures matched the baseline byte for byte. A 1000-packet run at 4 ms intervals matched the earlier unbatched pacing run.

## Checks

From apps/desktop. Temporary drivers, logs, recordings and baseline binary are local run artifacts.

```sh
pnpm --dir apps/web typecheck
pnpm --dir apps/web test
pnpm --dir apps/web build
cargo build --locked -p aster-cli --all-features --bin aster-client
cargo build --locked -p aster-desktop --features tauri/custom-protocol
codesign --force --sign - target/debug/Aster.app
codesign --verify --deep --strict target/debug/Aster.app
bash /tmp/issue381/smoke.sh
d=/tmp/aster-stream
acp="$PWD/../../target/debug/aster-acp"
FIXTURE="$(head -1 "$d/before.log" | cut -c6-)/测试 Aster.app/Contents/MacOS/Aster" bash "$d/metrics" original
bash "$d/metrics" final
for mode in normal long code; do cmp "$d/original-$mode.txt" "$d/final-$mode.txt"; done
node "$d/scroll.cjs" "$acp" long jump2
node "$d/flood.cjs" "$acp" normal floodfinal
cmp "$d/first-normal.txt" "$d/floodfinal-normal.txt"
node "$d/video.cjs" "$acp" normal demo
PYTHONPATH=/tmp/star-art/ax python3 -u "$d/testax.py" "$acp"
git diff --check
git -C ../.. diff --check
```

121 Vitest tests across 18 files passed. All four smoke groups passed, covering 13 previews, folder picker, production chat including scroll release and resume, and proxy reconnect. The local debug bundle received the rebuilt binary and an ad hoc signature. Agent-desktop clicked Send in a nonactivating WebKit panel running the fresh host, captured partial and final content and checked the panel stayed unfocused at each step. The separate Chromium recording decoded at 1280 × 800 for 12.76 s.

From specs/tla with TLC 1.7.4 on the classpath ran `java tlc2.TLC -workers 2 -config DesktopStream.cfg DesktopStream.tla`. TLC explored 504 distinct states out of 7039 generated. Prefix integrity, monotonicity and eventual catch-up passed for one contiguous run of up to eight deltas with overlapping snapshots and fair completion. Unit tests cover barriers, sequence gaps, hidden windows and switching items and threads.

## Soft text reveal follow-up

The streaming tail fades from 20% opacity and 2px blur over 180 ms. Up to 12 keyed runs animate independently. Existing text and final output stay clear. The active debug instance was left running. The replacement binary was signed in a temporary copy of the app, verified and moved into place after comparing the resource seals.

From apps/desktop on the same macOS machine, these checks passed.

```sh
pnpm --dir apps/web test
bash /tmp/aster-stream/build
cargo build --locked -p aster-desktop --features tauri/custom-protocol
codesign --verify --deep --strict target/debug/Aster.app
d=/tmp/aster-stream
acp="$PWD/../../target/debug/aster-acp"
bash "$d/metrics" fade
for mode in normal long code; do cmp "$d/final-$mode.txt" "$d/fade-$mode.txt"; done
node "$d/verify.cjs" "$acp" normal tested
PYTHONPATH=/tmp/star-art/ax python3 -u "$d/testax.py" "$acp"
```

124 tests in 18 files passed. Chromium showed 314, 316 and 320 visible changes for prose, paragraphs and code, with 17 ms P95 gaps and zero frame intervals above 34 ms in all three samples. Main thread times were 764, 877 and 1270 ms, with increased cost for short prose compared with the earlier 648 ms sample. All three final DOM texts matched. The separate style probe found 681 translucent blurred span samples, a peak of 12 spans, zero animation violations across 82 reduced-motion frames and no leftover spans after completion. The 11.64 s recording switches to reduced motion partway through the response. The nonactivating WebKit agent-desktop check captured partial and final text. This follow-up did not repeat the entire proxy and browser smoke suite.

## Explicitly not claimed

No renderer timing guarantee, proof of the React implementation, real network benchmark, native Tauri performance trace or release. The new Windows run was blocked by SSH failing to assign the requested address on 4090. Linux and high-refresh hardware were not measured.
