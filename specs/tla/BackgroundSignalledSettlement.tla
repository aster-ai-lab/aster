---- MODULE BackgroundSignalledSettlement ----
EXTENDS Naturals

(*
 * Models Issue #402: Signal-killed background processes settle distinctly as
 * `signalled` (without claiming `completed` and without causing a global
 * `tool_effect_unresolved` lockout) when sandbox execution returned cleanly
 * with complete output capture and workspace observation, while genuine
 * sandbox loss, corrupt exit sentinels, or incomplete observation still fail closed.
 *)

VARIABLES
    phase,           \* "Running" | "Settled"
    outcome,         \* "None" | "Completed" | "Signalled" | "CorruptNegative" | "SandboxLost"
    obsComplete,     \* BOOLEAN
    captureComplete, \* BOOLEAN
    disposition,     \* "none" | "completed" | "signalled" | "failed" | "unknown"
    settled,         \* BOOLEAN
    globalLocked     \* BOOLEAN

vars == <<phase, outcome, obsComplete, captureComplete, disposition, settled, globalLocked>>

TypeOK ==
    /\ phase \in {"Running", "Settled"}
    /\ outcome \in {"None", "Completed", "Signalled", "CorruptNegative", "SandboxLost"}
    /\ obsComplete \in BOOLEAN
    /\ captureComplete \in BOOLEAN
    /\ disposition \in {"none", "completed", "signalled", "failed", "unknown"}
    /\ settled \in BOOLEAN
    /\ globalLocked \in BOOLEAN

Init ==
    /\ phase = "Running"
    /\ outcome = "None"
    /\ obsComplete \in BOOLEAN
    /\ captureComplete \in BOOLEAN
    /\ disposition = "none"
    /\ settled = FALSE
    /\ globalLocked = FALSE

Finish(out) ==
    /\ phase = "Running"
    /\ out \in {"Completed", "Signalled", "CorruptNegative", "SandboxLost"}
    /\ phase' = "Settled"
    /\ outcome' = out
    /\ IF out = "SandboxLost"
       THEN /\ disposition' = "failed"
            /\ settled' = FALSE
            /\ globalLocked' = TRUE
       ELSE IF ~obsComplete \/ ~captureComplete \/ out = "CorruptNegative"
            THEN /\ disposition' = "unknown"
                 /\ settled' = FALSE
                 /\ globalLocked' = TRUE
            ELSE IF out = "Signalled"
                 THEN /\ disposition' = "signalled"
                      /\ settled' = TRUE
                      /\ globalLocked' = FALSE
                 ELSE /\ disposition' = "completed"
                      /\ settled' = TRUE
                      /\ globalLocked' = FALSE
    /\ UNCHANGED <<obsComplete, captureComplete>>

Stutter ==
    /\ phase = "Settled"
    /\ UNCHANGED vars

Next ==
    \/ \E out \in {"Completed", "Signalled", "CorruptNegative", "SandboxLost"}: Finish(out)
    \/ Stutter

Spec == Init /\ [][Next]_vars

\* Safety invariants
SignalledNeverClaimsCompleted ==
    (phase = "Settled" /\ outcome = "Signalled") => (disposition # "completed")

HealthySignalledNeverGlobalLocks ==
    (phase = "Settled" /\ outcome = "Signalled" /\ obsComplete /\ captureComplete)
        => (disposition = "signalled" /\ settled /\ ~globalLocked)

SandboxLossOrMissingEvidenceAlwaysFailsClosed ==
    (phase = "Settled" /\ (outcome \in {"CorruptNegative", "SandboxLost"} \/ ~obsComplete \/ ~captureComplete))
        => (disposition \in {"failed", "unknown"} /\ ~settled /\ globalLocked)

====
