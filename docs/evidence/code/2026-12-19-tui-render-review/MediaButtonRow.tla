---- MODULE MediaButtonRow ----
EXTENDS Integers
VARIABLES y, height, image, rows
Init == /\ y \in {0,1,4}
        /\ height \in 1..50
        /\ rows \in 1..20
        /\ image \in (1-rows)..(height-1)
Next == UNCHANGED <<y,height,image,rows>>
Bottom == y+height
VisibleTop == y + IF image < 0 THEN 0 ELSE image
VisibleBottom == y + IF image+rows > height THEN height ELSE image+rows
Button == VisibleBottom + 1
Paint == Button < Bottom
Reserved == y+image+rows+1
Correct == /\ VisibleTop < VisibleBottom
           /\ Paint = (Reserved < Bottom)
           /\ Paint => (Button = Reserved /\ Button > VisibleTop /\ Button < Bottom)
====
