------------------------- MODULE CommandMenu -------------------------
EXTENDS Integers, FiniteSets
VARIABLES heights, selected, rows
Init == /\ heights \in [1..4 -> 1..5]
        /\ selected \in 1..4
        /\ rows \in 1..8
Next == UNCHANGED <<heights,selected,rows>>
Min(x,y) == IF x < y THEN x ELSE y
Sub(x,y) == IF x < y THEN 0 ELSE x-y
Starts == <<0,heights[1],heights[1]+heights[2],heights[1]+heights[2]+heights[3]>>
Total == Starts[4]+heights[4]
Label == Starts[selected]
Earliest == Min(Sub(Label+heights[selected],rows),Label)
Preferred == Min(Sub(Label,rows \div 2),Sub(Total,rows))
Prior == Cardinality({i \in 1..4: Starts[i]<=Preferred})
Needed == 1+Cardinality({i \in 1..4: Starts[i]<Earliest})
First == IF Prior < Needed THEN Needed ELSE Prior
Top == Starts[First]
Hit(y) == Cardinality({i \in 1..4: Starts[i] <= y+Top})
Fits == /\ Top <= Label /\ Label < Top+rows
        /\ Hit(0) = First
        /\ Hit(Label-Top) = selected
        /\ (heights[selected] <= rows => Label+heights[selected] <= Top+rows)
        /\ (Total <= rows => Top = 0)
=====================================================================
