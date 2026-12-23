# Desktop #410 — Block all account imports

The Aster subscription settings now expose a separate account import block.
Enabling it removes every Desktop import request, including repeated lists
and Quark, then sets `--deny-account-imports` once. Disabling it removes
the block without restoring previous Desktop requests. The UI explains
that trusted configuration may authorize imports again, in-flight requests
may finish, the next send reloads the settings, and file access by tools
remains unchanged.

## Verification

On macOS arm64 with Node 24.21.0 I used an isolated Desktop snapshot from
`git archive 9bcf08b` with #412 Web, its generated thread bindings and
the #410 Web change. The existing installed dependencies and Office output
were linked. From Desktop `apps/web` I ran

```sh
node_modules/.bin/vitest run src/lib/subscriptions.test.ts
node_modules/.bin/vitest run
node scripts/check-i18n.mjs
node_modules/.bin/tsc --noEmit
node_modules/.bin/vite build
node_modules/.bin/vite build --mode mock
node_modules/.bin/vite preview --mode mock --host 127.0.0.1 --port 53410 --strictPort
```

The original implementation failed both new tests. A conflicting argument
list still showed Cursor enabled and no global block helper existed.
After the fix all 4 subscription tests and all 188 Web tests across 30
files passed. These cover removal of repeated and malformed requests,
preservation of model and overlay arguments and preventing grants from
returning. Type checking and 1,445 translation keys in eight languages
passed. Both builds passed with existing crypto and chunk-size warnings.

In a separate shell with `WK` set to the compiled
[WebKit harness](../2026-12-23-408/webkit.swift) and `E` to this directory
I ran the [settings replay](accounts.js).

```sh
"$WK" 'http://127.0.0.1:53410/settings/models?lang=en' "$E/accounts.js" final
```

The replay passed 1/1. It enabled Cursor, blocked account imports,
checked that Cursor, Codex and Grok were off and disabled, then removed
the block and confirmed Cursor remained off.

## Checking a model before sending

On an isolated Desktop `e1a491c` Web snapshot with the generated
`ConfigChoice.ts` and `CredentialSource.ts` bindings and picker changes,
I repeated the checks above. The picker shows the last loaded model
details and explains that settings changes require a reload. Its selected
model tooltip and accessible description include the full model ID, the
reported credential source and the service host. Missing fields are shown
as unreported.

The two additional focused tests failed before implementation. Afterward
6/6 subscription tests and 190/190 Web tests in 30 files passed. They
cover configuration, Cursor, Codex, Grok, Quark and omitted metadata.
Type checking and all 1,450 translation keys in eight languages passed.
Production and mock builds succeeded with existing crypto and chunk-size
warnings. I served that mock build and used the same WebKit harness for
[the picker replay](source.js).

```sh
node_modules/.bin/vite preview --mode mock --host 127.0.0.1 --port 53416 --strictPort
# In another shell
"$WK" 'http://127.0.0.1:53416/new?agent=aster&lang=en' "$E/source.js" final
```

The replay passed 1/1. It distinguished two Atlas models, changed the
selection from `one/atlas` using configuration at `one.example` to
`two/atlas` using a Cursor account at `two.example`, and confirmed that
the previous host disappeared. The third model lacked both metadata
fields. No message was sent. This tests display of the catalog snapshot
and does not verify subsequent network routing.

## Explicitly not claimed

The renderer test used the mock transport. It does not establish native
credential access, session retirement, child-process isolation, file
restrictions, a full audit trail or behavior on Windows and Linux. No
real login, user settings or account data were used.
