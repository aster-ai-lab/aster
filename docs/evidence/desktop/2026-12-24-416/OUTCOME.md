# Slash menu discovery (#416)

The built-in local agent now combines its existing slash commands with user
and project skill references, installed skills, installed MCP connectors and
trusted workspace connectors. The file reference wins a duplicate skill name.
A connector selection fills an editable request. The management row opens
the connectors page. No trust request is sent by the menu.

## Verification

macOS arm64. In each client checkout:

- Before the fix, the Aster mock quick chat had two file skills and no
  installed packages. The browser assertion for /skill-creator failed.
- `pnpm --dir apps/web test --maxWorkers=3` passed 243/243 tests in 42 files
  per client. The merge tests cover precedence, duplicate connector names,
  untrusted entries and partial catalogues.
- `pnpm --dir apps/web build` passed in both clients, including type checking.
- `pnpm --dir apps/web dev:mock --host 127.0.0.1 --port 55161` (55162 for the
  second client) served current sources to headless Chromium. The focused
  Playwright run opened `/new?agent=aster&lang=en`, using the built-in
  skill fixtures and synthetic connector responses. Both clients passed
  the following checks:
  1. Quick chat requested user skills without a project lookup. Filtering
     /SKILL-cr and pressing Enter inserted the skill reference in the draft.
  2. Clicking the filtered Zotero entry inserted an editable MCP request.
     Selecting the management entry opened /connectors.
  3. A project request used its own path and null trust. The trusted
     connector was selectable by keyboard and the pending one was absent.
  4. Codex and simulated remote clients issued no local catalogue requests.
  5. With the market unavailable, a delayed result from a closed menu
     did not replace the new skill list after reopening.

Aster Desktop: `cargo test --locked -p aster-core --all-features --lib catalog::tests`
passed 3/3. From the parent, `just desktop-shared-check` passed for 74 files
and both identities, and `python3 -B tests/desktop_shared.py` passed 4/4.

## Explicitly not claimed

No native WebView run, live model or MCP invocation, per-tool MCP inventory,
automatic import from Claude configuration, or installer release. The
workspace catalogue exposes server identity and trust only.
