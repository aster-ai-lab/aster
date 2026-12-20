--------------------- MODULE FileSearchResize ---------------------
EXTENDS Integers
VARIABLES count, selected, old, rows
Init == /\ count \in 1..12
        /\ selected \in 0..(count-1)
        /\ old \in 0..16
        /\ rows \in 1..12
Next == UNCHANGED <<count,selected,old,rows>>
Min(x,y) == IF x < y THEN x ELSE y
Max(x,y) == IF x > y THEN x ELSE y
Visible == Min(count, rows)
Adjusted == IF selected < old THEN selected
            ELSE IF selected >= old+rows THEN selected+1-rows ELSE old
Scroll == Min(Adjusted,Max(0,count-rows))
Fits == /\ selected \in Scroll..(Scroll+Visible-1)
        /\ Scroll >= 0
        /\ Scroll+Visible <= count
        /\ (rows >= count => Scroll = 0)
        /\ (selected = count-1 => Scroll+Visible = count)
        /\ (old+rows <= count /\ selected \in old..(old+rows-1) => Scroll = old)
===================================================================
