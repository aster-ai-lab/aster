------------------------ MODULE AcpStdioToolSettlement ------------------------
EXTENDS Naturals

(*
 * Formal state-machine specification for ACP stdio disconnect settlement and
 * fail-closed recovery of `never_replay` tools (#375).
 *
 * Models:
 *   - Durable `tool.prepared` fact committed before executing a `never_replay` tool
 *   - Two disconnect classes:
 *       (1) Graceful stdio EOF: `session_close` signals active run immediately
 *           (Step 1b) and `STDIO_CLOSE_TIMEOUT` strictly dominates the cancel
 *           settlement ladder -> appends durable `Cancelled` `tool.result`
 *           with zero unresolved obligations.
 *       (2) Hard crash (SIGKILL): process dies before `tool.result` commits ->
 *           orphan `tool.prepared` remains in durable log.
 *   - Reconnect via `session/load`:
 *       - Surfaces `interruptedTurnUnresolvedTool` and exact `obligationIds`
 *       - Never replays the `never_replay` tool (`execCount <= 1`)
 *   - Subsequent `session/prompt` vs explicit host `_aster/session/reconcile_effects/v1`
 *)

CONSTANTS
    CancelSettleBudget,     \* e.g. 2 (steps needed to cancel & append tool.result)
    StdioCloseTimeout       \* e.g. 4 (strictly > CancelSettleBudget)

VARIABLES
    procState,              \* "running", "closing", "dead"
    toolPhase,              \* "none", "prepared", "executing", "result_cancelled", "result_ok"
    execCount,              \* 0..2 (must never exceed 1 for never_replay)
    closeElapsed,           \* 0..StdioCloseTimeout
    reconciled,             \* BOOLEAN (immutable effect.reconciled appended)
    loadedUnresolvedFlag,   \* BOOLEAN (last session/load _meta.interruptedTurnUnresolvedTool)
    loadedObligationsCount, \* 0..1 (last session/load _meta.unresolvedObligationIds count)
    lastPromptOutcome       \* "none", "ok", "tool_effect_unresolved"

vars == <<procState, toolPhase, execCount, closeElapsed, reconciled,
          loadedUnresolvedFlag, loadedObligationsCount, lastPromptOutcome>>

HasOpenObligation ==
    (toolPhase \in {"prepared", "executing"}) /\ ~reconciled

TypeInvariant ==
    /\ procState \in {"running", "closing", "dead"}
    /\ toolPhase \in {"none", "prepared", "executing", "result_cancelled", "result_ok"}
    /\ execCount \in 0..2
    /\ closeElapsed \in 0..StdioCloseTimeout
    /\ reconciled \in BOOLEAN
    /\ loadedUnresolvedFlag \in BOOLEAN
    /\ loadedObligationsCount \in 0..1
    /\ lastPromptOutcome \in {"none", "ok", "tool_effect_unresolved"}

Init ==
    /\ procState = "running"
    /\ toolPhase = "none"
    /\ execCount = 0
    /\ closeElapsed = 0
    /\ reconciled = FALSE
    /\ loadedUnresolvedFlag = FALSE
    /\ loadedObligationsCount = 0
    /\ lastPromptOutcome = "none"

PrepareNeverReplay ==
    /\ procState = "running"
    /\ toolPhase = "none"
    /\ toolPhase' = "prepared"
    /\ UNCHANGED <<procState, execCount, closeElapsed, reconciled,
                   loadedUnresolvedFlag, loadedObligationsCount, lastPromptOutcome>>

BeginExecuteNeverReplay ==
    /\ procState = "running"
    /\ toolPhase = "prepared"
    /\ execCount = 0
    /\ toolPhase' = "executing"
    /\ execCount' = execCount + 1
    /\ UNCHANGED <<procState, closeElapsed, reconciled,
                   loadedUnresolvedFlag, loadedObligationsCount, lastPromptOutcome>>

CompleteNormally ==
    /\ procState = "running"
    /\ toolPhase = "executing"
    /\ toolPhase' = "result_ok"
    /\ UNCHANGED <<procState, execCount, closeElapsed, reconciled,
                   loadedUnresolvedFlag, loadedObligationsCount, lastPromptOutcome>>

GracefulStdioEof ==
    /\ procState = "running"
    /\ toolPhase = "executing"
    /\ procState' = "closing"
    /\ closeElapsed' = 0
    /\ UNCHANGED <<toolPhase, execCount, reconciled,
                   loadedUnresolvedFlag, loadedObligationsCount, lastPromptOutcome>>

CloseTick ==
    /\ procState = "closing"
    /\ closeElapsed < StdioCloseTimeout
    /\ IF closeElapsed + 1 >= CancelSettleBudget THEN
           /\ toolPhase' = "result_cancelled"
           /\ procState' = "dead"
           /\ closeElapsed' = closeElapsed + 1
       ELSE
           /\ closeElapsed' = closeElapsed + 1
           /\ UNCHANGED <<procState, toolPhase>>
    /\ UNCHANGED <<execCount, reconciled, loadedUnresolvedFlag, loadedObligationsCount, lastPromptOutcome>>

HardCrashSigkill ==
    /\ procState \in {"running", "closing"}
    /\ toolPhase \in {"prepared", "executing"}
    /\ procState' = "dead"
    /\ UNCHANGED <<toolPhase, execCount, closeElapsed, reconciled,
                   loadedUnresolvedFlag, loadedObligationsCount, lastPromptOutcome>>

ReconnectLoadSession ==
    /\ procState = "dead"
    /\ procState' = "running"
    /\ loadedUnresolvedFlag' = HasOpenObligation
    /\ loadedObligationsCount' = IF HasOpenObligation THEN 1 ELSE 0
    /\ UNCHANGED <<toolPhase, execCount, closeElapsed, reconciled, lastPromptOutcome>>

SendPromptAfterReconnect ==
    /\ procState = "running"
    /\ toolPhase \in {"prepared", "executing", "result_cancelled", "result_ok"}
    /\ IF HasOpenObligation THEN
           lastPromptOutcome' = "tool_effect_unresolved"
       ELSE
           lastPromptOutcome' = "ok"
    /\ UNCHANGED <<procState, toolPhase, execCount, closeElapsed, reconciled,
                   loadedUnresolvedFlag, loadedObligationsCount>>

HostReconcileEffects ==
    /\ procState = "running"
    /\ HasOpenObligation
    /\ reconciled' = TRUE
    /\ UNCHANGED <<procState, toolPhase, execCount, closeElapsed,
                   loadedUnresolvedFlag, loadedObligationsCount, lastPromptOutcome>>

Next ==
    \/ PrepareNeverReplay
    \/ BeginExecuteNeverReplay
    \/ CompleteNormally
    \/ GracefulStdioEof
    \/ CloseTick
    \/ HardCrashSigkill
    \/ ReconnectLoadSession
    \/ SendPromptAfterReconnect
    \/ HostReconcileEffects

Spec == Init /\ [][Next]_vars

\* Safety invariants
BudgetMonotonic == StdioCloseTimeout > CancelSettleBudget

NeverReplayed == execCount <= 1

OpenObligationRefusesPrompt ==
    HasOpenObligation => (lastPromptOutcome # "ok")

LoadSurfacesExactObligations ==
    loadedUnresolvedFlag <=> (loadedObligationsCount = 1)

CleanCloseLeavesNoObligation ==
    (toolPhase = "result_cancelled") => ~HasOpenObligation

================================================================================
