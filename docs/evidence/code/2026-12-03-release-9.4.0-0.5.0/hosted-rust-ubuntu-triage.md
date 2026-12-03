# Hosted Ubuntu Rust CI baseline

The general `Rust` workflow on `de402d9e518b9c3fa9643439915b510d072a576c` failed the step `Core long-task ownership and consent contracts` at 03:25:39 UTC on December 3, 2026. The command ran with four test threads and returned exit 101 with **521 passed and six failed**. [Hosted job 47018501762 / 143953977119](https://github.com/aster-ai-lab/aster/actions/runs/47018501762/job/143953977119)

| Test | Assertion observed |
| --- | --- |
| `an_earlier_unclosed_slice_holds_completion_until_reconcile` | `agent_api/goal_facade/tests/execution/completion.rs:170` expected no goal completion after truncating the earlier slice after step acceptance. The stored events include `aster.goal.completed`. |
| `a_stopped_owner_at_each_barrier_reconciles_without_replay_or_new_usage` | `agent_api/goal_facade/tests/execution/settlement.rs:272` expected the unknown barrier cases to include `tool.prepared`. The collected list was empty. |
| `goal_tick_preview_reads_original_debt_without_starting_recovery` | `agent_api/goal_facade/tests/execution/tick.rs:436` returned `BudgetExhausted` where `Reconcile` was expected. |
| `fact_log_model_stream_timeout_stops_at_the_provider_deadline` | `fact_control_tests.rs:1496` reports `provider deadline did not stop the model call: Elapsed(())`. |
| `fact_log_stream_silence_after_a_delta_still_times_out` | `fact_control_tests.rs:1622` reports `silence after a delta must stop the model call: Elapsed(())`. |
| `fact_log_silent_non_streaming_fallback_still_times_out` | `fact_control_tests.rs:1662` reports `a silent non-streaming read must stop the model call: Elapsed(())`. |

The last three fixtures configure an 80 ms provider timeout and hit their enclosing three-second timeout. All six test names, assertion locations and failure values match earlier hosted Ubuntu runs whose same step also finished 521 passed and six failed. Earlier local macOS whole-Core evidence independently captures the six assertions and records all six in the released-source baseline. [Published CLI 0.4.8 source `9e43766`](https://github.com/aster-ai-lab/aster/actions/runs/46917642609/job/143589979341) · [Published CLI 0.4.10 source `ea450c9`](https://github.com/aster-ai-lab/aster/actions/runs/46952933824/job/143719071415) · [Interim `53653e0`](https://github.com/aster-ai-lab/aster/actions/runs/47005214407/job/143908376844) · [Local baseline comparison](../2026-12-03-core-tui-open-issues/core-full-diff.json)

The Core and ACP release workflow checks a successful exact-SHA branch `Qualify aster` run. On `de402d9e`, its Ubuntu job passed a separate matrix. The CLI tag validates exact-SHA branch `Qualify aster-cli` separately, and the `de402d9e` tag's pre-merge qualification job passed. These successes coexist with the red general Rust job. [Core/ACP Ubuntu qualification](https://github.com/aster-ai-lab/aster/actions/runs/47018501631/job/143954092697) · [CLI tag gate](https://github.com/aster-ai-lab/aster/actions/runs/47019370561/job/143957043444)

## Final CLI source

The general Rust Ubuntu job at `522ae9c01f7f3e16bc73c6d33e856466d807d641` finished the same step at 05:25:04 UTC with **520 passed and seven failed**. The six earlier tests repeated at the same source locations with identical failure values. The Core tree, Cargo lockfile, general Rust workflow and release qualification workflows are unchanged from `de402d9e`. [Hosted job 47032705710 / 144001218376](https://github.com/aster-ai-lab/aster/actions/runs/47032705710/job/144001218376)

The additional failure was `a_larger_existing_duplicate_allowance_permits_bounded_repeated_states`. At `agent_api/goal_facade/tests/execution/refusal/mutation.rs:256:16`, the test unwraps `Elapsed(())` from a five-second bound around the scripted 12-update run with duplicate allowance 8. It passed on the `de402d9e` general Ubuntu job and in the later local whole-Core log. The same timeout and assertion were already recorded on December 2 in separate native macOS runs. The test file is byte-identical between `9e43766` and `522ae9c`. These results establish a repeated timeout with different pass/fail outcomes across runs. [Historical native timeout comparison](core-duplicate-timeout-excerpts.log) · [Later local whole-Core pass](../2026-12-03-core-tui-open-issues/core-final-full.log#L817)

The matching CLI branch qualification completed successfully on both `main` and the feature branch. The separate exact-SHA feature Core/ACP qualification also passed on Ubuntu, macOS and Windows. [Main CLI qualification](https://github.com/aster-ai-lab/aster/actions/runs/47034374697) · [Feature CLI qualification](https://github.com/aster-ai-lab/aster/actions/runs/47032705721) · [Feature Core/ACP qualification](https://github.com/aster-ai-lab/aster/actions/runs/47032705820)

## Explicitly not claimed

This compares the same hosted test assertions and recorded release gates. The causes of the original six failures were outside this read-only check.
