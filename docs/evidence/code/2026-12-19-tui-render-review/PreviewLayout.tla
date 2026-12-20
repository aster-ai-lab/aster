--------------------------- MODULE PreviewLayout ---------------------------
EXTENDS Integers
VARIABLES height, gap, count, perEnd
Min(a,b) == IF a < b THEN a ELSE b
Init == /\ height \in 0..24
        /\ gap \in 0..26
        /\ count \in 1..30
        /\ perEnd \in 0..6
Next == UNCHANGED <<height, gap, count, perEnd>>
Available == height - gap
Visible == Available >= 5
Limit == perEnd * 2
Wanted == IF count > Limit THEN Limit + 1 ELSE count
Rows == Min(Wanted, Available - 2)
Top == height - gap - Rows - 2
Dots == count > Limit \/ count > Rows
Head == IF Dots THEN Rows \div 2 ELSE count
Tail == IF Dots THEN (Rows - 1) \div 2 ELSE 0
Omitted == count - Head - Tail
Fits == Visible => /\ Top >= 0
                   /\ Top + Rows + 2 = height - gap
                   /\ Head + Tail + (IF Dots THEN 1 ELSE 0) = Rows
                   /\ Head <= count - Tail
                   /\ Dots = (Omitted > 0)
                   /\ (Dots /\ perEnd > 0 => Head > 0 /\ Tail > 0)
============================================================================
