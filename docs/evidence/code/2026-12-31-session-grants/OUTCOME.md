# Explicit session directories for #418 and #443

On macOS arm64 with K 0.9.3 and Python 3.13, a minimal GUI environment
with YOLO denied read on a file outside the workspace but cat returned
its content. Verified the following in an archive based on 9c41ce198
with the selected directory-grant changes. From k ran `k lock --offline`
and `k check apps/aster-acp/main.k --offline`. From the archive root
ran `python3 scripts/kact/tui_pair.py target/pair` and set ASTER_K_PAIR
to the absolute target/pair/bin and PYTHONPATH to scripts/kact.
The built pair reported
`aster-cli-pair-v1:6468930b562ea3b1adcb77559ec020a56501a01a:aarch64-apple-darwin`.

- `python3 -m unittest -v test_k_shell_paths test_k_session_commands`
  passed 6/6 in 7.577s. Read and cat both denied, allowed and denied
  again for the same target with spaces and non-ASCII characters.
- `python3 -m unittest -v test_k_tui_selection.Selection -k extra_directories`
  passed 1/1 in 2.931s. The paired terminal verified its ACP child
  and exercised /add-dir and /clear-dirs without forwarding them to
  the provider.

- `python3 scripts/kact/formal.py --output target/issues-formal-418`
  verified and replayed 306 SMT obligations and explored 257336 states
  in 14 bounded TLA+ models. The report, source identity and CLI input
  matched `885cd29a79c34e0d99d61e1c8b8780f8319a7300e9625843cd46ad5285bf3b50`.
  The models do not prove path containment. The archive predates the
  independent Desktop dictation commit 57b2c8384, which did not change
  the CLI, ACP or K package sources.

## Explicitly not claimed

No OS sandbox. Checking literal path operands cannot restrict arbitrary
programs, substitutions or paths computed during execution. No desktop
picker, Windows cross-drive runtime, Linux or published build validation.
