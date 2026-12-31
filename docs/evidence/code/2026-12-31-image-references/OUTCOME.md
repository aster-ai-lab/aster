# Pasted image references (#459)

macOS arm64 with K 0.9.3, isolated snapshot target/issue-images-459.
Before this fix an image-only desktop request failed with missing content,
and the ACP regression failed to find the retained path on the next turn.

- From k, `k lock --offline`, `k check apps/aster-desktop/main.k --offline`,
  `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host`
  and `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp` succeeded.
- With PYTHONPATH=scripts/kact and ASTER_K_PAIR set to the snapshot bin directory,
  `python3 -m unittest -v test_k_shell_paths test_k_session_commands` passed
  8/8 over stdio. A synthetic PNG reached a local provider, matched disk bytes
  and was replaced by a relative path without base64 on the next request.
- With ASTER_K_DESKTOP_HOST pointing at that host, from the checkout
  `python3 -m unittest -v test_desktop_issue_replay.DesktopReplay.test_paste_reaches_provider_and_session_image_store test_desktop_issue_replay.DesktopReplay.test_notification_modes_and_partial_updates_survive_restart`
  passed 2/2 using local fixtures.
  `python3 -c 'import desktop_host as d; d.smoke(d.ROOT / "target/issue-images-459/aster-desktop-host")'`
  passed 1/1.
- With the renderer built at desktop 766b9e6 as in the notification evidence,
  `uv run --no-project --python 3.13 --with playwright==1.66.1 python target/issue-notify-454/notification_browser.py`
  launched headless Chrome with a simulated window bridge. The image-only
  notification title arrived and focus transitions produced 0, 1, 0 requests.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-459`
  verified and replayed 306 SMT obligations and explored 257336 states in
  14 bounded TLA+ models. K source identity matched
  a5f5feefd28e02eecf312c5e50624b8dd642d30a285c5d17fb68712da1e6a93e.

## Explicitly not claimed

No access grant to protected session files, automated archiving, uploads,
large attachment support beyond existing channel limits, external agent
image support, native clipboard or banner verification, or release.
The stdio regression ships with this change. Browser and extra desktop
fixtures were local. Formal results cover the existing models only.
