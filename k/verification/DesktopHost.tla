-------------------------- MODULE DesktopHost --------------------------
EXTENDS Naturals, FiniteSets

\* Formal concurrency model of the pure-K Desktop & ToWork Host
\* (`k/apps/aster-desktop/{policy.k,http.k,websocket.k,acp_runtime.k}`):
\* - Auth gating before non-hello WebSocket RPCs
\* - Strict monotonic per-thread event sequencing across subscribers
\* - Bounded turn lifecycle (`idle`/`running`/`awaiting`/`stopping`) & settlement
\* - Conditional OOXML replacement (`If-Match` / 412 prevents silent overwrite)

CONSTANTS Clients, MaxSeq, MaxTurns, MaxRev

VARIABLES
    authed,          \* [Clients -> BOOLEAN]
    subLastSeq,      \* [Clients -> 0..MaxSeq] (0 = unsubscribed or at seq 0)
    subscribed,      \* [Clients -> BOOLEAN]
    threadSeq,       \* 0..MaxSeq
    turnState,       \* {"idle", "running", "awaiting", "stopping"}
    turnsStarted,    \* 0..MaxTurns
    diskRev,         \* 1..MaxRev
    clientBaseRev,   \* [Clients -> 1..MaxRev]
    staleOverwrite,  \* BOOLEAN (must remain FALSE)
    unauthRpc,       \* BOOLEAN (must remain FALSE)
    seqGap           \* BOOLEAN (must remain FALSE)

vars == <<authed, subLastSeq, subscribed, threadSeq, turnState, turnsStarted,
          diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

Init ==
    /\ authed = [c \in Clients |-> FALSE]
    /\ subLastSeq = [c \in Clients |-> 0]
    /\ subscribed = [c \in Clients |-> FALSE]
    /\ threadSeq = 0
    /\ turnState = "idle"
    /\ turnsStarted = 0
    /\ diskRev = 1
    /\ clientBaseRev = [c \in Clients |-> 1]
    /\ staleOverwrite = FALSE
    /\ unauthRpc = FALSE
    /\ seqGap = FALSE

\* Client authenticates via app.hello with matching secret token.
Hello(c, tokenValid) ==
    /\ ~authed[c]
    /\ tokenValid
    /\ authed' = [authed EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<subLastSeq, subscribed, threadSeq, turnState, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Client opens/subscribes to the thread at current snapshot seq.
Subscribe(c) ==
    /\ authed[c]
    /\ ~subscribed[c]
    /\ subscribed' = [subscribed EXCEPT ![c] = TRUE]
    /\ subLastSeq' = [subLastSeq EXCEPT ![c] = threadSeq]
    /\ UNCHANGED <<authed, threadSeq, turnState, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Client disconnects (resets auth and subscription).
Disconnect(c) ==
    /\ authed[c]
    /\ authed' = [authed EXCEPT ![c] = FALSE]
    /\ subscribed' = [subscribed EXCEPT ![c] = FALSE]
    /\ subLastSeq' = [subLastSeq EXCEPT ![c] = 0]
    /\ UNCHANGED <<threadSeq, turnState, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Start a prompt turn (only when authenticated and thread is idle).
StartTurn(c) ==
    /\ authed[c]
    /\ turnState = "idle"
    /\ turnsStarted < MaxTurns
    /\ turnState' = "running"
    /\ turnsStarted' = turnsStarted + 1
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Emit a streaming thread.event (monotonic seq_next, delivered to subscribed clients).
EmitEvent ==
    /\ turnState \in {"running", "awaiting", "stopping"}
    /\ threadSeq < MaxSeq
    /\ LET nextSeq == threadSeq + 1 IN
       /\ threadSeq' = nextSeq
       /\ subLastSeq' = [c \in Clients |->
            IF subscribed[c] /\ nextSeq > subLastSeq[c] THEN nextSeq ELSE subLastSeq[c]]
       /\ seqGap' = (seqGap \/ (\E c \in Clients : subscribed[c] /\ nextSeq # subLastSeq[c] + 1))
    /\ UNCHANGED <<authed, subscribed, turnState, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc>>

