---------------------- MODULE TaskDeadlineSettlement ----------------------
(*
 * Formal specification of Aster's Parent-Task -> Child-Run -> Leaf-Bash
 * Hierarchical Deadline, Cancellation Settlement & Unattended ACP
 * Terminal-Reason Classification state machine (Issue #373).
 *
 * Models:
 *   1. Composite `task` / `parallel_task` exclusion from leaf `tool_timeout_ms`
 *      and monotonic child `max_execution_time_ms` tightening below the parent's
 *      remaining run deadline (`bashInner < childBudget < parentRemaining`).
 *   2. Explicit `bash.timeout` preservation (clamped only to child remaining
 *      budget, never truncated to leaf `tool_timeout_ms`) with outer cushion so
 *      `CaptureStop::TimedOut` settles cleanly before outer cancellation fires.
 *   3. Child cancellation settlement vs. strict fail-closed preservation under
 *      `ProcessHost` mid-flight cancellation (`observation_incomplete`).
 *   4. Unattended ACP fail-closed single-attempt termination with exact
 *      `ToolEffectUnresolved` reason + structured `ReconciliationError` (never
 *      spurious `WorkerJoinFailed` or generic `InternalError`).
 *)
EXTENDS Naturals

CONSTANTS
    ParentBudget,        \* Parent remaining execution budget (> 2), e.g., 10
    LeafToolTimeout,     \* Session tool_timeout_ms (e.g., 2)
    ExplicitBashTimeout  \* Explicit bash timeout (> LeafToolTimeout), e.g., 6

VARIABLES
    sandboxKind,         \* "Native" | "ProcessHost"
    explicitTimeout,     \* BOOLEAN: model passed explicit args.timeout to bash
    phase,               \* "Init" | "ParentDispatch" | "ChildRunning" | "ChildSettling"
                         \* | "UnattendedClassify" | "Done"
    compositeLeafCap,    \* BOOLEAN: whether leaf tool_timeout_ms wrapped composite task
    childBudget,         \* Nat: child max_execution_time_ms
    bashInnerTimeout,    \* Nat: effective inner sandbox timeout for bash
    bashOutcome,         \* "None" | "Completed" | "TimedOutSettled"
                         \* | "CancelledClean" | "CancelledUncertain"
    observationIncomplete, \* BOOLEAN
    cancellationSettled, \* BOOLEAN
    sessionLocked,       \* BOOLEAN
    workerJoinError,     \* BOOLEAN
    attempts,            \* Nat: unattended attempts executed
    terminalReason,      \* "None" | "AgentEnd" | "ToolEffectUnresolved"
                         \* | "WorkerJoinFailed" | "ExecutionFailed"
    acpErrorKind         \* "None" | "ReconciliationError" | "InternalError"

vars == <<
    sandboxKind, explicitTimeout, phase, compositeLeafCap, childBudget,
    bashInnerTimeout, bashOutcome, observationIncomplete, cancellationSettled,
    sessionLocked, workerJoinError, attempts, terminalReason, acpErrorKind
>>

Min(a, b) == IF a <= b THEN a ELSE b

\* Strict monotonic tightening matching tighten_child_execution_budget_ms & bash_remaining_cap_ms
ChildTightBudget == ParentBudget - 1
BashCap == ChildTightBudget - 1
EffectiveBashInner(expl) ==
    IF expl THEN Min(ExplicitBashTimeout, BashCap)
    ELSE Min(LeafToolTimeout, BashCap)

TypeOK ==
    /\ sandboxKind \in {"Native", "ProcessHost"}
    /\ explicitTimeout \in BOOLEAN
    /\ phase \in {"Init", "ParentDispatch", "ChildRunning", "ChildSettling",
                  "UnattendedClassify", "Done"}
    /\ compositeLeafCap \in BOOLEAN
    /\ childBudget \in 0..ParentBudget
    /\ bashInnerTimeout \in 0..ParentBudget
    /\ bashOutcome \in {"None", "Completed", "TimedOutSettled",
                        "CancelledClean", "CancelledUncertain"}
    /\ observationIncomplete \in BOOLEAN
    /\ cancellationSettled \in BOOLEAN
    /\ sessionLocked \in BOOLEAN
    /\ workerJoinError \in BOOLEAN
    /\ attempts \in 0..2
    /\ terminalReason \in {"None", "AgentEnd", "ToolEffectUnresolved",
                           "WorkerJoinFailed", "ExecutionFailed"}
    /\ acpErrorKind \in {"None", "ReconciliationError", "InternalError"}

Init ==
    /\ sandboxKind \in {"Native", "ProcessHost"}
    /\ explicitTimeout \in BOOLEAN
    /\ phase = "Init"
    /\ compositeLeafCap = FALSE
    /\ childBudget = 0
    /\ bashInnerTimeout = 0
    /\ bashOutcome = "None"
    /\ observationIncomplete = FALSE
    /\ cancellationSettled = FALSE
    /\ sessionLocked = FALSE
    /\ workerJoinError = FALSE
    /\ attempts = 0
    /\ terminalReason = "None"
    /\ acpErrorKind = "None"

\* Step 1: Parent dispatches composite `task` without leaf tool_timeout_ms,
\* tightening child max_execution_time_ms strictly below ParentBudget.
ParentDispatchTask ==
    /\ phase = "Init"
    /\ phase' = "ParentDispatch"
    /\ compositeLeafCap' = FALSE
    /\ childBudget' = ChildTightBudget
    /\ attempts' = 1
    /\ UNCHANGED <<sandboxKind, explicitTimeout, bashInnerTimeout, bashOutcome,
                   observationIncomplete, cancellationSettled, sessionLocked,
                   workerJoinError, terminalReason, acpErrorKind>>

\* Step 2: Child starts leaf `bash` with inner timeout strictly below childBudget.
ChildStartBash ==
    /\ phase = "ParentDispatch"
    /\ phase' = "ChildRunning"
    /\ bashInnerTimeout' = EffectiveBashInner(explicitTimeout)
    /\ UNCHANGED <<sandboxKind, explicitTimeout, compositeLeafCap, childBudget,
                   bashOutcome, observationIncomplete, cancellationSettled,
                   sessionLocked, workerJoinError, attempts, terminalReason,
                   acpErrorKind>>

\* Step 3a: Leaf bash finishes normally.
BashCompletes ==
    /\ phase = "ChildRunning"
    /\ phase' = "ChildSettling"
    /\ bashOutcome' = "Completed"
    /\ observationIncomplete' = FALSE
    /\ cancellationSettled' = FALSE
    /\ UNCHANGED <<sandboxKind, explicitTimeout, compositeLeafCap, childBudget,
                   bashInnerTimeout, sessionLocked, workerJoinError, attempts,
                   terminalReason, acpErrorKind>>

\* Step 3b: Leaf bash hits its OWN inner timeout (strictly before child/parent deadline).
\* Always settles cleanly via CaptureStop::TimedOut (exit_code = 124) on BOTH Native & ProcessHost.
BashTimesOutSettled ==
    /\ phase = "ChildRunning"
    /\ phase' = "ChildSettling"
    /\ bashOutcome' = "TimedOutSettled"
    /\ observationIncomplete' = FALSE
    /\ cancellationSettled' = FALSE
    /\ UNCHANGED <<sandboxKind, explicitTimeout, compositeLeafCap, childBudget,
                   bashInnerTimeout, sessionLocked, workerJoinError, attempts,
                   terminalReason, acpErrorKind>>

\* Step 3c: Caller explicitly cancels mid-flight.
\* Native (OS-contained) settles cleanly; ProcessHost (no cgroup/JobObject) fails closed.
CallerCancelsMidFlight ==
    /\ phase = "ChildRunning"
    /\ phase' = "ChildSettling"
    /\ IF sandboxKind = "Native"
       THEN /\ bashOutcome' = "CancelledClean"
            /\ observationIncomplete' = FALSE
            /\ cancellationSettled' = TRUE
       ELSE /\ bashOutcome' = "CancelledUncertain"
            /\ observationIncomplete' = TRUE
            /\ cancellationSettled' = FALSE
    /\ UNCHANGED <<sandboxKind, explicitTimeout, compositeLeafCap, childBudget,
                   bashInnerTimeout, sessionLocked, workerJoinError, attempts,
                   terminalReason, acpErrorKind>>

\* Step 3d: Rare worker panic/abort join failure while child runs.
WorkerJoinPanics ==
    /\ phase = "ChildRunning"
    /\ phase' = "UnattendedClassify"
    /\ workerJoinError' = TRUE
    /\ UNCHANGED <<sandboxKind, explicitTimeout, compositeLeafCap, childBudget,
                   bashInnerTimeout, bashOutcome, observationIncomplete,
                   cancellationSettled, sessionLocked, attempts, terminalReason,
                   acpErrorKind>>

\* Step 4: Parent TaskTool settles child effects into receipt ledger.
ParentSettleChild ==
    /\ phase = "ChildSettling"
    /\ phase' = "UnattendedClassify"
    /\ sessionLocked' = (observationIncomplete \/ (bashOutcome = "CancelledUncertain" /\ ~cancellationSettled))
    /\ UNCHANGED <<sandboxKind, explicitTimeout, compositeLeafCap, childBudget,
                   bashInnerTimeout, bashOutcome, observationIncomplete,
                   cancellationSettled, workerJoinError, attempts,
                   terminalReason, acpErrorKind>>

\* Step 5: Unattended ACP classifies terminal outcome in 1 attempt.
UnattendedFinish ==
    /\ phase = "UnattendedClassify"
    /\ phase' = "Done"
    /\ IF workerJoinError
       THEN /\ terminalReason' = "WorkerJoinFailed"
            /\ acpErrorKind' = "InternalError"
       ELSE IF sessionLocked
            THEN /\ terminalReason' = "ToolEffectUnresolved"
                 /\ acpErrorKind' = "ReconciliationError"
            ELSE /\ terminalReason' = "AgentEnd"
                 /\ acpErrorKind' = "None"
    /\ UNCHANGED <<sandboxKind, explicitTimeout, compositeLeafCap, childBudget,
                   bashInnerTimeout, bashOutcome, observationIncomplete,
                   cancellationSettled, sessionLocked, workerJoinError, attempts>>

Next ==
    \/ ParentDispatchTask
    \/ ChildStartBash
    \/ BashCompletes
    \/ BashTimesOutSettled
    \/ CallerCancelsMidFlight
    \/ WorkerJoinPanics
    \/ ParentSettleChild
    \/ UnattendedFinish
    \/ (phase = "Done" /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

\* ======================= Safety Invariants (9) =======================

\* 1. Strict monotonic deadline hierarchy once active
InvMonotonicDeadlineHierarchy ==
    (phase \in {"ChildRunning", "ChildSettling", "UnattendedClassify", "Done"}) =>
        (bashInnerTimeout < childBudget /\ childBudget < ParentBudget)

\* 2. Composite task/parallel_task never wrapped in leaf tool_timeout_ms
InvNoLeafTimeoutOnCompositeTask ==
    ~compositeLeafCap

\* 3. Explicit bash timeout honored (never truncated to LeafToolTimeout)
InvExplicitBashTimeoutHonored ==
    (phase \in {"ChildRunning", "ChildSettling", "UnattendedClassify", "Done"} /\ explicitTimeout) =>
        (bashInnerTimeout = Min(ExplicitBashTimeout, BashCap))

\* 4. Timeout-driven termination always settles cleanly without locking session
InvTimeoutAlwaysSettlesCleanly ==
    (bashOutcome = "TimedOutSettled") =>
        (~observationIncomplete /\ ~sessionLocked)

\* 5. Cleanly settled cancellation never locks the session
InvCleanCancelNeverLocksSession ==
    (bashOutcome = "CancelledClean") =>
        (cancellationSettled /\ ~observationIncomplete /\ ~sessionLocked)

\* 6. Genuine mid-flight ProcessHost cancellation always stays fail-closed
InvUncertainCancelAlwaysFailsClosed ==
    (bashOutcome = "CancelledUncertain" /\ phase \in {"UnattendedClassify", "Done"}) =>
        (observationIncomplete /\ ~cancellationSettled /\ sessionLocked)

\* 7. Unattended ToolEffectUnresolved terminates in 1 attempt with structured ReconciliationError
InvUnattendedUnresolvedFailsClosedInOneAttempt ==
    (terminalReason = "ToolEffectUnresolved") =>
        (attempts = 1 /\ sessionLocked /\ acpErrorKind = "ReconciliationError")

\* 8. WorkerJoinFailed is emitted ONLY on real worker join error
InvWorkerJoinFailedOnlyOnRealJoinError ==
    (terminalReason = "WorkerJoinFailed") => workerJoinError

\* 9. Terminal Done states always carry a concrete non-None reason
InvDoneHasConcreteReason ==
    (phase = "Done") => (terminalReason # "None")

=============================================================================
