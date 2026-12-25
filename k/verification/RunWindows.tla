------------------------ MODULE RunWindows -------------------------
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Owners, Steps, MaxEvents, MaxBytes
VARIABLES history, retained, counts, done, step
vars == <<history, retained, counts, done, step>>

RECURSIVE Bytes(_)
Bytes(q) == IF Len(q) = 0 THEN 0 ELSE Head(q).size + Bytes(Tail(q))
Fits(q) == Len(q) <= MaxEvents /\ Bytes(q) <= MaxBytes

RECURSIVE Trim(_)
Trim(q) == IF Fits(q) THEN q ELSE Trim(Tail(q))
First(o) == counts[o] - Len(retained[o])
\* start is the first requested sequence, i.e. one past the exclusive cursor.
Page(o, start) == SelectSeq(retained[o], LAMBDA ev : ev.seq >= start)
Missing(o, start) == start < First(o)

Init == /\ step = 0
        /\ history = [o \in Owners |-> <<>>]
        /\ retained = history
        /\ counts = [o \in Owners |-> 0]
        /\ done = [o \in Owners |-> FALSE]

Record(o, n, finish) ==
    LET event == [owner |-> o, seq |-> counts[o], size |-> n, final |-> finish]
    IN /\ step < Steps
       /\ step' = step + 1
       /\ history' = [history EXCEPT ![o] = Append(@, event)]
       /\ retained' = [retained EXCEPT ![o] = Trim(Append(@, event))]
       /\ counts' = [counts EXCEPT ![o] = @ + 1]
       /\ done' = [done EXCEPT ![o] = @ \/ finish]

AppendOne == \E o \in Owners, n \in {1, 2, MaxBytes+1}, finish \in BOOLEAN :
                  Record(o, n, finish)
Next == AppendOne \/ (step = Steps /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(AppendOne)

Suffix == \A o \in Owners :
              /\ counts[o] = Len(history[o])
              /\ Fits(retained[o])
              /\ retained[o] = SubSeq(history[o], First(o)+1, counts[o])
              /\ (First(o) > 0 => ~Fits(SubSeq(history[o], First(o), counts[o])))
              /\ \A i \in 1..Len(retained[o]) :
                  /\ retained[o][i].owner = o
                  /\ retained[o][i].seq = First(o)+i-1
Terminal == \A o \in Owners : done[o] = (\E i \in 1..counts[o] : history[o][i].final)
Gaps == \A o \in Owners : \A start \in 0..(counts[o]+1) :
             Missing(o, start) = (Page(o, start) # SelectSeq(history[o], LAMBDA ev : ev.seq >= start))
Progress == <> (step = Steps)
====================================================================
