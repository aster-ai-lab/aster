# Scheduled-task drafts (#419)

`release_eligible: false`

## Scope

In the two desktop apps an interactive host can now negotiate the optional
`scheduledTaskDraft` capability. K returns a draft. Users can open it in the existing
local editor, revise it and explicitly choose Save. The desktop task store owns the schedule. A thread/call identity
makes repeated submissions idempotent without altering existing independent jobs.

## Focused checks

The focused tests used a separate snapshot of the K project during concurrent development.
The K compiler was v0.9.2. The variable `g` held the absolute path of `target/k-ga/issue419` under the checkout.
`k lock --offline` followed by
`k test --offline --build --require-tests --timeout 1200 tests/scheduled_task_test.k`
passed 2/2. Each desktop repository (`apps/desktop` and `apps/work`) also ran the following checks.

* `cargo test --locked -p aster-agent-acp --lib aster_session_meta_enables` passed 1/1.
* `cargo test --locked --target-dir "$g/proto" -p aster-proto export_bindings_scheduledtask` passed 1/1.
* `cargo test --locked -p aster-core --all-features --lib tasks::` passed 8/8.
* `cargo test --locked -p aster-core --all-features --test websocket` initially timed out during concurrent builds.
  A serial rerun from `crates/aster-core` of each unchanged WebSocket test binary exited 0,
  including save, edit, duplicate submission and management checks. Test binaries were
  `../../target/debug/deps/websocket-d8ee53299ba55f3a` in Desktop and
  `../../target/debug/deps/websocket-e01f12fbcdbde354` in ToWork.
* `cargo fmt --all -- --check` and `CARGO_NET_OFFLINE=true cargo clippy --locked -j 2 -p aster-agent-acp -p aster-proto -p aster-core --all-targets --all-features --no-deps` each exited 0.
* From each tenant's `apps/web`, `pnpm exec vitest run src/lib/taskDraft.test.ts src/state/taskMode.test.ts` passed 5/5.
  `pnpm check:i18n` covered 1,501 entries across eight locales and `pnpm typecheck` exited 0.
  `pnpm exec vite build --outDir "$g/$app-dist"` built a fresh renderer for each app.

## macOS arm64

The commands below ran from the repository root. Each test used a fresh host build,
a separately built renderer and the pinned V5 K ACP. The [driver](task419.py) ran from
`target/k-ga/issue419/task419.py` with SHA-256 `d9c3e7101556c708b6d4b552a395541f70da674a8c1940a385890e4d437130b3`.

```sh
g="$PWD/target/k-ga/issue419"
for app in desktop work; do
  cargo build --manifest-path "apps/$app/Cargo.toml" --locked -p aster-cli --all-features --bin aster-client -j 2
done
python3 -IBu "$g/task419.py" protocol --agent target/k-ga/083/pinned/aster-acp
for app in desktop work; do
  target/k-dev/web-driver/bin/python3 -IBu "$g/task419.py" "$app" \
    --agent target/k-ga/083/pinned/aster-acp --host "apps/$app/target/debug/aster-client" \
    --web "$g/$app-dist"
done
```

| Artifact | SHA-256 |
| --- | --- |
| Pinned K ACP | `61499604df1f3eba66238880e4c7f8dbb3d81c910b0cac67560a4bc302ccdabe` |
| Aster service | `b7cfd262d7034b9ba1bd694926ced69e42375eaca879c8c3a0ae21aba31a104d` |
| Aster renderer index | `fb549f32c1fd4c10a1c8ab8e673007f1a26c45fe358010a605375f628e721c03` |
| ToWork service | `50329ed902877f222ccc92ef8772f6c251c97cbe9b26fe955cf47a1f43ec8d82` |
| ToWork renderer index | `a23b46fa79d8e26461200b97b1d6ecd015566e22c8a9cc4bf3a31eb06417c5d3` |

The JSON-RPC probe passed all four cases (absent, false, malformed, true).
With local model responses, real K ACP, native services and real storage,
Chromium passed 2/2 app scenarios. No task existed before confirmation or after cancelling.
The saved draft became visible in 166 ms for Aster and 937 ms for ToWork in the final run.
Both showed a chat origin and next run at minute ten, paused, survived host restart,
changed the rule, resumed and deleted. No page errors were observed.

## Windows x64

After the V5 Windows x64 verification gate exited 0, the [Windows driver](windows419.py)
reran the same [protocol checks](task419.py) on native Windows AMD64 10.0.22631.
The command below uses a variable for the approved SSH host alias.

```sh
CARGO_NET_OFFLINE=true target/k-dev/web-driver/bin/python3 -IBu \
  docs/evidence/desktop/2026-12-25-release-083/windows419.py "$WINDOWS_TEST_HOST"
```

Build ID `aster-cli-pair-v1:522de61ebbedd4de8b171bee904ca07261e83761:x86_64-pc-windows-msvc`
and executable SHA-256 `11797f52017751c592a4162cb70175b3ab7c574f89859cae351b716f8dc120c2`
matched the verified artifacts. All four cases passed. The tool stayed absent for
missing and false capability values. A malformed value returned JSON-RPC error
`-32602`. With explicit opt-in, K produced one pending draft and a matching
completed event. The loopback model received the review requirement and
confirmation that nothing had been scheduled. The driver exited 0 and removed
its temporary directory without replacing an installed application.

## Explicitly not claimed

No live provider, full Windows WebView2 UI or timed delivery of a real notification.
Existing operating-system jobs are neither discovered nor imported. The draft cannot itself
run a scheduler. Other shell commands retain their existing permission rules.
