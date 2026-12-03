# ACP Goal UI language negotiation

Two isolated native ACP stdio sessions passed on the frozen `aster` 0.4.11 and `aster-acp` 9.3.10 pair. Each session initialized once. The terminal profile sent `_meta: {"aster/englishUi": true}` and the generic profile omitted that metadata. Both sent the same Chinese prompt, received the same Chinese loopback reply with `outputLanguage=zh-CN`, and preserved the same Chinese durable Goal description, criterion, and step label `先复核冷恢复前写入记录`. [Native wire receipt](paired-stdio.json)

| Goal state | Terminal opt-in | Generic ACP host |
| --- | --- | --- |
| Active `/goal status` | `Goal in progress.` and `Next: 先复核冷恢复前写入记录` | `目标进行中` and `下一步：先复核冷恢复前写入记录` |
| Blocked `/goal status` | `Goal not complete yet.` and `Execution records need review before work can continue.` | `目标尚未完成` and `需要核对执行记录后继续。` |
| Durable cancellation with `/goal clear` | `Goal cancelled.` and `Use /new to start a different goal or ordinary work.` | `目标已取消` and `可新建会话开始其他任务。` |

Both sessions ran the existing loopback child-timeout fixture with an unknown effect. The child write remained on disk, the later write was denied, and the resume response carried `tool_effect_unresolved`, `sameSession=true`, and `automaticRecovery=false`. An explicit status request showed the blocked reason without another provider request. Clearing the Goal changed the durable state and its returned step status to `cancelled`. The original Chinese labels remained unchanged in both status metadata and stored Goal state.

## Verification

- macOS 27.2.1 (26B131), ARM64. Shared build ID `aster-cli-pair-v1:8170ead15edd9eee1324dbdef72d73bc0fcec36a:aarch64-apple-darwin`.
- `shasum -a 256 -c SHA256SUMS` passed for both frozen binaries.
- Ran the isolated wire driver with `python3 -B /private/tmp/aster-issue-triage.s2Y5dg/0411-acp-ui-language.py /private/tmp/aster-english-0411-pair.5PNRa0eQ`. The driver imported the existing recovery replay helper and exercised public ACP commands on the frozen binaries. Both cases passed with empty driver stderr. The script was then moved to `target/issue-scratch/0411-acp-ui-language/replay.py` on the external checkout volume.
- Reopened the saved JSON and checked the negotiation metadata, identical Chinese content, typed statuses, and recovery flags against both native responses.

## Explicitly not claimed

This receipt covers the native ACP wire contract and the tested Goal states with a loopback model. TUI rendering and PTY layout, behavior from a live external model, localization of unrelated ACP errors, and packaging verification are outside this run.
