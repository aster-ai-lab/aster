# Reopen failed project messages and retry explicitly (#451)

macOS arm64. Tested an isolated export of 2348d3cb4 with the selected
desktop host changes, matching ACP, K 0.9.3 and desktop 8fb05fb.
The old host resolved the project thread against the host cwd and showed
no messages. In the same cwd, a send after restart reused m-1 and the
next restart displayed only the second prompt.

- Under k, ran `k lock --offline`, `k check apps/aster-desktop/main.k --offline`
  and `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host`.
  Formal preflight initially found a lock mismatch after staging QuickJS.
  Regenerating with the staged input matched the committed lock. The
  subsequent host build reported up to date.
- With ASTER_K_DESKTOP_HOST and ASTER_K_PAIR set to the isolated host
  and pair directory, `PYTHONPATH=scripts/kact python3 -m unittest -v test_k_desktop_history`
  passed 1/1 after failing against the previous binary. Real WebSocket,
  ACP and loopback HTTP with three 403s and one success. Resumed in
  another process and checked all five prompts after another restart.
  Removing only the temporary desktop snapshot and restarting again
  confirmed error-to-turn association from the journal.
- `desktop_host.smoke` passed once. Local checkout fixtures
  `python3 -m unittest -v test_desktop_issue_replay.DesktopReplay.test_failed_prompt_reopens_with_error test_desktop_issue_replay.DesktopReplay.test_repeated_prompts_stay_separate test_desktop_issue_replay.DesktopReplay.test_yolo_inline_review_is_one_time test_desktop_issue_replay.DesktopReplay.test_paste_reaches_provider_and_session_image_store test_k_session_commands` passed 9/9.
- `just desktop-shared-check` verified 95 sources and both client identities.
  From the isolated apps/desktop/apps/web, `pnpm check:i18n && pnpm test && pnpm build`
  passed 1469 keys in eight locales, 254 tests and typecheck/build.
  pnpm rejected automatic dependency refresh on minimum release age for
  two lockfile entries. Scripts ran using existing installed dependencies.
- `uv run --no-project --python 3.13 --with playwright==1.66.1 python target/issue-history-451/retry.py`
  and the same command with recall.py passed 2/2 using the production
  renderer, verified host executable, headless Chrome and a local model.
  Tested 320 and 1440 px, draft protection, explicit resend of only the
  second failed message, and one Up/Enter after three equal messages.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-451b`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  d88882ba0fde27c7cdc24e2c561bbace2e80ba64b6e21e805f27f41c7784cfb7.

## Explicitly not claimed

No Windows or Linux run, packaged WebView, private account, clean package
install, corrupt journal recovery or general proof of renderer behavior.
