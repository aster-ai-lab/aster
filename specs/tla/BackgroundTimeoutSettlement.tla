---------------------- MODULE BackgroundTimeoutSettlement ----------------------
EXTENDS Naturals, FiniteSets

(*
 * Formal state-machine specification for Aster Core background task timeout
 * settlement, deadline extension, and fail-closed obligation accounting (#374).
 *
 * Models:
 *   - Sandboxed background tasks with explicit BackendDropContract opt-in
 *   - Configurable initial deadline & live `extend` bounded by MaxDeadline
 *   - Terminal triggers: Completed, Cancelled, OuterTimeout (drop contract),
 *     InnerSandboxTimeout (sandbox returned timed_out=TRUE without outer drop),
 *     AdmissionRefused, Failed
 *   - Post-exit workspace observation (Complete / Incomplete)
 *   - Output fact retention (Retained / Lost)
 *   - Exact debt accounting for `background-evidence:<id>` and `workspace-child:<id>`
 *)

CONSTANTS
    DefaultDeadline,    \* e.g. 1 (represents 1h)
    MaxDeadline         \* e.g. 3 (represents 8h ceiling)

VARIABLES
    phase,              \* "idle", "running", "terminating", "observed", "settled"
    deadline,           \* 1..MaxDeadline
    trigger,            \* "none", "completed", "cancelled", "outer_timeout",
                        \* "inner_timeout", "admission_refused", "failed"
    obsIncomplete,      \* BOOLEAN
    outputRetained,     \* BOOLEAN
    disposition,        \* "none", "completed", "cancelled", "timed_out", "failed", "unknown"
    basis,              \* "none", "execution_returned", "backend_drop_contract",
                        \* "admission_refused", "unproven"
    processSettled,     \* BOOLEAN
    outputComplete,     \* BOOLEAN
    hasExitCode,        \* BOOLEAN
    debtOpen            \* BOOLEAN (whether background-evidence / workspace-child remains open)

vars == <<phase, deadline, trigger, obsIncomplete, outputRetained,
          disposition, basis, processSettled, outputComplete, hasExitCode, debtOpen>>

TypeInvariant ==
    /\ phase \in {"idle", "running", "terminating", "observed", "settled"}
    /\ deadline \in 1..MaxDeadline
    /\ trigger \in {"none", "completed", "cancelled", "outer_timeout",
                    "inner_timeout", "admission_refused", "failed"}
    /\ obsIncomplete \in BOOLEAN
    /\ outputRetained \in BOOLEAN
    /\ disposition \in {"none", "completed", "cancelled", "timed_out", "failed", "unknown"}
    /\ basis \in {"none", "execution_returned", "backend_drop_contract",
                  "admission_refused", "unproven"}
    /\ processSettled \in BOOLEAN
    /\ outputComplete \in BOOLEAN
    /\ hasExitCode \in BOOLEAN
    /\ debtOpen \in BOOLEAN

Init ==
    /\ phase = "idle"
    /\ deadline = DefaultDeadline
    /\ trigger = "none"
    /\ obsIncomplete = FALSE
    /\ outputRetained = TRUE
    /\ disposition = "none"
    /\ basis = "none"
    /\ processSettled = FALSE
    /\ outputComplete = FALSE
    /\ hasExitCode = FALSE
    /\ debtOpen = FALSE

Start(initial) ==
    /\ phase = "idle"
    /\ initial \in 1..MaxDeadline
    /\ phase' = "running"
    /\ deadline' = initial
    /\ trigger' = "none"
    /\ obsIncomplete' = FALSE
    /\ outputRetained' = TRUE
    /\ disposition' = "none"
    /\ basis' = "none"
    /\ processSettled' = FALSE
    /\ outputComplete' = FALSE
    /\ hasExitCode' = FALSE
    /\ debtOpen' = TRUE

Extend(delta) ==
    /\ phase = "running"
    /\ delta \in 1..MaxDeadline
    /\ deadline' = IF deadline + delta <= MaxDeadline THEN deadline + delta ELSE MaxDeadline
    /\ UNCHANGED <<phase, trigger, obsIncomplete, outputRetained,
                   disposition, basis, processSettled, outputComplete, hasExitCode, debtOpen>>

TriggerTerminal(t) ==
    /\ phase = "running"
    /\ t \in {"completed", "cancelled", "outer_timeout", "inner_timeout",
              "admission_refused", "failed"}
    /\ phase' = "terminating"
    /\ trigger' = t
    /\ UNCHANGED <<deadline, obsIncomplete, outputRetained,
                   disposition, basis, processSettled, outputComplete, hasExitCode, debtOpen>>

ObserveWorkspace(incomplete) ==
    /\ phase = "terminating"
    /\ incomplete \in BOOLEAN
    /\ phase' = "observed"
    /\ obsIncomplete' = incomplete
    /\ UNCHANGED <<deadline, trigger, outputRetained,
                   disposition, basis, processSettled, outputComplete, hasExitCode, debtOpen>>

FinishAndFold(retained) ==
    /\ phase = "observed"
    /\ retained \in BOOLEAN
    /\ LET rawDisp ==
               IF ~retained THEN "unknown"
               ELSE IF trigger = "completed" THEN "completed"
               ELSE IF trigger = "cancelled" THEN
                    IF obsIncomplete THEN "unknown" ELSE "cancelled"
               ELSE IF trigger = "outer_timeout" THEN
                    IF obsIncomplete THEN "unknown" ELSE "timed_out"
               ELSE IF trigger = "inner_timeout" THEN "timed_out"
               ELSE IF trigger = "admission_refused" THEN "failed"
               ELSE "failed"
           rawBasis ==
               IF ~retained THEN "unproven"
               ELSE IF trigger = "admission_refused" /\ ~obsIncomplete THEN "admission_refused"
               ELSE IF rawDisp = "completed" THEN "execution_returned"
               ELSE IF rawDisp = "cancelled" THEN "backend_drop_contract"
               ELSE IF rawDisp = "timed_out" /\ trigger = "outer_timeout" /\ ~obsIncomplete THEN "backend_drop_contract"
               ELSE "unproven"
           settled == (rawBasis # "unproven") /\ retained
           outComp == (trigger \in {"completed", "inner_timeout"})
           exitOk  == (trigger \in {"completed", "inner_timeout"})
           terminalSettled ==
               /\ settled
               /\ retained
               /\ ( (rawDisp = "completed" /\ rawBasis = "execution_returned" /\ outComp /\ exitOk)
                 \/ (rawDisp = "cancelled" /\ rawBasis = "backend_drop_contract" /\ ~outComp /\ ~exitOk)
                 \/ (rawDisp = "timed_out" /\ rawBasis = "backend_drop_contract" /\ ~obsIncomplete /\ ~outComp /\ ~exitOk)
                 \/ (rawDisp = "failed" /\ rawBasis = "admission_refused" /\ ~outComp /\ ~exitOk) )
       IN
           /\ phase' = "settled"
           /\ outputRetained' = retained
           /\ disposition' = rawDisp
           /\ basis' = rawBasis
           /\ processSettled' = settled
           /\ outputComplete' = outComp
           /\ hasExitCode' = exitOk
           /\ debtOpen' = ~terminalSettled
           /\ UNCHANGED <<deadline, trigger, obsIncomplete>>

RestartSameName ==
    /\ phase = "settled"
    /\ ~debtOpen
    /\ phase' = "idle"
    /\ trigger' = "none"
    /\ obsIncomplete' = FALSE
    /\ outputRetained' = TRUE
    /\ disposition' = "none"
    /\ basis' = "none"
    /\ processSettled' = FALSE
    /\ outputComplete' = FALSE
    /\ hasExitCode' = FALSE
    /\ debtOpen' = FALSE
    /\ UNCHANGED <<deadline>>

Next ==
    \/ \E d \in 1..MaxDeadline : Start(d)
    \/ \E d \in 1..MaxDeadline : Extend(d)
    \/ \E t \in {"completed", "cancelled", "outer_timeout", "inner_timeout",
                 "admission_refused", "failed"} : TriggerTerminal(t)
    \/ \E inc \in BOOLEAN : ObserveWorkspace(inc)
    \/ \E ret \in BOOLEAN : FinishAndFold(ret)
    \/ RestartSameName
    \* Waiting for external review cannot authorize another start.
    \/ (phase = "settled" /\ debtOpen /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

\* Safety invariants
DeadlineBounded == deadline <= MaxDeadline

IncompleteObservationFailsClosed ==
    (phase = "settled" /\ obsIncomplete /\ trigger # "completed") => (~processSettled /\ debtOpen)

LostOutputFactsFailClosed ==
    (phase = "settled" /\ ~outputRetained) =>
        (disposition = "unknown" /\ basis = "unproven" /\ ~processSettled /\ debtOpen)

InnerSandboxTimeoutFailsClosed ==
    (phase = "settled" /\ trigger = "inner_timeout") =>
        (basis = "unproven" /\ ~processSettled /\ debtOpen)

CleanOuterTimeoutSettlesWithoutDebt ==
    (phase = "settled" /\ trigger = "outer_timeout" /\ ~obsIncomplete /\ outputRetained) =>
        (disposition = "timed_out"
         /\ basis = "backend_drop_contract"
         /\ processSettled
         /\ ~outputComplete
         /\ ~hasExitCode
         /\ ~debtOpen)

================================================================================
