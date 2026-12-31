# Client grants, harness readiness and Codex session recovery

macOS arm64, K 0.9.3 offline, Python 3.13.18, Rust 1.99.1.
The isolated source exports exclude pending changes in the development checkout.
The desktop revision is bc001ec612afdf1df37e95fe2d023fcfa944cfb0.
The ToWork revision is 6ec2ea6579e248d5e696e0cadb83e0a96d578810.

## Reproduction and results

- In each client export, ran `cargo test --locked -p aster-proto -j 2`
  including TypeScript generation (199 Aster, 198 ToWork, all passed),
  `cargo clippy --locked -p aster-proto --all-targets --no-deps -j 2`
  and `cargo fmt -p aster-proto --check` successfully.
  `cargo fmt --all -- --check` passed in ToWork. Aster reported existing
  formatting differences including crates/aster-core/build.rs outside the patch.
- From each apps/web ran `node scripts/check-i18n.mjs` (1500 and 1467 keys in
  eight languages), `node_modules/.bin/tsc --noEmit`,
  `node_modules/.bin/vitest run` (257 and 254 passed) and
  `node_modules/.bin/vite build` successfully. The exports shared installed
  dependencies after comparing package.json and pnpm-lock.yaml.
  `just desktop-shared-check` verified both identities and 95 shared sources.
  All 95 staged blob IDs matched across products.
- In k ran `k lock --offline`, `k check apps/aster-desktop/main.k --offline`,
  `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host`
  and `k build apps/aster-acp/main.k --offline -o ../final-bin/aster-acp`.
  Reused the ACP binary after the desktop-only readiness correction.
  `k test tests/<name>.k --offline --build --timeout 120 --json` passed
  isolation_test (5), isolation_child_test (3) and skills_test (4).
- Initial strict-mode probes ended at EOF until child ASTER_HOME was
  propagated. Three repeated probes then passed. Browser recovery initially
  resumed a thread without starting the turn. The focused regression
  test_codex_one_time_selection_resumes_and_sends_once reproduced the failure
  before changing readiness signaling for non-standby launches and passed after.
- With the snapshot as working directory and the evidence scripts available,
  ran the following against the rebuilt host and production Aster renderer.

```sh
export ASTER_K_PAIR="$PWD/final-bin" ASTER_K_DESKTOP_HOST="$PWD/aster-desktop-host"
export PYTHONPATH="$PWD/scripts/kact"
python3 -m unittest -v test_desktop_codex_probe test_desktop_issue_replay test_desktop_providers.Connections test_k_desktop_history test_k_session_commands test_k_mcp_recovery
for name in accounts codex; do
  uv run --no-project --python 3.13 --with playwright==1.66.1 python "docs/evidence/code/2026-12-31-client-access/${name}_browser.py"
done
```

- 47 host tests passed, including CodeBuddy startup and ACP handshake
  failures, candidate fallback, explicit paths, client-specific grants and
  revocation. Both browser scripts checked the running host executable
  launched with `--port <ephemeral>` and used temporary profiles.
  Checked status at 1440 and 320 pixels, saved paths, skills alone, revocation,
  strict mode and reload. With synthetic Codex versions, automatic discovery
  and a manually pinned default both preserved the draft and original thread.
  Selection sent nothing. The next Enter produced one resume and one turn.
  An earlier concurrent run timed out waiting for the automatic chooser.
  The unchanged script passed both cases sequentially.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-resume437`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  1f2eeee463e7d43f5b94f7b762c66809d63ae02287f6499eb25c95f41fa6c09e.

## Explicitly not claimed

No native Tauri window or packaged release, actual WorkBuddy 5.12.3,
real account, paid inference, OS sandbox, Windows or Linux runtime,
legacy Rust workspace CI or fresh dependency installation was verified.
The bounded models do not prove arbitrary external client behavior.
