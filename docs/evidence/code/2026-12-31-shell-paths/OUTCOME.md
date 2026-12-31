# Shell command replay for #460, #461 and #462

macOS arm64, K 0.9.3, Python 3.13. The previous ACP failed to find
a local executable from a minimal GUI PATH (exit 127). Foreground and
background shell launches now reuse the existing MCP path builder.
The hard denial for broad recursive removal includes a manual alternative.

Verified an archive of 4045a1605 with only the selected shell changes,
the pinned QuickJS source and staged embedding assets. In its k directory
ran `k lock --offline` and `k build apps/aster-acp/main.k --offline -o
../bin/aster-acp`. Both passed. From the archive root ran
`ASTER_K_PAIR="$PWD/bin" PYTHONPATH="$PWD/scripts/kact" python3 -m unittest -v test_k_shell_paths`.
All 3 passed in 5.548s. The isolated ACP executed a user-bin fixture,
found the PNG with quoted find patterns, and refused broad removal with
manual Trash guidance while leaving the fixture intact.

## Explicitly not claimed

No bypass of destructive-command policy. No change to quoted find
parsing was necessary on this base. No installed Desktop, live user
configuration, native Windows or Linux execution, or release validation.
