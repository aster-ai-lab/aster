----------------------------- MODULE WrappedCopy -----------------------------
EXTENDS Naturals
VARIABLES start, length, top, height
Init == /\ start \in 0..16
        /\ length \in 1..12
        /\ top \in 0..28
        /\ height \in 1..16
Next == UNCHANGED <<start,length,top,height>>
Spec == Init /\ [][Next]_<<start,length,top,height>>
First == IF start < top THEN top ELSE start
End == IF start + length > top + height THEN top + height ELSE start + length
Hit == IF First < End THEN (First-top)..(End-top-1) ELSE {}
Visible == {y \in 0..(height-1) : top+y \in start..(start+length-1)}
Exact == Hit = Visible
==============================================================================
