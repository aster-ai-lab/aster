---- MODULE FollowMargin ----
EXTENDS Integers
VARIABLE height, occupied
Init == /\ height \in 0..12
        /\ occupied \in SUBSET (1..height)
Next == UNCHANGED <<height,occupied>>
Free == (1..height) \ occupied
Target == IF Free = {} THEN {} ELSE
          LET y == CHOOSE r \in Free : \A j \in Free : j <= r
          IN (1..3) \X {y}
Safe == /\ ((Target = {}) <=> (Free = {}))
        /\ \A pair \in Target : pair[2] <= height /\ pair[2] \notin occupied
====
