------------------------ MODULE StatusItems ------------------------
EXTENDS Integers, Sequences
VARIABLES width, items
Init == /\ width \in 0..120
        /\ items \in [1..3 -> {1,3,5,8,10,11,12,24}]
Next == UNCHANGED <<width,items>>
RECURSIVE Paint(_,_,_)
Paint(i,left,seen) ==
    IF i > Len(items) THEN <<>>
    ELSE LET gap == IF seen THEN 3 ELSE 0
             cost == gap + items[i]
         IN IF left < cost THEN Paint(i+1,left,seen)
            ELSE <<i>> \o Paint(i+1,left-cost,TRUE)
Shown == Paint(1,width,FALSE)
RECURSIVE Used(_)
Used(n) == IF n = 0 THEN 0
           ELSE Used(n-1) + (IF n = 1 THEN 0 ELSE 3) + items[Shown[n]]
Origin == width - Used(Len(Shown))
Fits == /\ Origin >= 0
        /\ \A n \in 1..Len(Shown):
              /\ Origin + Used(n) <= width
              /\ Origin + Used(n) - items[Shown[n]] >= 0
              /\ (n > 1 => Shown[n-1] < Shown[n] /\ Used(n)-items[Shown[n]] = Used(n-1)+3)
        /\ (Used(Len(Shown)) = 0 => \A i \in DOMAIN items: items[i] > width)
        /\ (width >= items[1] + items[2] + items[3] + 6 => Shown = <<1,2,3>>)
======================================================================
