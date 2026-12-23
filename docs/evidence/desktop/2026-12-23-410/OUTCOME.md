# Desktop account import scope (#410)

Desktop revision `91d932b` updates the subscription help in all eight locales.
The switch controls the Desktop launcher request in
`apps/web/src/lib/subscriptions.ts`. ACP combines this request with the
trusted ACL list in `crates/code/acp/src/config.rs`. Workspace configuration
cannot opt the host in. Disabling a launcher request leaves the trusted list
intact. Existing sessions may still use the account. Tools retain their file
access.

## Checks

macOS 27.2 arm64, Rust 1.97.1, default features. The web checks ran in the
working tree and on an isolated Desktop source snapshot with the scoped patch.

- `pnpm --dir apps/web test src/lib/subscriptions.test.ts` passed 2/2.
- `node scripts/check-i18n.mjs` passed for eight locales with 1,441 keys in the
  scoped snapshot and 1,459 keys in the working tree.
- From the parent working tree, `cargo test --locked -p aster-acp --lib -- --test-threads=1 a_logged_in_account_is_not_imported the_host_opts_in_through a_workspace_layer_cannot_opt without_any_acl_only_the_launcher`
  passed 4/4, covering absent opt-in, untrusted workspace overrides, trusted
  configuration and launcher opt-in.

## Remaining acceptance work

A strict policy needs independent per-client grants for credentials, history,
skills and external agents. A trusted denial must take precedence over launch
and environment settings. Show the effective grant source, model and destination
host before use. Recheck grants before reuse and test revocation in live and
restarted sessions. Keep audit records limited to nonsecret decision metadata.
The current direct host runner cannot enforce directory restrictions on arbitrary
subprocesses. That requires an explicit change to the host execution contract
and native enforcement tests.

## Explicitly not claimed

No new isolation mode, credential revocation, audit service, environment
filtering or filesystem enforcement. No third-party accounts or production
credentials were used in the fixtures. No native Windows or Linux checks.
