--------------------------- MODULE HostGateBudget ---------------------------
EXTENDS Integers, FiniteSets

\* Bounded model of unattended host_admission_step (#392):
\* Every run terminates within bounded distinct gate binds, idle retries,
\* unproven stops (+ 1 fresh review), and non-terminal retries;
\* repeating an already-bound digest fails closed before spending any retry.

CONSTANTS
    Digests,
    MaxGateBinds,
    MaxIdleAttempts,
    MaxUnprovenStops

VARIABLES
    boundDigests,
    idleUsed,
    nonTerminalUsed,
    unprovenStops,
    freshReviewUsed,
    phase,
    lastStep

vars == <<boundDigests, idleUsed, nonTerminalUsed, unprovenStops, freshReviewUsed, phase, lastStep>>

Phases == {"Running", "Finished", "FailedClosed"}
Steps == {
    "Init",
    "BindNewDigest",
    "SameDigestStillOpen",
    "GateBindBudgetExhausted",
    "NudgeIdleAfterBind",
    "NudgeBeforeAnyGate",
    "NudgeUnprovenStop",
    "FreshContextReview",
    "RetryNonTerminal",
    "Finish",
    "NonTerminalExhausted"
}

Init ==
    /\ boundDigests = {}
    /\ idleUsed = 0
    /\ nonTerminalUsed = 0
    /\ unprovenStops = 0
    /\ freshReviewUsed = FALSE
    /\ phase = "Running"
    /\ lastStep = "Init"

GateDigestStep(d) ==
    /\ phase = "Running"
    /\ IF d \in boundDigests THEN
           /\ phase' = "FailedClosed"
           /\ lastStep' = "SameDigestStillOpen"
           /\ UNCHANGED <<boundDigests, idleUsed, nonTerminalUsed, unprovenStops, freshReviewUsed>>
       ELSE IF Cardinality(boundDigests) >= MaxGateBinds THEN
           /\ boundDigests' = boundDigests \cup {d}
           /\ phase' = "FailedClosed"
           /\ lastStep' = "GateBindBudgetExhausted"
           /\ UNCHANGED <<idleUsed, nonTerminalUsed, unprovenStops, freshReviewUsed>>
       ELSE
           /\ boundDigests' = boundDigests \cup {d}
           /\ phase' = "Running"
           /\ lastStep' = "BindNewDigest"
           /\ UNCHANGED <<idleUsed, nonTerminalUsed, unprovenStops, freshReviewUsed>>

IdleAfterBindStep ==
    /\ phase = "Running"
    /\ boundDigests # {}
    /\ IF idleUsed + 1 < MaxIdleAttempts THEN
           /\ idleUsed' = idleUsed + 1
           /\ lastStep' = "NudgeIdleAfterBind"
           /\ UNCHANGED <<boundDigests, nonTerminalUsed, unprovenStops, freshReviewUsed, phase>>
       ELSE
           /\ phase' = "Finished"
           /\ lastStep' = "Finish"
           /\ UNCHANGED <<boundDigests, idleUsed, nonTerminalUsed, unprovenStops, freshReviewUsed>>

BeforeAnyGateStep ==
    /\ phase = "Running"
    /\ boundDigests = {}
    /\ IF idleUsed + 1 < MaxIdleAttempts THEN
           /\ idleUsed' = idleUsed + 1
           /\ lastStep' = "NudgeBeforeAnyGate"
           /\ UNCHANGED <<boundDigests, nonTerminalUsed, unprovenStops, freshReviewUsed, phase>>
       ELSE
           /\ phase' = "Finished"
           /\ lastStep' = "Finish"
           /\ UNCHANGED <<boundDigests, idleUsed, nonTerminalUsed, unprovenStops, freshReviewUsed>>

UnprovenStopStep ==
    /\ phase = "Running"
    /\ boundDigests # {}
    /\ IF unprovenStops < MaxUnprovenStops THEN
           /\ unprovenStops' = unprovenStops + 1
           /\ lastStep' = "NudgeUnprovenStop"
           /\ UNCHANGED <<boundDigests, idleUsed, nonTerminalUsed, freshReviewUsed, phase>>
       ELSE IF ~freshReviewUsed THEN
           /\ freshReviewUsed' = TRUE
           /\ unprovenStops' = 0
           /\ lastStep' = "FreshContextReview"
           /\ UNCHANGED <<boundDigests, idleUsed, nonTerminalUsed, phase>>
       ELSE
           /\ phase' = "Finished"
           /\ lastStep' = "Finish"
           /\ UNCHANGED <<boundDigests, idleUsed, nonTerminalUsed, unprovenStops, freshReviewUsed>>

NonTerminalStep ==
    /\ phase = "Running"
    /\ IF nonTerminalUsed + 1 < MaxIdleAttempts THEN
           /\ nonTerminalUsed' = nonTerminalUsed + 1
           /\ lastStep' = "RetryNonTerminal"
           /\ UNCHANGED <<boundDigests, idleUsed, unprovenStops, freshReviewUsed, phase>>
       ELSE
           /\ phase' = "FailedClosed"
           /\ lastStep' = "NonTerminalExhausted"
           /\ UNCHANGED <<boundDigests, idleUsed, nonTerminalUsed, unprovenStops, freshReviewUsed>>

TerminalStutter ==
    /\ phase \in {"Finished", "FailedClosed"}
    /\ UNCHANGED vars

Next ==
    \/ (\E d \in Digests : GateDigestStep(d))
    \/ IdleAfterBindStep
    \/ BeforeAnyGateStep
    \/ UnprovenStopStep
    \/ NonTerminalStep
    \/ TerminalStutter

TypeOK ==
    /\ boundDigests \subseteq Digests
    /\ idleUsed \in 0..MaxIdleAttempts
    /\ nonTerminalUsed \in 0..MaxIdleAttempts
    /\ unprovenStops \in 0..MaxUnprovenStops
    /\ freshReviewUsed \in BOOLEAN
    /\ phase \in Phases
    /\ lastStep \in Steps

\* Safety invariants:
\* 1. Running never exceeds MaxGateBinds distinct bound digests.
BoundDigestsBoundedWhileRunning ==
    phase = "Running" => Cardinality(boundDigests) <= MaxGateBinds

\* 2. Exceeding MaxGateBinds always fails closed via GateBindBudgetExhausted.
ExceedingGateBudgetFailsClosed ==
    Cardinality(boundDigests) > MaxGateBinds =>
        (phase = "FailedClosed" /\ lastStep = "GateBindBudgetExhausted")

\* 3. Idle / non-terminal counters never exceed MaxIdleAttempts - 1.
RetryBudgetsBounded ==
    /\ idleUsed < MaxIdleAttempts
    /\ nonTerminalUsed < MaxIdleAttempts

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

\* Liveness: every unattended run eventually terminates (Finished or FailedClosed).
EventuallyTerminates == <>(phase \in {"Finished", "FailedClosed"})

=============================================================================
