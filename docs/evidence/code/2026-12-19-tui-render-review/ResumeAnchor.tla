---- MODULE ResumeAnchor ----
EXTENDS Integers
VARIABLE h
Init == h = 8
Next == h' = IF h < 80 THEN h+1 ELSE h
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Top == Min(h \div 5, Max(h-18,0))
Capacity(c) == Max(0,h-Top-c)
Height(c,n) == Min(h-Top,c+Min(Max(2,n),Capacity(c)))
Fits(c,n) ==
    /\ Top >= 0
    /\ Top + Height(c,n) <= h
    /\ Height(c,n) >= Min(h-Top,c)
    /\ Height(c,n) = Min(h-Top,c+Max(2,n))
    /\ (n >= Capacity(c) => Top + Height(c,n) = h)
    /\ (n = 0 => Height(c,n) <= c+2)
    /\ (n > 0 => Height(c,n) >= Height(c,n-1))
Bounds ==
    /\ h-Top >= Min(h,18)
    /\ \A c \in 5..14, n \in 0..100 : Fits(c,n)
====
