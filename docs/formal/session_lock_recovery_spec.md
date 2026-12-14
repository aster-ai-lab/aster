# Formal Specification & Verification: Aster Session Interruption, Lock Safety, and Host-Authorized Reconciliation

## 1. Scope and First-Principles Invariants

Aster's terminal coding stack spans four coupled state machines:

1. **Core Run Admission (`AgentSession` / `RunAdmission`)**: Single-flight execution lease (`Idle`, `Active`, `Cancelling`, `RetainedUnproved`).
2. **Core Durable Effect Log & Ledger (`aster-effect` `CodingActor`, `ReceiptDebt`, `MutationLedger`)**: Append-only fact log tracking `tool.prepared`, `tool.result`, `background.output`, `subagent.settled`, `recovery.unproved`, and host-authorized `effect.reconciled`.
3. **ACP Wire & Turn Queue (`aster-acp` `TurnQueue`)**: Per-session FIFO permit queue, detached cancel hold (`CANCEL_JOIN_HOLD`), and immediate `_aster/queue/changed` acknowledgments.
4. **TUI Pane State (`aster-pager` `AgentView`)**: Local `AgentState` (`Idle`, `TurnRunning`, `Cancelling`), `pending_cancel_resend`, and `prompt_ack` watchdog.

A session exhibits a **permanent lock** when a non-corrupt reachable state $s$ has no finite sequence of operator-accessible transitions returning $s$ to an admissible idle state (`AdmissibleIdle`). Conversely, a **safety violation** occurs when a model can bypass unresolved effect debt or corrupted log integrity without explicit host authorization.

## 2. Formal State Space $S$ and Transition Relation $\Delta$

The coupled system state is modeled as the 11-tuple:

$$s = (\text{run}, \text{phase}, \text{debt}, \text{corrupt}, e_{\text{rec}}, e_{\text{debt}}, q_{\text{lock}}, q_{\text{wait}}, q_{\text{ack}}, \text{pane}, w_{\text{ack}})$$

where:
- $\text{run} \in \{\text{Idle}, \text{Active}, \text{Cancelling}, \text{RetainedUnproved}\}$
- $\text{phase} \in \{\text{Idle}, \text{ToolOrphanPrep}, \text{DoneSchemaError}\}$
- $\text{debt} \subseteq \{\text{OrphanPrep}, \text{UnknownResult}, \text{BackgroundUnsettled}, \text{RecoveryUnproved}\}$ (16 subsets)
- $\text{corrupt} \in \{\bot, \top\}$ (`debt.integrity_invalid`)
- $e_{\text{rec}}, e_{\text{debt}} \in \{0, 1, 2\}$ (symmetry-reduced causal log index epochs)
- $q_{\text{lock}}, q_{\text{wait}}, q_{\text{ack}}, w_{\text{ack}} \in \{\bot, \top\}$
- $\text{pane} \in \{\text{Idle}, \text{TurnRunning}, \text{Cancelling}\}$

Define:
- $\text{Unrecoverable}(s) \iff s.\text{corrupt} \lor (s.\text{phase} = \text{DoneSchemaError})$
- $\text{ModelCanMutate}(s) \iff (s.\text{run} = \text{Active}) \land (s.\text{debt} = \emptyset) \land \neg\text{Unrecoverable}(s)$
- $\text{AdmissibleIdle}(s) \iff (s.\text{run} = \text{Idle}) \land (s.\text{phase} = \text{Idle}) \land (s.\text{debt} = \emptyset) \land \neg s.\text{corrupt} \land \neg s.q_{\text{lock}} \land \neg s.q_{\text{wait}} \land (s.\text{pane} = \text{Idle}) \land \neg s.w_{\text{ack}}$

The transition relation $\Delta \subseteq S \times A \times S$ comprises 19 transitions spanning user prompts, model tool execution, cancel races (including child exit-0 during cancel), deadline expiry, detached ACP holds, tampered/corrupt facts, and host recovery methods (`aster/session/recover_run/v1`, `aster/session/reconcile_effects/v1`, `/reconcile`).

## 3. Verified Safety & Liveness Theorems

All theorems below are **machine-checked exhaustively** over 100% of the reachable state graph $V \subseteq S$ by `crates/code/core/src/fact_control/effect_reconciled/formal_verification.rs`:

1. **Theorem S1 (Fail-Closed Model Authority)**:
   $$\forall s \in V:\; (s.\text{debt} \neq \emptyset \lor \text{Unrecoverable}(s) \lor s.\text{run} \neq \text{Active}) \implies \neg\text{ModelCanMutate}(s)$$
