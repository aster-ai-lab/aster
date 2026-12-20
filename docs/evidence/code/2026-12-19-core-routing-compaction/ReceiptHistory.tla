---------------------------- MODULE ReceiptHistory ----------------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC
VARIABLES log, first, latest, sealed, rounds
vars == <<log, first, latest, sealed, rounds>>
Paths == {"a", "b"}
Unknown == "unknown"
Absent == "unseen"
Before == {Unknown, "missing", "v1"}
After == {"missing", "v1", "v2"}
Empty == [p \in Paths |-> Absent]
Init == /\ log = <<>> /\ first = Empty /\ latest = Empty
        /\ sealed = <<>> /\ rounds = 0
RecordChange == \E p \in Paths, b \in Before, a \in After :
    /\ Len(log) < 3
    /\ log' = Append(log, [path |-> p, before |-> b, after |-> a])
    /\ first' = [first EXCEPT ![p] = IF @ = Absent THEN b ELSE @]
    /\ latest' = [latest EXCEPT ![p] = a]
    /\ UNCHANGED <<sealed, rounds>>
RECURSIVE Replay(_, _)
Replay(s, n) == IF n = 0 THEN [p \in Paths |-> <<>>]
    ELSE LET prior == Replay(s, n-1)
             entry == s[n]
         IN [prior EXCEPT ![entry.path] =
            IF @ = <<>> THEN <<entry.before, entry.after>>
            ELSE <<@[1], entry.after>>]
Compact == /\ rounds < 2
           /\ rounds' = rounds + 1
           /\ sealed' = <<Len(log), Replay(log, Len(log))>>
           /\ UNCHANGED <<log, first, latest>>
Next == RecordChange \/ Compact \/ UNCHANGED vars
History == sealed # <<>> /\ sealed[1] = Len(log) =>
    \A p \in Paths : sealed[2][p] =
      IF first[p] = Absent THEN <<>> ELSE <<first[p], latest[p]>>
=============================================================================
