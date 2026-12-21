---- MODULE DesktopConfirmationTimeout ----
EXTENDS Naturals

(*
 * Models Issue #394: Desktop confirmation wait timeout, live settings update
 * via aster/session/confirmation_timeout, countdown presentation, explicit
 * timeout expiry (aster/confirmationTimedOut), and post-timeout continuation.
 *)

VARIABLES
    settingTimeout,    \* "Finite" | "Never"
    sessionTimeout,    \* "Finite" | "Never"
    askState,          \* "Idle" | "Pending" | "Approved" | "Rejected" | "TimedOut"
    askTimeout,        \* "None" | "Finite" | "Never"
    executed,          \* BOOLEAN: whether the gated tool executed
    uiState,           \* "Idle" | "WaitingFinite" | "WaitingNever" | "Resolved" | "TimedOut"
    buttonsEnabled,    \* BOOLEAN
    continueAvailable, \* BOOLEAN
    resolutionCount    \* 0..2

vars == <<
    settingTimeout, sessionTimeout, askState, askTimeout,
    executed, uiState, buttonsEnabled, continueAvailable, resolutionCount
>>

TypeOK ==
    /\ settingTimeout \in {"Finite", "Never"}
    /\ sessionTimeout \in {"Finite", "Never"}
    /\ askState \in {"Idle", "Pending", "Approved", "Rejected", "TimedOut"}
    /\ askTimeout \in {"None", "Finite", "Never"}
    /\ executed \in BOOLEAN
    /\ uiState \in {"Idle", "WaitingFinite", "WaitingNever", "Resolved", "TimedOut"}
    /\ buttonsEnabled \in BOOLEAN
    /\ continueAvailable \in BOOLEAN
    /\ resolutionCount \in 0..2

Init ==
    /\ settingTimeout = "Finite"
    /\ sessionTimeout = "Finite"
    /\ askState = "Idle"
    /\ askTimeout = "None"
    /\ executed = FALSE
    /\ uiState = "Idle"
    /\ buttonsEnabled = FALSE
    /\ continueAvailable = FALSE
    /\ resolutionCount = 0

ChangeSetting(next) ==
    /\ next \in {"Finite", "Never"}
    /\ next # settingTimeout
    /\ settingTimeout' = next
    /\ UNCHANGED <<sessionTimeout, askState, askTimeout, executed, uiState, buttonsEnabled, continueAvailable, resolutionCount>>

SyncLiveSession ==
    /\ sessionTimeout # settingTimeout
    /\ sessionTimeout' = settingTimeout
    /\ UNCHANGED <<settingTimeout, askState, askTimeout, executed, uiState, buttonsEnabled, continueAvailable, resolutionCount>>

OpenAsk ==
    /\ askState = "Idle"
    /\ askState' = "Pending"
    /\ askTimeout' = sessionTimeout
    /\ executed' = FALSE
    /\ uiState' = IF sessionTimeout = "Never" THEN "WaitingNever" ELSE "WaitingFinite"
    /\ buttonsEnabled' = TRUE
    /\ continueAvailable' = FALSE
    /\ resolutionCount' = 0
    /\ UNCHANGED <<settingTimeout, sessionTimeout>>

UserApprove ==
    /\ askState = "Pending"
    /\ buttonsEnabled = TRUE
    /\ askState' = "Approved"
    /\ executed' = TRUE
    /\ uiState' = "Resolved"
    /\ buttonsEnabled' = FALSE
    /\ continueAvailable' = FALSE
    /\ resolutionCount' = resolutionCount + 1
    /\ UNCHANGED <<settingTimeout, sessionTimeout, askTimeout>>

UserReject ==
    /\ askState = "Pending"
    /\ buttonsEnabled = TRUE
    /\ askState' = "Rejected"
    /\ executed' = FALSE
    /\ uiState' = "Resolved"
    /\ buttonsEnabled' = FALSE
    /\ continueAvailable' = FALSE
    /\ resolutionCount' = resolutionCount + 1
    /\ UNCHANGED <<settingTimeout, sessionTimeout, askTimeout>>

ServerTimeoutExpire ==
    /\ askState = "Pending"
    /\ askTimeout = "Finite"
    /\ askState' = "TimedOut"
    /\ executed' = FALSE
    /\ uiState' = "TimedOut"
    /\ buttonsEnabled' = FALSE
    /\ continueAvailable' = TRUE
    /\ resolutionCount' = resolutionCount + 1
    /\ UNCHANGED <<settingTimeout, sessionTimeout, askTimeout>>

\* Late click after server already timed out is ignored (fail closed).
LateUserClickAfterTimeout ==
    /\ askState = "TimedOut"
    /\ UNCHANGED vars

UserContinueAfterTimeout ==
    /\ askState = "TimedOut"
    /\ continueAvailable = TRUE
    /\ askState' = "Idle"
    /\ askTimeout' = "None"
    /\ executed' = FALSE
    /\ uiState' = "Idle"
    /\ buttonsEnabled' = FALSE
    /\ continueAvailable' = FALSE
    /\ resolutionCount' = 0
    /\ UNCHANGED <<settingTimeout, sessionTimeout>>

ResetAfterResolved ==
    /\ askState \in {"Approved", "Rejected"}
    /\ askState' = "Idle"
    /\ askTimeout' = "None"
    /\ executed' = FALSE
    /\ uiState' = "Idle"
    /\ buttonsEnabled' = FALSE
    /\ continueAvailable' = FALSE
    /\ resolutionCount' = 0
    /\ UNCHANGED <<settingTimeout, sessionTimeout>>

Next ==
    \/ \E t \in {"Finite", "Never"}: ChangeSetting(t)
    \/ SyncLiveSession
    \/ OpenAsk
    \/ UserApprove
    \/ UserReject
    \/ ServerTimeoutExpire
    \/ LateUserClickAfterTimeout
    \/ UserContinueAfterTimeout
    \/ ResetAfterResolved

Spec == Init /\ [][Next]_vars /\ WF_vars(ServerTimeoutExpire)

\* Safety invariants
NoExecutionAfterTimeout ==
    (askState = "TimedOut") => ~executed

NoNeverExpiryTimeout ==
    (askTimeout = "Never") => (askState # "TimedOut")

TimedOutDisablesButtons ==
    (uiState = "TimedOut") => (~buttonsEnabled /\ continueAvailable /\ ~executed)

NoDoubleResolution ==
    resolutionCount <= 1

\* Liveness: every finite pending ask eventually leaves Pending (via user or timeout)
FinitePendingEventuallySettles ==
    (askState = "Pending" /\ askTimeout = "Finite") ~> (askState # "Pending")

====
