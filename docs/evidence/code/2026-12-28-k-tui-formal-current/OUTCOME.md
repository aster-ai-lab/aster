# Current K/KTUI formal audit

This record covers a fresh pair built from the current checkout and the
pinned stable and release-candidate K compilers. It does not qualify a release.

## Verification

- `scripts/kact/tui_pair.py target/tui-current-pair-1` built the current K
  CLI and ACP pair. Build ID `aster-cli-pair-v1:a829537eb24203f5d34d11d1cf826a6cad9c1994:aarch64-apple-darwin`.
- `scripts/kact/tui_formal.py`, with OpenJDK 17 explicitly selected, produced
  `target/tui-formal-current-7/report.json` with `passed: true`.
- Stable and RC backend lanes each verified 302 obligations and 257,336
  distinct TLA+ states across 14 models.
- Stable and RC TUI lanes each verified 54 obligations with independent Z3
  replay and 10 negative controls. There were zero unknowns, counterexamples,
  failures or solver disagreements.
- The bounded TUI state probe covered 271,453 K prefixes, 19,608 Rust editor
  prefixes and 19,608 agent-routing prefixes with zero mismatches. It included
  11 bounded models and 51,432 distinct states.
- The state model separately covered frame drain, stream termination, reader
  bounds, retry behavior, memory ordering and the side-channel model.
- The Rust TextArea comparison used the actual pinned
  `tui_913_real_llm` Cargo test artifact, not a generic binary.

## Explicitly not claimed

This is a formal and bounded replay audit. It does not prove the complete
application, native Windows or Linux runtime behavior, live-provider behavior,
installer signing, or release eligibility. The report deliberately retains
`release_eligible: false`.
