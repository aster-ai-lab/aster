# Completion notifications (#454)

macOS arm64, K 0.9.3. Isolated snapshots under target/issue-notify-454
with the desktop renderer at 766b9e6. The host had returned fixed settings
and the renderer treated a visible, unfocused window as focused.

- From k, `k lock --offline --locked` and
  `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host` passed.
  Used the local kasr-desktop companion from `python3 scripts/kact/desktop_host.py build`
  after the first smoke run reported a missing companion.
- With PYTHONPATH=scripts/kact and ASTER_K_PAIR pointing to target/issue-replay-451/bin,
  `python3 -c 'import desktop_host as d; d.smoke(d.ROOT / "target/issue-notify-454/aster-desktop-host")'`
  passed (1 run), including default, partial update and disable assertions.
  Local fixture `python3 -m unittest -v test_desktop_issue_replay.DesktopReplay.test_notification_modes_and_partial_updates_survive_restart`
  passed 1/1 with ASTER_K_DESKTOP_HOST set to the rebuilt binary.
- From apps/desktop/apps/web, `pnpm check:i18n && pnpm test && pnpm build`
  passed for 1468 keys in 8 languages and 254 tests in 44 files.
  Local Playwright fixture `uv run --no-project --python 3.13 --with playwright==1.66.1 python target/issue-notify-454/notification_browser.py`
  launched headless Chrome against the production renderer and K host with
  a simulated window bridge. Completion counts were 0 focused, 1 unfocused,
  0 refocused. The additional image-only case needed the separate image fix.
- From the isolated host snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-454`
  verified and replayed 306 SMT obligations and visited 257336 states across
  14 bounded TLA+ models. K source identity matched
  71387d16ca2abccc8779fc332cbad840e9a343272037b0493cb58cefdb06d433.

## Explicitly not claimed

No native macOS banner or other OS delivery check, packaged release,
or proof of UI behavior. Local integration fixtures are separate from the
checked-in smoke assertions.
