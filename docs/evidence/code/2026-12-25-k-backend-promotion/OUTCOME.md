# K backend promotion and local qualification

2026-12-25 · macOS arm64 · K 0.9.2 · Rust 1.97.1 · release_eligible: false

## Scope

The default local build and launch routes for the terminal, Desktop and ToWork select the K companion. The TUI and desktop hosts still use Rust. The CLI Cargo graph is checked for a Rust backend. The K pair stamp binds target, K source inputs, TUI inputs and embedding mode. A desktop companion requires bundled embeddings. Reference commands remain explicit. The older Studio host and Rust SDK consumers have separate compatibility obligations.

The pre-migration archive `rust-source.tar.gz` has SHA-256 `57428cbf4a6ef709ca50f577a777048ee7c94a33748ae3b1202e7539bc439990`. A trial restore compared 1,619 entries, including local changes. The original tree is recoverable from the private local backup identified by `target/k-ga/backup`. No archive of user state is shipped. 1,206 source files moved to `crates/rust-reference`. The existing Cargo manifests refer to the moved source. The connector notes required by the legacy host remain available to it.

The first provider comparison identified an additional initialization field for clients that never negotiated side questions. The terminal now opts into `aster/btw`. An omitted or false capability keeps the old response, true enables it, and wrong types are rejected. The additional task draft capability is also opt-in. No ledger replay comparator or normalization was relaxed.

## Build and proof

Commands below use the repository root. Local output directories are disposable. The evidence is for this working copy and includes changes beyond the base revision.

```sh
G=target/k-ga
(cd k && k lock --offline && k lock --offline --locked)
ASTER_TLA_JAR="$G/tlc.jar" python3 scripts/kact/formal.py --output "$G/formal5"
python3 scripts/kact/candidate.py build
just build
P=$(cat "$G/paired-v5")
python3 -Bu docs/evidence/code/2026-12-25-k-backend-promotion/negotiation.py "$P/aster-acp"
just k-release-test
```

The lock check, formal run, candidate build and local pair build exited 0. The K input digest across 293 files is `487f78361afea1816731afad7359ef162cfd0e8cd3aa6b7a24b8fcb73d4d1c03`. The unpaired development candidate SHA-256 is `76015201c1c1eaadde59aa4ea6fc158240f882ed9813d0cd2d021d607aa2c11d`. The paired ACP SHA-256 is `61499604df1f3eba66238880e4c7f8dbb3d81c910b0cac67560a4bc302ccdabe`. Both use that digest. Handshake cases passed 6/6. Inventory tests passed 219/219.

The unchanged proof locks verified 270 obligations with independent Z3 checks. TLC explored 257,336 distinct states across 14 bounded models, including 72,191 ScopeTree states. The per-model counts, search depths and proof assumptions are in [the proof record](proof.json). These bounds cover the named models only.

## Compatibility and regression

- `cargo fmt --all -- --check` and `cargo check --locked -p aster-core -p aster-acp --tests` exited 0. The separately executed `cargo clippy --locked -p PACKAGE --all-targets --no-deps` commands for `aster-core`, `aster-acp` and `aster-pager` exited 0 with warnings.
- `python3 -B tests/workspace_dependencies.py` passed 9/9, `python3 -B tests/account_import_contract.py` passed 2/2, `python3 -B tests/release_governance.py` passed 20/20 and `python3 -B tests/code_release_workflow.py` passed 8/8.
- `python3 -B tests/agent_runtime_boundary.py` returned 24 passes and 1 error. The reference ACP depends directly on two terminal packages above its recorded ceiling. The pre-move check already failed earlier on the ACP description.
- `python3 -B tests/studio_runtime_authority.py` returned 5 passes and 2 failures for alternate execution ledgers and the static execution catalog. The pre-move run also had those two failures and one error. The legacy Studio host was not changed.
- See [terminal evidence](terminal.md) for client binary identity, 6/6 session switches in both directions, the negotiated side channel, 90 hermetic PTY cases and the separate goal deadline case. The desktop acceptance record is [here](../../desktop/2026-12-25-release-083/OUTCOME.md).

## Scope, clients and replay

