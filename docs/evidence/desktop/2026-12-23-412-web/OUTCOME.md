# Desktop #412 — Navigating conversation branches

The previous renderer could request a fork when the agent supported it
but had no links back to the source turn or groups for independent branches.
The renderer now reads the source and turn IDs from thread summaries.
It fetches direct forks in pages for agents advertising fork support.
Returning to a source resolves the exact end-of-turn ID across history pages
and uses the timeline's existing window and scroll behavior.

Sidebar groups keep independent threads in the normal thread menu, with
their own names and archive state. A filtered or archived source leaves its
visible branches accessible. The expansion state uses the existing sidebar
preferences.

## Verification

On macOS arm64 with Node 24.21.0, I used a Desktop `git archive 9bcf08b`
snapshot plus the Web changes and generated `ThreadSummary.ts` and
`ThreadsListParams.ts`. Installed dependencies and the existing Office
output were linked into the snapshot. From Desktop `apps/web` I ran

```sh
node_modules/.bin/tsc --noEmit
node_modules/.bin/vitest run src/lib/threadForks.test.ts
node_modules/.bin/vitest run
node scripts/check-i18n.mjs
node_modules/.bin/vite build --mode mock
node_modules/.bin/vite preview --mode mock --host 127.0.0.1 --port 53412 --strictPort
```

Type checking passed. Both new tests passed, including the nested and
missing-parent cases and an older page with a distinct turn-end ID.
Vitest passed 186/186 across 30 files. Localization passed 1,443 keys
in eight languages. Vite built the renderer with existing chunk size
and browser crypto warnings.

In another shell, with `WK` set to the compiled
[WebKit harness](../2026-12-23-408/webkit.swift) and `E` to this directory,
I ran [the browser replay](forks.js) against that build.

```sh
"$WK" 'http://127.0.0.1:53412/t/codex%3A019a7f3e-raw-log?lang=en' "$E/forks.js" final
```

The replay passed 1/1. Forking from the first of two replies produced a
single-turn branch. Renaming it, collapsing and expanding its group,
returning to the visible source point, following its branch link and
archiving it all succeeded. The original still had two completed turns.

## Explicitly not claimed

The WebKit run used the mock transport and its seeded two-turn Codex
fixture. It does not prove native ACP forking, persistent storage across
restarts, full packaged Desktop behavior or Windows and Linux behavior.
