# Intermediate tool failures (#417)

macOS arm64. The original long-thread group rendered the failure count with
`text-destructive-foreground`. Both renderers now retain a count and an
accessible failure icon with secondary emphasis. Final errors and permission
decisions keep their existing styles.

- `pnpm --dir apps/web build` in each desktop checkout passed (2 builds).
- Serve each checkout's apps/web with `pnpm exec vite --mode mock --host 127.0.0.1 --port 55171 --strictPort` (55172 for the second).
- `python3 -B docs/evidence/desktop/2026-12-24-417/check.py 55171 55172`
  passed 4/4 Chromium cases (1280 light, 660 dark on each). Checked collapsed
  and expanded summaries, exit 101, keyboard disclosure of E0277 and collapse.
- `just desktop-shared-check` verified 74 sources and both identities.
  `python3 -B tests/desktop_shared.py` passed 4/4.

## Explicitly not claimed

Native WebView, terminal styling, live model calls and published binaries.
