-------------------------- MODULE QueueActions --------------------------
EXTENDS Integers
VARIABLES width, digits, rights
Init == /\ width \in 0..120
        /\ digits \in 1..5
        /\ rights \in 0..7
Next == UNCHANGED <<width, digits, rights>>
Enabled(c,s,e) == <<IF rights % 2 = 1 THEN c ELSE 0,
                     IF rights % 4 >= 2 THEN s ELSE 0,
                     IF rights >= 4 THEN e ELSE 0>>
Total(a) == a[1]+a[2]+a[3]
Room == width-digits-4
Chosen == IF Total(Enabled(8,10,6)) <= Room THEN Enabled(8,10,6)
          ELSE IF Total(Enabled(3,6,6)) <= Room THEN Enabled(3,6,6)
          ELSE Enabled(3,3,3)
Cancel == IF width >= Chosen[1] THEN Chosen[1] ELSE 0
Send == IF width-Cancel >= Chosen[2] THEN Chosen[2] ELSE 0
Edit == IF width-Cancel-Send >= Chosen[3] THEN Chosen[3] ELSE 0
Flag(n) == IF n > 0 THEN 1 ELSE 0
Count == Flag(Cancel)+Flag(Send)+Flag(Edit)
Remaining == width-Cancel-Send-Edit
Space == Remaining-digits-4
Gaps == IF Space >= Count THEN Count ELSE Flag(Space)
Raw == Remaining-Gaps
Visible == IF Count > 0 /\ Remaining < digits+1 THEN 0 ELSE Raw
Fits == /\ Raw >= 0
        /\ (width >= 9 => Count = Total(Enabled(1,1,1)))
        /\ (Count > 0 => (Visible = 0 \/ Visible >= digits+1))
        /\ (Remaining >= digits+1 => Visible >= digits+1)
        /\ (width >= 10+digits => Visible >= digits+1)
        /\ (width >= 3 /\ rights % 2 = 1 => Cancel > 0)
=========================================================================
