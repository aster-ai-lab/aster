-------------------- MODULE ConfirmationTimeoutLifecycle --------------------
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    TimeoutModes,
    AskIds

VARIABLES
    acpTimeout,
    coreCeiling,
    askTimeout,
    elicitationPhase,
    toolExecuted,
    tuiQueue,
    tuiComposerStashed,
    tuiTimeoutNoticed,
    expiryInFlight,
    turnPhase

vars == <<
    acpTimeout,
    coreCeiling,
    askTimeout,
    elicitationPhase,
    toolExecuted,
    tuiQueue,
    tuiComposerStashed,
    tuiTimeoutNoticed,
    expiryInFlight,
    turnPhase
>>

Phases == {"Idle", "Pending", "Approved", "Declined", "TimedOut", "Cancelled"}
TerminalPhases == {"Approved", "Declined", "TimedOut", "Cancelled"}

InQueue(id) == \E i \in 1..Len(tuiQueue): tuiQueue[i] = id

RemoveFromQueue(q, id) ==
    SelectSeq(q, LAMBDA x: x # id)

QueueUnique(q) ==
    \A i, j \in 1..Len(q): (i # j) => (q[i] # q[j])

TypeOK ==
    /\ acpTimeout \in TimeoutModes
    /\ coreCeiling \in TimeoutModes
    /\ askTimeout \in [AskIds -> TimeoutModes]
    /\ elicitationPhase \in [AskIds -> Phases]
    /\ toolExecuted \in [AskIds -> BOOLEAN]
    /\ tuiQueue \in Seq(AskIds)
    /\ QueueUnique(tuiQueue)
    /\ tuiComposerStashed \in BOOLEAN
    /\ tuiTimeoutNoticed \in SUBSET AskIds
    /\ expiryInFlight \in SUBSET AskIds
    /\ turnPhase \in {"Active", "Ended"}

Init ==
    /\ acpTimeout \in TimeoutModes
    /\ coreCeiling = acpTimeout
    /\ askTimeout = [id \in AskIds |-> acpTimeout]
    /\ elicitationPhase = [id \in AskIds |-> "Idle"]
    /\ toolExecuted = [id \in AskIds |-> FALSE]
    /\ tuiQueue = <<>>
    /\ tuiComposerStashed = FALSE
    /\ tuiTimeoutNoticed = {}
    /\ expiryInFlight = {}
    /\ turnPhase = "Active"

\* Live reconfiguration via `aster/session/confirmation_timeout` or `_meta["aster/confirmationTimeoutSecs"]`
\* atomically updates BOTH ACP session timeout and Core ConfirmationPolicy ceiling for future asks.
ReconfigureTimeout(next) ==
    /\ next \in TimeoutModes
    /\ next # acpTimeout
    /\ turnPhase = "Active"
    /\ acpTimeout' = next
    /\ coreCeiling' = next
    /\ UNCHANGED <<askTimeout, elicitationPhase, toolExecuted, tuiQueue, tuiComposerStashed, tuiTimeoutNoticed, expiryInFlight, turnPhase>>

\* Posture switch (`aster/permission_posture`) preserves the configured confirmation timeout.
SwitchPosture ==
    /\ turnPhase = "Active"
    /\ UNCHANGED vars

\* Open a new confirmation/question elicitation for `id`, freezing its effective timeout
\* from the synced (acpTimeout, coreCeiling) pair and enqueuing it on TUI's permission_queue.
OpenConfirmation(id) ==
    /\ id \in AskIds
    /\ turnPhase = "Active"
    /\ elicitationPhase[id] = "Idle"
    /\ ~InQueue(id)
    /\ askTimeout' = [askTimeout EXCEPT ![id] = acpTimeout]
    /\ elicitationPhase' = [elicitationPhase EXCEPT ![id] = "Pending"]
    /\ tuiQueue' = Append(tuiQueue, id)
    /\ tuiComposerStashed' = TRUE
    /\ UNCHANGED <<acpTimeout, coreCeiling, toolExecuted, tuiTimeoutNoticed, expiryInFlight, turnPhase>>

\* User approves the front item of TUI's permission_queue while still pending.
UserApproveFront ==
    /\ turnPhase = "Active"
    /\ Len(tuiQueue) > 0
    /\ LET id == Head(tuiQueue) IN
        /\ elicitationPhase[id] = "Pending"
        /\ elicitationPhase' = [elicitationPhase EXCEPT ![id] = "Approved"]
        /\ tuiQueue' = Tail(tuiQueue)
        /\ tuiComposerStashed' = (Len(Tail(tuiQueue)) > 0)
        /\ UNCHANGED <<acpTimeout, coreCeiling, askTimeout, toolExecuted, tuiTimeoutNoticed, expiryInFlight, turnPhase>>

\* User declines the front item of TUI's permission_queue while still pending.
UserDeclineFront ==
    /\ turnPhase = "Active"
    /\ Len(tuiQueue) > 0
    /\ LET id == Head(tuiQueue) IN
        /\ elicitationPhase[id] = "Pending"
        /\ elicitationPhase' = [elicitationPhase EXCEPT ![id] = "Declined"]
        /\ tuiQueue' = Tail(tuiQueue)
        /\ tuiComposerStashed' = (Len(Tail(tuiQueue)) > 0)
        /\ UNCHANGED <<acpTimeout, coreCeiling, askTimeout, toolExecuted, tuiTimeoutNoticed, expiryInFlight, turnPhase>>

ExecuteApprovedTool(id) ==
    /\ id \in AskIds
    /\ turnPhase = "Active"
    /\ elicitationPhase[id] = "Approved"
    /\ toolExecuted[id] = FALSE
    /\ toolExecuted' = [toolExecuted EXCEPT ![id] = TRUE]
    /\ UNCHANGED <<acpTimeout, coreCeiling, askTimeout, elicitationPhase, tuiQueue, tuiComposerStashed, tuiTimeoutNoticed, expiryInFlight, turnPhase>>

\* ACP or Core timeout expires for `id`: ONLY enabled when `askTimeout[id] # "Never"`.
\* Emits `ToolCallUpdate(Failed)` carrying `_meta["aster/confirmationTimedOut"]`.
TimeoutFire(id) ==
    /\ id \in AskIds
    /\ turnPhase = "Active"
    /\ elicitationPhase[id] = "Pending"
    /\ askTimeout[id] # "Never"
    /\ elicitationPhase' = [elicitationPhase EXCEPT ![id] = "TimedOut"]
    /\ expiryInFlight' = expiryInFlight \cup {id}
    /\ UNCHANGED <<acpTimeout, coreCeiling, askTimeout, toolExecuted, tuiQueue, tuiComposerStashed, tuiTimeoutNoticed, turnPhase>>

\* Race: user clicks Approve on front item AFTER it timed out on the agent side, before
\* the timeout ToolCallUpdate arrives. Local dialog pops, composer restores only if queue empties,
\* and single-authority settlement guarantees TimedOut NEVER flips to Approved and tool NEVER runs.
LateUserClickAfterTimeout ==
    /\ turnPhase = "Active"
    /\ Len(tuiQueue) > 0
    /\ LET id == Head(tuiQueue) IN
        /\ elicitationPhase[id] = "TimedOut"
        /\ id \in expiryInFlight
        /\ tuiQueue' = Tail(tuiQueue)
        /\ tuiComposerStashed' = (Len(Tail(tuiQueue)) > 0)
        /\ UNCHANGED <<acpTimeout, coreCeiling, askTimeout, elicitationPhase, toolExecuted, tuiTimeoutNoticed, expiryInFlight, turnPhase>>

\* TUI receives `_meta["aster/confirmationTimedOut"]` for `id`: evicts ONLY `id` from
\* `permission_queue`, preserves any other queued prompts, restores stashed composer iff
\* queue becomes empty, and records the visible timeout notice + continue/retry hint.
TuiReceiveTimeoutUpdate(id) ==
    /\ id \in expiryInFlight
    /\ LET nextQ == RemoveFromQueue(tuiQueue, id) IN
        /\ expiryInFlight' = expiryInFlight \ {id}
        /\ tuiQueue' = nextQ
        /\ tuiComposerStashed' = (Len(nextQ) > 0)
        /\ tuiTimeoutNoticed' = tuiTimeoutNoticed \cup {id}
        /\ UNCHANGED <<acpTimeout, coreCeiling, askTimeout, elicitationPhase, toolExecuted, turnPhase>>

\* User cancels the active turn: every pending elicitation cancels, TUI drains queue and restores composer.
UserCancelTurn ==
    /\ turnPhase = "Active"
    /\ \E id \in AskIds: elicitationPhase[id] = "Pending"
    /\ elicitationPhase' = [id \in AskIds |->
            IF elicitationPhase[id] = "Pending" THEN "Cancelled" ELSE elicitationPhase[id]]
    /\ tuiQueue' = <<>>
    /\ tuiComposerStashed' = FALSE
    /\ expiryInFlight' = {}
    /\ turnPhase' = "Ended"
    /\ UNCHANGED <<acpTimeout, coreCeiling, askTimeout, toolExecuted, tuiTimeoutNoticed>>

\* Turn completes normally once at least one confirmation settled, none remain Pending,
\* every Approved tool ran, and all timeout expiry notifications have been delivered.
EndTurn ==
    /\ turnPhase = "Active"
    /\ \E id \in AskIds: elicitationPhase[id] \in TerminalPhases
    /\ \A id \in AskIds: elicitationPhase[id] # "Pending"
    /\ \A id \in AskIds: (elicitationPhase[id] = "Approved") => toolExecuted[id]
    /\ expiryInFlight = {}
    /\ tuiQueue' = <<>>
    /\ tuiComposerStashed' = FALSE
    /\ turnPhase' = "Ended"
    /\ UNCHANGED <<acpTimeout, coreCeiling, askTimeout, elicitationPhase, toolExecuted, tuiTimeoutNoticed, expiryInFlight>>

DoneStutter ==
    /\ turnPhase = "Ended"
    /\ UNCHANGED vars

Next ==
    \/ \E next \in TimeoutModes: ReconfigureTimeout(next)
    \/ SwitchPosture
    \/ \E id \in AskIds: OpenConfirmation(id)
    \/ UserApproveFront
    \/ UserDeclineFront
    \/ \E id \in AskIds: ExecuteApprovedTool(id)
    \/ \E id \in AskIds: TimeoutFire(id)
    \/ LateUserClickAfterTimeout
    \/ \E id \in AskIds: TuiReceiveTimeoutUpdate(id)
    \/ UserCancelTurn
    \/ EndTurn
    \/ DoneStutter

Spec ==
    Init /\ [][Next]_vars
    /\ \A i \in AskIds: WF_vars(TuiReceiveTimeoutUpdate(i))
    /\ \A j \in AskIds: WF_vars(TimeoutFire(j))
    /\ \A k \in AskIds: WF_vars(ExecuteApprovedTool(k))
    /\ WF_vars(EndTurn)

\* ---- Safety Invariants ----

CoreAndAcpTimeoutSynced ==
    coreCeiling = acpTimeout

NeverModeNeverTimesOut ==
    \A id \in AskIds: (askTimeout[id] = "Never") => (elicitationPhase[id] # "TimedOut")

NoToolExecutionWithoutApproval ==
    \A id \in AskIds: toolExecuted[id] => (elicitationPhase[id] = "Approved")

StashedComposerMatchesQueue ==
    tuiComposerStashed <=> (Len(tuiQueue) > 0)

NoStaleEntryAfterTimeoutDelivery ==
    \A id \in AskIds:
        (elicitationPhase[id] = "TimedOut" /\ id \notin expiryInFlight /\ turnPhase = "Active") =>
            (~InQueue(id) /\ id \in tuiTimeoutNoticed)

OtherQueuedPromptsPreserved ==
    \A id \in AskIds: (elicitationPhase[id] = "Pending") => InQueue(id)

NoStaleDialogAfterTurnEnd ==
    (turnPhase = "Ended") => (Len(tuiQueue) = 0 /\ ~tuiComposerStashed /\ expiryInFlight = {})

\* ---- Temporal Liveness Properties ----

TimeoutEventuallyClearsEntryAndExplains ==
    \A id \in AskIds:
        []((elicitationPhase[id] = "TimedOut" /\ turnPhase = "Active") =>
            <>((~InQueue(id) /\ id \in tuiTimeoutNoticed) \/ turnPhase = "Ended"))

BoundedPendingEventuallySettles ==
    \A id \in AskIds:
        []((elicitationPhase[id] = "Pending" /\ askTimeout[id] # "Never") =>
            <>(elicitationPhase[id] \in TerminalPhases))

=============================================================================
