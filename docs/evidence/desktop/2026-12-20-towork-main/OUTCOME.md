# ToWork integration on main

The apps/work gitlink selects f66844b132233c29a42a738a94440dc92ee6481c.
The product sources remain in the private submodule. Aster supplies the
matching desktop catalogue, provider-file operations, session handling,
opt-in computer tool and provider transport handling.

## Verification

- Exported the staged Aster sources with `git checkout-index` and included
  the pinned Studio sources. On macOS arm64 with Rust 1.97.1,
  `cargo fmt --all -- --check` and
  `cargo check --locked --offline -p aster-acp -p aster-core --all-targets -j 6`
  passed. The latter emitted warnings including unused functions and
  unreachable patterns. The pair build used the staged source list via
  ASTER_CLI_PAIR_SOURCES. Debug information and incremental builds were off.
- In apps/work/apps/web, `pnpm test` passed 178 tests in 27 files and
  `pnpm build` passed on macOS. Windows passed the five agent-options
  tests, TypeScript checks and the production renderer build.
- On both hosts, seven headless scenarios exercised catalogue failures,
  retries, explicit selection, empty catalogues and a changed default.
  Six cases blocked submission without a start request. A changed default
  required a new confirmation. The tests used isolated profiles and loopback
  providers.
- In apps/work, `node scripts/check-model-routing.mjs CLIENT ACP SEED`
  passed on macOS and Windows with the native debug client, release ACP
  and bundled ACL. Coverage included two catalogue reorderings, removal
  without fallback and four quick chats across four restarts.

## Explicitly not claimed

The runtime tests used local candidate binaries. The isolated staged-source
check verified compilation. No real provider accounts, native desktop
interaction, signed release or complete product acceptance was verified
by this integration check. Hosted ToWork CI did not start due to the
account billing or spending limit.
