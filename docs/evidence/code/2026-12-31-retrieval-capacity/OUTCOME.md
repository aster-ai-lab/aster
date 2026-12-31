# Recent files at the retrieval text limit (#427)

macOS arm64, K 0.9.3. Tested in an isolated source export with the
history fixes. Before the change, 128 old 512 KiB files hid a new source.
An initial fix worked after waiting for expiry but missed immediate edits
during warm-up. The final regression uses no expiry delay.

- Under k ran `k lock --offline`, `k build apps/aster-acp/main.k --offline -o ../bin/aster-acp`
  and `k test tests/retrieval_refresh_test.k --offline --build --timeout 120 --json`.
  Passed 5/5 with an existing background.k copy warning during the build.
- From the isolated snapshot with PYTHONPATH=scripts/kact and ASTER_K_PAIR
  set to its bin directory, `/usr/bin/time -l python3 -m unittest -v test_k_retrieval_capacity`
  passed 1/1. The real ACP selected z-active.k above 64 MiB and immediately
  found the modified f001.txt and newly created zz-new.k. It read two files
  for that update, then none on unchanged refresh. One file remained
  omitted and coverage was marked partial.
- Local checkout fixtures against this ACP with
  `python3 -m unittest -v test_k_cli_retrieval test_k_retrieval_capacity test_k_session_commands test_k_shell_paths`
  passed 14/14 in 32.118 s. The earlier reproduction expected zero hits
  beyond the cap. The updated case verifies both recent files, ranking,
  133 scanned files and one omission.
- `python3 target/issue-index-427b/churn.py` drove six refreshes over
  144 files in four directories plus one rotating new file. There were
  64 additional files under .work/go and .lake/packages. Each query found
  both targets. After warm-up, all five subsequent changes read two files
  each. Child peak RSS via resource.getrusage(RUSAGE_CHILDREN) was
  134299648 bytes. This was a local lexical search with embeddings disabled.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-427b`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  9e18497f71b2c1cbafb42cbb97d450cff3876cf159e4f933ab75ab2f703edc9d.

## Explicitly not claimed

No Linux cgroup, Windows, embedding-enabled peak memory, full production workload or hard RSS bound. Reuse depends on platform file identity support.
