---------------------------- MODULE JoinedOffsets ----------------------------
EXTENDS Integers, Sequences
VARIABLES glyphs, cursor, projected, delta
Original == [ascii |-> 1, cjk |-> 3, face |-> 4, coder |-> 11, family |-> 25]
Kinds == DOMAIN Original
Bytes(g) == IF g \in {"coder", "family"} THEN 4 ELSE Original[g]
RECURSIVE Prefix(_)
Prefix(n) == IF n=0 THEN 0 ELSE Prefix(n-1) + Original[glyphs[n]]
Init == /\ glyphs \in [1..5 -> Kinds]
        /\ cursor = 0 /\ projected = 0 /\ delta = 0
vars == <<glyphs,cursor,projected,delta>>
Next == IF cursor = Len(glyphs) THEN UNCHANGED vars
        ELSE LET g == glyphs[cursor+1] IN
          /\ cursor' = cursor + 1
          /\ projected' = projected + Bytes(g)
          /\ delta' = IF Bytes(g) = Original[g] THEN delta
                      ELSE Prefix(cursor+1) - projected'
          /\ UNCHANGED glyphs
ExactBoundary == /\ delta >= 0
                 /\ projected + delta = Prefix(cursor)
                 /\ projected + delta <= Prefix(Len(glyphs))
=============================================================================
