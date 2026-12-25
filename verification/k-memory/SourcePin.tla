-------------------------- MODULE SourcePin --------------------------
EXTENDS Naturals, Sequences
CONSTANT Skip
VARIABLES disk, name, pin, phase, cursor
vars == <<disk, name, pin, phase, cursor>>
Snapshot == <<0,1>>
Contents == {<<>>, <<0>>, <<0,1>>, <<1,1>>, <<0,0>>, <<0,1,0>>}
Nodes == {1,2}
Init == /\ disk = [i \in Nodes |-> Snapshot]
        /\ name = 1 /\ pin = 0 /\ phase = "idle" /\ cursor = 0
\* Cooperative writers publish or overwrite only outside the collection lock.
Publish == /\ phase = "idle"
           /\ name' \in Nodes
           /\ UNCHANGED <<disk,pin,phase,cursor>>
Write == /\ phase = "idle"
         /\ \E data \in Contents : disk' = [disk EXCEPT ![name] = data]
         /\ UNCHANGED <<name,pin,phase,cursor>>
Begin == /\ phase = "idle" /\ phase' = "checking"
         /\ pin' = IF pin = 0 THEN name ELSE pin
         /\ cursor' = 0 /\ UNCHANGED <<disk,name>>
Check == /\ phase = "checking"
         /\ LET data == disk[pin]
                done == cursor = Len(Snapshot)
                same == pin = name \/ Skip = "identity"
                valid == IF done THEN Len(data) = cursor \/ Skip = "eof"
                         ELSE IF Len(data) <= cursor THEN FALSE
                         ELSE data[cursor+1] = Snapshot[cursor+1] \/ Skip = "content"
            IN /\ phase' = IF ~(same /\ valid) THEN "invalidate"
                           ELSE IF done THEN "reuse" ELSE "checking"
               /\ cursor' = IF phase' = "checking" THEN cursor+1 ELSE cursor
         /\ UNCHANGED <<disk,name,pin>>
Release == /\ phase \in {"invalidate","reuse"}
           /\ pin' = IF phase = "invalidate" THEN 0 ELSE pin
           /\ phase' = "idle" /\ cursor' = 0 /\ UNCHANGED <<disk,name>>
Next == Publish \/ Write \/ Begin \/ Check \/ Release
Spec == Init /\ [][Next]_vars
Sound == phase = "reuse" => (pin = name /\ disk[name] = Snapshot)
Bounded == cursor \in 0..Len(Snapshot) /\ pin \in 0..2
=======================================================================