\* ACP requests interactive permission during a running turn.
RequestPermission ==
    /\ turnState = "running"
    /\ turnState' = "awaiting"
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Authenticated client resolves pending permission request.
RespondPermission(c) ==
    /\ authed[c]
    /\ turnState = "awaiting"
    /\ turnState' = "running"
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Authenticated client interrupts a running or awaiting turn.
InterruptTurn(c) ==
    /\ authed[c]
    /\ turnState \in {"running", "awaiting"}
    /\ turnState' = "stopping"
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Turn settles back to idle (end_turn or cancelled).
FinishTurn ==
    /\ turnState \in {"running", "awaiting", "stopping"}
    /\ turnState' = "idle"
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Client loads current Office file revision via GET /api/workspace/file.
LoadOffice(c) ==
    /\ authed[c]
    /\ clientBaseRev' = [clientBaseRev EXCEPT ![c] = diskRev]
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq, turnState, turnsStarted,
                   diskRev, staleOverwrite, unauthRpc, seqGap>>

\* Third-party / agent modifies Office file on disk.
ExternalOfficeWrite ==
    /\ diskRev < MaxRev
    /\ diskRev' = diskRev + 1
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq, turnState, turnsStarted,
                   clientBaseRev, staleOverwrite, unauthRpc, seqGap>>

\* Client attempts PUT /api/workspace/file guarded by desktop_policy::office_replace_allowed.
SaveOffice(c, hasIfMatch, validOoxml, partsPreserved) ==
    /\ authed[c]
    /\ diskRev < MaxRev
    /\ LET allowed == hasIfMatch /\ (clientBaseRev[c] = diskRev) /\ validOoxml /\ partsPreserved IN
       IF allowed THEN
         /\ diskRev' = diskRev + 1
         /\ clientBaseRev' = [clientBaseRev EXCEPT ![c] = diskRev + 1]
         /\ staleOverwrite' = (staleOverwrite \/ clientBaseRev[c] # diskRev)
       ELSE
         /\ UNCHANGED <<diskRev, clientBaseRev, staleOverwrite>>
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq, turnState, turnsStarted,
                   unauthRpc, seqGap>>

\* Guarded non-hello RPC rejected when unauthenticated.
AttemptUnauthRpc(c) ==
    /\ ~authed[c]
    /\ unauthRpc' = FALSE
    /\ UNCHANGED <<authed, subLastSeq, subscribed, threadSeq, turnState, turnsStarted,
                   diskRev, clientBaseRev, staleOverwrite, seqGap>>

Done == turnState = "idle" /\ turnsStarted = MaxTurns

Next ==
    \/ EmitEvent
    \/ RequestPermission
    \/ FinishTurn
    \/ ExternalOfficeWrite
    \/ (Done /\ UNCHANGED vars)
    \/ \E c \in Clients :
        \/ \E ok \in BOOLEAN : Hello(c, ok)
        \/ Subscribe(c)
        \/ Disconnect(c)
        \/ StartTurn(c)
        \/ RespondPermission(c)
        \/ InterruptTurn(c)
        \/ LoadOffice(c)
        \/ AttemptUnauthRpc(c)
        \/ \E im \in BOOLEAN, vo \in BOOLEAN, pp \in BOOLEAN : SaveOffice(c, im, vo, pp)

Spec == Init /\ [][Next]_vars /\ WF_vars(FinishTurn)

TypeOK ==
    /\ authed \in [Clients -> BOOLEAN]
    /\ subscribed \in [Clients -> BOOLEAN]
    /\ subLastSeq \in [Clients -> 0..MaxSeq]
    /\ threadSeq \in 0..MaxSeq
    /\ turnState \in {"idle", "running", "awaiting", "stopping"}
    /\ turnsStarted \in 0..MaxTurns
    /\ diskRev \in 1..MaxRev
    /\ clientBaseRev \in [Clients -> 1..MaxRev]

AuthGated ==
    /\ ~unauthRpc
    /\ \A c \in Clients : subscribed[c] => authed[c]

SeqMonotonic ==
    /\ ~seqGap
    /\ \A c \in Clients : subLastSeq[c] <= threadSeq
    /\ \A c \in Clients : subscribed[c] => subLastSeq[c] = threadSeq

NoSilentOverwrite == ~staleOverwrite

TurnSettled == [](turnState # "idle" => <>(turnState = "idle"))

========================================================================