```sh
for check in fork compact turn; do
  python3 -Bu "docs/evidence/code/2026-12-25-scope-tree-hardening/$check.py" "$P/aster-acp"
done
just k-test
python3 -B docs/evidence/code/2026-12-25-k-backend-promotion/windows.py 4090 "$G/windows"
for arch in arm64 x64; do
  CARGO_NET_OFFLINE=true target/k-dev/web-driver/bin/python3 -IBu "$G/linux/v5.py" "$arch"
done
for group in providers sessions protocol effects; do
  python3 scripts/kact/replay_matrix.py --group "$group" --profile "$G/profile5.json"
  just k-contract-receipts "$G/replays5/replay-$group"
done
for suite in wire_contracts session_transitions agent_contracts; do
  just k-replay-audit "$G/replays5/replay-protocol/$suite"
done
```

The paired local ACP passed 5/5 fork cases, 2/2 compaction cases and both scripted scenarios for an active turn, reload and follow-up. Nine calls in one turn included a deliberate tool failure and checked two isolated path sets. The isolated kact smoke returned 0. Native Windows x64 passed 18/18 checks on a remote test host. Debian 12 arm64 under HVF and x64 under TCG each passed the stream, three expected RPC error codes, identity and EOF checks. The Linux driver is archived as [linux.py](linux.py). The VMs and temporary credentials were removed after testing.

The profile used the frozen Rust reference `target/k-dev/scope-rust-baseline`, K pair directory `$P`, fixture `target/k-dev/ref-data`, publisher `target/k-dev/ref-plugin`, LSP directory `target/k-dev/ts-lsp/node_modules/.bin` and output `target/k-ga/replays5`. Rust ACP SHA-256 was `2e1f401af40e1469a0cd8025b5129d177fe2666bd51fba9db56aea1694174ddd`. All four groups passed, together with 4/4 receipt audits and 3/3 replay audits.

| Group | Suites passed | Selected results |
| --- | --- | --- |
| providers | 2/2 | 400/400 configurations, 4,800/4,800 equivalent RPCs and 42 provider cases |
| sessions | 6/6 | Session, history, goal, goal events, reviews and worktrees |
| protocol | 5/5 | 33 entry point pairs, 2,080/2,080 K wire trials, 512/512 identical transitions, 20 command pairs and 576/576 K scheduling scenarios |
| effects | 3/3 | 1,000/1,000 per implementation, zero tool status, permission or disk digest differences. Memory and plugin suites returned 0 |

The checked-in replay-sessions fixture predates this qualification. Current report identities are recorded separately.

## Native K tests and final identity

```sh
just k-unit
(cd k && k test --offline --build tests/guard_test.k --filter test_process_timeout_cleans_child_group --require-tests --json)
# The same single-case command ran three times in total.
just k-unit
(cd k && k lock --offline --locked)
for target in darwin-arm64 darwin-x64 linux-x64 linux-arm64 win32-arm64 win32-x64; do
  python3 scripts/build-desktop-acp.py "$target" --verify
done
```

The first complete run on this digest passed 354/355. The child-group timeout test reached the expected timeout result, then failed its `started` output assertion at line 66, before checking the delayed file. The three isolated repetitions passed 3/3 with the original 250 ms timeout and original descendant check. The complete rerun under kact 0.7.2 passed **355/355** with zero failed, skipped or filtered tests in 2,602,538 ms. It included the same child-group case. Both manifests were byte-identical, SHA-256 `65e140f36f20326c1b11557b4a37490e8f4515a522aa9f6227c8623b858514fb`. The initial failure did not recur. Its cause is unconfirmed. No timeout, expected result or test source was changed between these runs.

The final frozen dependency check returned 0. All six desktop ACP identities verified against the same source digest. The [machine-readable results](results.json) bind the unit reports, TLC counts, independent SMT checks, paired agent, replay report hashes, target binaries and client tests. The [release candidate checks](../../desktop/2026-12-25-release-083/OUTCOME.md) include Apple receipts. The final review checked local evidence links and the specified path and credential patterns in both new evidence directories. The three repository diffs passed `git diff --check` with empty indexes.

## Explicitly not claimed

No enterprise GA, production eligibility, exhaustive equivalence, 100 percent code coverage, unbounded proof or sandbox isolation. The reference SDK and Studio still require Rust. No paid Cursor or live goal suite was run. An earlier online smoke exercise with a different binary is excluded from these counts. No source backup is a public release artifact.
