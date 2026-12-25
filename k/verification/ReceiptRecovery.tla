------------------------- MODULE ReceiptRecovery -------------------------
EXTENDS Naturals, FiniteSets, TLC

\* A bounded strict workspace. Every operation has a new durable ID.
\* The host may crash on either side of a non-replayable invocation.
\* A recovery acknowledgement records the observed state. It is not
\* a verification report or an instruction to repeat an invocation.
CONSTANT Rounds
Ids == 1..Rounds
VARIABLES turn, pc, prepared, executed, receipts, reconciled, cancelled,
          changed, digest, checked, complete, verified, refused, late
vars == <<turn, pc, prepared, executed, receipts, reconciled, cancelled,
          changed, digest, checked, complete, verified, refused, late>>
Pending == prepared \ (receipts \cup reconciled)
Invoked == {i \in Ids : executed[i] > 0}
Closed == complete \cup refused

Init ==
    /\ turn = 1 /\ pc = "start"
    /\ prepared = {} /\ executed = [i \in Ids |-> 0]
    /\ receipts = {} /\ reconciled = {} /\ cancelled = {}
    /\ changed = {} /\ digest = 0 /\ checked = 0
    /\ complete = {} /\ verified = {} /\ refused = {} /\ late = {}

Prepare ==
    /\ pc = "start" /\ Pending = {} /\ turn \notin prepared
    /\ prepared' = prepared \cup {turn} /\ pc' = "ready"
    /\ UNCHANGED <<turn, executed, receipts, reconciled, cancelled,
                    changed, digest, checked, complete, verified, refused, late>>

ReadOnly ==
    /\ pc = "start" /\ Pending = {}
    /\ pc' = "inspect"
    /\ UNCHANGED <<turn, prepared, executed, receipts, reconciled, cancelled,
                    changed, digest, checked, complete, verified, refused, late>>

Invoke ==
    /\ pc = "ready" /\ turn \in Pending /\ turn \notin cancelled
    /\ executed' = [executed EXCEPT ![turn] = @ + 1]
    /\ changed' = changed \cup {turn} /\ digest' = 2 * turn
    /\ pc' = "ran"
    /\ UNCHANGED <<turn, prepared, receipts, reconciled, cancelled,
                    checked, complete, verified, refused, late>>

Cancel ==
    /\ pc \in {"ready", "ran", "inspect", "decide"} /\ turn \notin cancelled
    /\ cancelled' = cancelled \cup {turn}
    /\ UNCHANGED <<turn, pc, prepared, executed, receipts, reconciled, changed,
                    digest, checked, complete, verified, refused, late>>

Receipt ==
    /\ pc = "ran" \/ (pc = "ready" /\ turn \in cancelled)
    /\ receipts' = receipts \cup {turn} /\ pc' = "inspect"
    /\ UNCHANGED <<turn, prepared, executed, reconciled, cancelled, changed,
                    digest, checked, complete, verified, refused, late>>

Crash ==
    /\ pc \in {"ready", "ran"} /\ turn \in Pending
    /\ pc' = "reopen" /\ checked' = 0
    /\ UNCHANGED <<turn, prepared, executed, receipts, reconciled, cancelled,
                    changed, digest, complete, verified, refused, late>>

Acknowledge ==
    /\ pc = "reopen" /\ Pending = {turn}
    /\ reconciled' = reconciled \cup Pending /\ cancelled' = cancelled \cup {turn}
    /\ pc' = "decide"
    /\ UNCHANGED <<turn, prepared, executed, receipts, changed, digest, checked,
                    complete, verified, refused, late>>

Inspect ==
    /\ pc = "inspect" /\ Pending = {}
    /\ checked' \in {0, digest}
    /\ pc' = "decide"
    /\ UNCHANGED <<turn, prepared, executed, receipts, reconciled, cancelled,
                    changed, digest, complete, verified, refused, late>>

ExternalWrite ==
    /\ pc = "decide" /\ checked # 0 /\ turn \notin late
    /\ late' = late \cup {turn} /\ digest' = 2 * turn + 1
    /\ UNCHANGED <<turn, pc, prepared, executed, receipts, reconciled,
                    cancelled, changed, checked, complete, verified, refused>>

Decide ==
    /\ pc = "decide" /\ Pending = {}
    /\ IF turn \notin cancelled /\ (changed = {} \/ (checked # 0 /\ checked = digest))
        THEN /\ complete' = complete \cup {turn}
             /\ verified' = IF changed # {} THEN verified \cup {turn} ELSE verified
             /\ changed' = {} /\ digest' = 0 /\ UNCHANGED refused
        ELSE /\ refused' = refused \cup {turn}
             /\ UNCHANGED <<complete, verified, changed, digest>>
    /\ pc' = "closed" /\ checked' = 0
    /\ UNCHANGED <<turn, prepared, executed, receipts, reconciled, cancelled, late>>

NextUser ==
    /\ pc = "closed" /\ turn < Rounds
    /\ turn' = turn + 1 /\ pc' = "start"
    /\ UNCHANGED <<prepared, executed, receipts, reconciled, cancelled, changed,
                    digest, checked, complete, verified, refused, late>>

Progress == Prepare \/ ReadOnly \/ Invoke \/ Cancel \/ Receipt \/ Crash \/
            Acknowledge \/ Inspect \/ ExternalWrite \/ Decide \/ NextUser
Done == turn = Rounds /\ pc = "closed"
Next == Progress \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Progress)

NoReplay == Invoked \subseteq prepared /\ \A i \in Ids : executed[i] \in 0..1
NoDoubleSettlement == receipts \cap reconciled = {} /\ complete \cap refused = {}
NoUnsettledClosure == Closed \cap Pending = {} /\ (receipts \cup reconciled) \subseteq prepared
NoCancelledClosure == complete \cap (cancelled \cup reconciled \cup late) = {}
DurableDebt ==
    /\ (changed = {}) = (digest = 0)
    /\ changed = {i \in Invoked : ~(\E v \in verified : v >= i)}
    /\ verified \subseteq complete
    /\ \A c \in complete : \A i \in Invoked :
          i <= c => \E v \in verified : i <= v /\ v <= c
NoLostTurn == Done => Closed = Ids /\ Pending = {}
Terminates == <> Done
==========================================================================
