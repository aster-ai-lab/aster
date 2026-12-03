# Model sync error reporting

With a new profile in the signed local Desktop 0.2.5, open model service settings, add a custom OpenAI-compatible provider, enter a synthetic API key and an isolated loopback URL, and continue past the key dialog. The loopback server received `GET /v1/models` and returned HTTP 422 with a synthetic diagnostic containing the fixture credential. The app displayed `拉取模型失败。 sync_failed`. [Original dialog](326-model-catalog-before.png)

The native regression failed before the change with status 502 in place of 422. After the change it retains 422 and redacts the credential. A non-JSON 503 preserves its status and supplies a readable fallback. Both failure paths leave stored configuration unchanged, and a subsequent 200 response can sync the catalog. The renderer regressions preserve the typed upstream status and message through the native bridge. The native provider suite passed 107 with one existing ignore. The two renderer files passed 44 tests. Rust formatting, native Clippy, and scoped renderer lint and format checks completed. Whole Studio lint and the focused web type check reported diagnostics in unchanged source.

The four-file fix was pushed to Studio `main` as signed commit `71957b021a64990f928b7decb748fb335b8af21c`, verified by GitHub. The parent `just studio-land-check` passed. [Studio commit](https://github.com/aster-ai-lab/studio/commit/71957b021a64990f928b7decb748fb335b8af21c)

For the live replay, `STUDIO_RENDERER_DIST=.studio/dist/issue326-20261203 node scripts/e2e-fresh-build.mjs --build` ran `just build-studio aster` and built the matching rsbuild renderer. The running process loaded that exact renderer from the loopback preview and matched the built native executable's Mach-O UUID and code section. The window initially lacked accessibility while macOS was locked. After the session was unlocked, the same process exposed an accessible window and accepted the real provider setup actions.

The fixture again recorded `GET /v1/models 422`. The updated native dialog displayed `拉取模型失败。 HTTP 422: ASTER_326_UPSTREAM_REJECTED [redacted]`. The final accessibility tree contained the status and redacted reason and contained no raw fixture credential. [Fixed dialog](326-model-catalog-after.png) · [Native receipt](326-model-catalog-after.log)

## Explicitly not claimed

The fixed error was observed on the fresh native build with a loopback provider. A publicly delivered installer and third-party production account remain outside this verification.