2. **Theorem S2 (Integrity & Schema Fail-Closed Irreversibility)**:
   $$\forall s \in V:\; \text{Unrecoverable}(s) \implies \forall (s, a, s') \in \Delta:\; \text{Unrecoverable}(s') \land \neg\text{AdmissibleIdle}(s')$$
3. **Theorem S3 (Causal Order / No Preemption)**:
   An `effect.reconciled` fact at log index $r$ discharges obligation key $k$ iff $\text{latest\_uncertainty\_index}(k) < r$ and $\neg\text{integrity\_invalid}$. Any later uncertainty on key $k$ at index $u \ge r$ remains unresolved.
4. **Theorem S4 (Single-Flight Log Fence Exclusivity)**:
   $$\forall (s, \text{HostReconcileEffectsOnly}, s') \in \Delta:\; s.\text{run} = \text{Idle}$$
5. **Theorem S5 (Zero False-Positive Cancel-Zero-Exit Lock)**:
   $$\forall (s, \text{ModelToolCancelZeroExitRace}, s') \in \Delta:\; \{\text{OrphanPrep}, \text{UnknownResult}\} \cap s'.\text{debt} = \emptyset$$
6. **Theorem S6 (Immediate Queue Ack Safety)**:
   $$\forall s \in V:\; s.q_{\text{wait}} \implies (s.q_{\text{ack}} \land \neg s.w_{\text{ack}})$$
7. **Theorem S7 (Strict Cross-Layer Timeout Ladder Monotonicity)**:
   $$6.5\text{s} < 7.0\text{s} < 7.25\text{s} < 7.5\text{s} < 8.0\text{s} < 10.0\text{s} < 12.0\text{s} < 13.0\text{s} < 15.0\text{s} < 16.0\text{s} < 30.0\text{s}$$
   (`parallel_settlement` < `tool_cancel_settle` < `queued_outer` < `executor_post_cancel_and_deadline` < `run_cancel` < `acp_cancel_settle` < `acp_cancel_settle + abort` < `acp_cancel_join_hold` < `sidecar_close` < `tui_cancel_resend_window` < `tui_warm_prompt_ack`).
8. **Theorem L1 (Universal Deadlock Freedom / Bounded Recoverability)**:
   $$\forall s \in V:\; \neg\text{Unrecoverable}(s) \implies \exists \pi = (s \to^{\le 4} s^\star):\; \text{AdmissibleIdle}(s^\star)$$
   Verified via backward BFS over the exact reachable graph, plus a **non-vacuity check** proving that disabling host reconciliation produces reachable non-corrupt permanent-lock states.
9. **Theorem L2 (Exhaustive 32-Case Concrete Bisimulation)**:
   For all $2^4 \times 2 = 32$ concrete `FileLog` configurations over $\mathcal{P}(\{\text{OrphanPrep}, \text{UnknownResult}, \text{BackgroundUnsettled}, \text{RecoveryUnproved}\}) \times \{\bot, \top\}_{\text{integrity}}$, the real implementation (`aster_effect::inspect_coding_phase`, `fold_debt`, `append_effect_reconciled`, and `MutationLedger` replay) matches the formal model 1-to-1:
   - All 16 clean configurations reconcile cleanly, preserve all historical facts append-only, clear `fold_debt().unresolved`, clear `MutationLedger::has_unresolved_effects()`, reset `CodingPhase` to `Idle` (`!has_unresolved_preparation`), and are idempotent on re-invocation.
   - All 16 `integrity_invalid` configurations fail closed (`fact_log_integrity_invalid`) without appending or unlocking.

## 4. Machine-Checked Execution Entry Points

- Model checker, 32-case concrete bisimulation, and timeout ladder proof:
  - `cargo test --locked -p aster-core --lib fact_control::effect_reconciled::formal_verification`
- `aster-effect` `CodingActor` fold verification:
  - `cargo test --locked -p aster-effect --lib effect_reconciled`
- Live `AgentSession` E2E verification:
  - `cargo test --locked -p aster-core --lib recovery_lifecycle`
- Real `aster-acp` binary JSON-RPC stdio E2E verification:
  - `cargo test --locked -p aster-acp --test session_lock_recovery_e2e`
- TUI (`aster-pager`) E2E verification:
  - `cargo test --locked -p aster-pager --lib unresolved_effect_recovery`
  - `cargo test --locked -p aster-pager --lib run_reconcile_session`
