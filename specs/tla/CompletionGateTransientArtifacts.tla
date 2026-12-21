---- MODULE CompletionGateTransientArtifacts ----
EXTENDS Naturals

(*
 * Models Issue #403: Scoped host-declared transient diagnostic artifacts
 * (`verification_contract.transient_artifacts`) exempt diagnostic files from
 * requiring a Passed report while strictly keeping real deliverables fail-closed
 * and rejecting any overlap between transient patterns and covered deliverables.
 *)

VARIABLES
    overlapAttempted,     \* BOOLEAN
    contractAdmitted,     \* BOOLEAN
    coveredMutated,       \* BOOLEAN: real deliverable inside contract.covers
    uncoveredMutated,     \* BOOLEAN: real deliverable outside contract.covers
    transientMutated,     \* BOOLEAN: diagnostic artifact inside transient_artifacts
    contractCommandPassed,\* BOOLEAN
    hostWaived,           \* BOOLEAN
    gateResult            \* "Pending" | "Allowed" | "Blocked"

vars == <<
    overlapAttempted, contractAdmitted, coveredMutated, uncoveredMutated,
    transientMutated, contractCommandPassed, hostWaived, gateResult
>>

TypeOK ==
    /\ overlapAttempted \in BOOLEAN
    /\ contractAdmitted \in BOOLEAN
    /\ coveredMutated \in BOOLEAN
    /\ uncoveredMutated \in BOOLEAN
    /\ transientMutated \in BOOLEAN
    /\ contractCommandPassed \in BOOLEAN
    /\ hostWaived \in BOOLEAN
    /\ gateResult \in {"Pending", "Allowed", "Blocked"}

Init ==
    /\ overlapAttempted \in BOOLEAN
    /\ contractAdmitted = ~overlapAttempted
    /\ coveredMutated \in BOOLEAN
    /\ uncoveredMutated \in BOOLEAN
    /\ transientMutated \in BOOLEAN
    /\ contractCommandPassed = FALSE
    /\ hostWaived = FALSE
    /\ gateResult = "Pending"

RunContractCommand ==
    /\ gateResult = "Pending"
    /\ contractAdmitted = TRUE
    /\ coveredMutated = TRUE
    /\ uncoveredMutated = FALSE
    /\ contractCommandPassed' = TRUE
    /\ UNCHANGED <<overlapAttempted, contractAdmitted, coveredMutated, uncoveredMutated, transientMutated, hostWaived, gateResult>>

GrantHostWaiver ==
    /\ gateResult = "Pending"
    /\ (coveredMutated \/ uncoveredMutated)
    /\ hostWaived' = TRUE
    /\ UNCHANGED <<overlapAttempted, contractAdmitted, coveredMutated, uncoveredMutated, transientMutated, contractCommandPassed, gateResult>>

EvaluateGate ==
    /\ gateResult = "Pending"
    /\ LET hasDeliverable == coveredMutated \/ uncoveredMutated
       IN IF ~hasDeliverable
          THEN gateResult' = IF ~transientMutated \/ contractAdmitted THEN "Allowed" ELSE "Blocked"
          ELSE IF hostWaived \/ (contractAdmitted /\ contractCommandPassed /\ ~uncoveredMutated)
               THEN gateResult' = "Allowed"
               ELSE gateResult' = "Blocked"
    /\ UNCHANGED <<overlapAttempted, contractAdmitted, coveredMutated, uncoveredMutated, transientMutated, contractCommandPassed, hostWaived>>

Stutter ==
    /\ gateResult # "Pending"
    /\ UNCHANGED vars

Next ==
    \/ RunContractCommand
    \/ GrantHostWaiver
    \/ EvaluateGate
    \/ Stutter

Spec == Init /\ [][Next]_vars

\* Safety invariants
OverlapNeverAdmitted ==
    overlapAttempted => ~contractAdmitted

UnverifiedDeliverableNeverAllowed ==
    ((coveredMutated \/ uncoveredMutated) /\ ~contractCommandPassed /\ ~hostWaived)
        => (gateResult # "Allowed")

UncoveredDeliverableNeverAllowedWithoutWaiver ==
    (uncoveredMutated /\ ~hostWaived) => (gateResult # "Allowed")

TransientOnlyWithAdmittedContractAllowed ==
    (~coveredMutated /\ ~uncoveredMutated /\ transientMutated /\ contractAdmitted /\ gateResult # "Pending")
        => (gateResult = "Allowed")

VerifiedDeliverablePlusTransientAllowed ==
    (coveredMutated /\ ~uncoveredMutated /\ transientMutated /\ contractAdmitted /\ contractCommandPassed /\ gateResult # "Pending")
        => (gateResult = "Allowed")

====
