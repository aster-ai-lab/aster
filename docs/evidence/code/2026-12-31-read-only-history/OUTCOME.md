# View and export a session when recovery fails (#426)

macOS arm64, K 0.9.3 on an isolated c2cf1f800 export with host and test
changes. The pre-fix host marked an invalid question continuation as
resumable. A synthetic legacy journal covers 118 turns, a question, its
answer, and tool cycle 3 after cycles 0 and 1. The control changes cycle
3 to 4. The existing ACP journal validator is used without relaxing it.

- Under k ran `k lock --offline`, `k check apps/aster-desktop/main.k --offline`,
  `k build apps/aster-desktop/main.k --offline -o ../aster-desktop-host`.
  Also checked the working checkout host. `desktop_host.smoke` passed once.
- With ASTER_K_DESKTOP_HOST and ASTER_K_PAIR set to the isolated host and
  ACP directory, `PYTHONPATH=scripts/kact python3 -m unittest -v test_k_desktop_history test_k_session_commands`
  passed 7/7. Checked actual ACP replay, normal desktop history,
  read-only status, refusal of a direct send and journal byte equality.
- Production renderer from desktop 8fb05fb (`pnpm build` in apps/web).
  `uv run --no-project --python 3.13 --with playwright==1.66.1 python target/issue-recovery-426/legacy.py`
  and the same command with damaged.py passed 2/2. Verified the host
  process and launched headless Chrome on its local endpoint. The damaged
  thread displayed a recovery warning and read-only badge. Both Markdown
  downloads contained all 118 prompts in order and 118 answers. No model
  request occurred and the journal bytes were unchanged.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-426`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  a7c2da51805fc81cad8149ba881e15da44fd88b6b5b6147cb06379b711fe5630.

## Explicitly not claimed

No customer data, historical binaries, Windows or Linux run, packaged
WebView, repair of damaged records or formal proof of arbitrary recovery.
