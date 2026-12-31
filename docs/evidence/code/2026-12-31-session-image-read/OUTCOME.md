# Read a registered pasted image (#459)

macOS arm64, K 0.9.3. Before this change the read regression failed with
workspace_boundary_escape even for the PNG from the active session. Only a
single read matching a user.message image reference on the current session
journal can use this path. Standard read denials still apply. The canonical
path, regular file, size, media type and SHA-256 of the returned bytes must
match. Shared workspace resolution and permissions for writes are unchanged.

- In target/issue-read-459/k, `k lock --offline`,
  `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp` and
  `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host` passed.
  Set ASTER_K_PAIR to the snapshot bin directory, ASTER_K_DESKTOP_HOST to
  the built host and PYTHONPATH to the applicable scripts/kact directory.
- In the snapshot, `python3 -m unittest -v test_k_session_commands test_k_background_recovery test_k_fresh_review test_k_shell_paths`
  passed 12/12. Readback worked after restarting ACP. The test rejected
  attempts to write, read a directory or history file, use an unregistered
  valid PNG name, change a byte without changing length, enlarge the file,
  substitute a symlink or read the image from another session.
- Local `python3 -m unittest -v test_desktop_issue_replay.DesktopReplay.test_paste_reaches_provider_and_session_image_store`
  and a follow-up DesktopReplay Check.test_reattach both passed (2/2).
  With the production renderer built at desktop 766b9e6, local
  `uv run --no-project --python 3.13 --with playwright==1.66.1 python target/issue-read-459/paste.py`
  passed 1/1. The fixture launched headless Chrome and verified the host
  executable and ACP child. A synthetic paste event provided a PNG, the
  local model used the returned relative path for read, received identical
  pixels and its answer appeared in the renderer.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-459r`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  214cd1329658991372c2692410e90c4c44e739767d0908333cbff681957546f8.

## Explicitly not claimed

No OS clipboard automation, arbitrary attachments, shell or batch read
access, uploads, write grants, packaged release or non-macOS runtime.
The formal report covers the existing models. The access checks above
were tested with real ACP requests and synthetic local content.
