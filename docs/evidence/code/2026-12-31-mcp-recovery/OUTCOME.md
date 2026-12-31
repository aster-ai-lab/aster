# Recover MCP discovery and distinguish call outcomes (#449, #450)

macOS arm64, K 0.9.3. Tested only synthetic peers in temporary homes and
loopback model fixtures. Previously a failed discovery stayed empty and
unrelated call failures all suggested trust revocation.

- Regenerated the isolated lock with `k lock --offline`. After fixing the
  doctor and SDK callers of the new discovery signature, built both binaries
  with `python3 scripts/kact/tui_pair.py target/pair449`. Existing compiler
  warnings include the background observation return copy.
- With PYTHONPATH=scripts/kact and ASTER_K_PAIR pointing at target/pair449/bin,
  `python3 -m unittest -v test_k_mcp_recovery test_k_cli_agent.Agent.test_websocket_mcp_session_keeps_connection_after_async_discovery test_k_session_commands test_k_shell_paths test_k_retrieval_capacity`
  passed 18/18 in 51.683 s. An initial run lacked the new retrieval fixture
  in the isolated export. Restored it from ae94d3d4f and reran.
- Tested 10 s startup with default and explicit 30 s allowance, 1 s timeout,
  same-session /mcp retry and real tool execution, invalid field reporting,
  WebSocket connection ownership and zero process starts on untrusted and
  changed workspace declarations. A 2 s call timeout and a process exit
  produced distinct tool updates and model results. Both were followed by
  successful calls. Cancellation reported cancelled and stopped generation.
- Additional checkout fixtures `python3 -m unittest -v test_k_cli_mcp_wire`
  passed 10/10 including HTTP and doctor fallback. In k, ran
  `k test tests/<suite>.k --offline --build --timeout 120 --json` for
  connectors_test (3), sdk_workers_test (2), permissions_test (12), all passed.
- From the isolated snapshot, `python3 scripts/kact/formal.py --output target/issues-formal-449b`
  verified and replayed 306 SMT obligations and explored 257336 states across
  14 bounded TLA+ models. K source identity matched
  80c62eef8c6975f1d4e3f08ccc6ced42e668b5be627ff63b4af69ccd7bb56be3.

## Explicitly not claimed

No live connector, external agent, native UI, Windows or Linux run. Bounded models do not prove every transport or timing. Invalid trusted ACL fields also carry a redundant generic configuration suffix.
