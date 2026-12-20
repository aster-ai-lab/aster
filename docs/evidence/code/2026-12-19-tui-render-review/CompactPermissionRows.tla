----------------------- MODULE CompactPermissionRows -----------------------
EXTENDS Integers
VARIABLES height, fixed, detail, options, row
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Init == /\ height \in 1..16
        /\ fixed \in 2..6
        /\ detail \in 0..10
        /\ options \in 1..6
        /\ row \in 0..height
Next == UNCHANGED <<height, fixed, detail, options, row>>
Reduction == Min(2, Max(0, fixed + options - height))
PaintedStart == fixed - (IF Reduction >= 1 THEN 1 ELSE 0) - (IF Reduction = 2 THEN 1 ELSE 0) + Min(detail, Max(0, height - fixed - options - 1))
HitStart == Min(height, Min(fixed + detail, Max(fixed, height - options - 1)) - Reduction)
Choice(start) == IF row < height /\ row >= start /\ row < start + options
                 THEN row - start ELSE -1
Agreement == Choice(PaintedStart) = Choice(HitStart)
Visible == height >= fixed - 2 + options => PaintedStart + options <= height
====================================================================
