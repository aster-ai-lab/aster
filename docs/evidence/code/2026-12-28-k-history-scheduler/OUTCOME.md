# K history scheduling for Desktop and ToWork

K chooses when to poll the agent, read local history, drain queued work,
remain idle or increase the retry delay. Rust owns the clocks, storage and
agent processes. Session and history workers initialize the same K runtime.

## Bounded comparison

On macOS 27.2.1 arm64 with Rust 1.97.1, a temporary in-module test ran
`cargo test --locked -j3 -p aster-core --all-features --lib record_watch_steps`
in Desktop before (ec476402) and after the change. It called WatchState::step
on the actual Rust implementation, then on the new K implementation through
the Rust bindings. The probe was removed before workspace checks.

Iterate masks 0 through 16383 in ascending order. The bits from low to high
select disk store, installed, fully watched, requested, explicit, running,
visible, returned now, has open threads, protocol queue, retry one second in
the future, offline = Some(false), session changed now, and nonempty queue.
Absent optional values are None. For each mask, iterate protocol ages
[-1, 0, 1, 59, 60, 119, 120, 599, 600] and then scan ages [-1, 0, 4, 5, 59, 60]
in seconds, with -1 for no previous event. Record idle, local drain, protocol
drain, local scan or protocol scan as one byte from 0 to 4 respectively.

`cmp` found zero differences across 884,736 rows. Both streams had SHA-256
`ec1632dd04855cb0e27c82f2396bce20ce3de9f8fead2aa932a31bb5e0d08b92`.

## Verification

- In each crates/aster-core, K 0.9.3
  `k verify k/desktop.k --no-cache --solver builtin --cross-check --check-freeze k/session.lock`
  reported 23 compiler proofs and 46 SMT proofs including 21 history obligations,
  zero unknowns and zero disagreements. `python3 k/generate.py "$compiler"`
  reproduced the native source in each app. The two sources matched.
- The queue probes described in [native queue](../2026-12-28-native-k-queue/OUTCOME.md)
  passed again in both apps. Zig cc compiled and linked the queue, protocol,
  watch and backoff probe on x86_64-windows-gnu and x86_64 and aarch64 Linux musl.
- `just desktop-shared-check` verified 91 sources and both product identities.
  `kact --validate -W` passed for each release.yml and ToWork publish-desktop.yml.
- Desktop 5469eb85 and ToWork 0e44dbbe passed the same format, core Clippy,
  workspace Clippy, workspace test and host build commands recorded in the
  native queue report above. Desktop passed 545 tests and ToWork passed 555,
  with 15 ignored in each and zero failures. The existing history worker
  tests exercised scan timing, visibility, retry and idle behavior.
- Repeated the same ten headless Chromium scenarios with the rebuilt hosts
  and the same K CLI/ACP pair. All four recovery, two model switch and four
  Office review cases passed.

## Explicitly not claimed

No proof of host clock behavior, external providers, the FFI, complete Rust
replacement or the whole application. Cross-linking does not establish native
Windows or Linux behavior. No native window, signing, installer or release
qualification. GitHub reported billing or spending limits on app runs
52199211979 and 52199224203.
