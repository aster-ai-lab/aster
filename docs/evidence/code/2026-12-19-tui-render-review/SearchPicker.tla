---- MODULE SearchPicker ----
EXTENDS Integers
VARIABLE h
Init == h = 6
Next == h' = IF h < 80 THEN h+1 ELSE h
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Margin(a,c,m) == Min(m, Max(a-c-1,0) \div 2)
Fits(c,m,n) ==
    LET available == Max(0,h-c-2*m)
        a == IF n >= available THEN h ELSE Min(h,c+2*m+Max(n,2))
        top == Margin(a,c,m)
        body == Max(0,a-2*top-c)
    IN /\ top = Margin(h,c,m)
       /\ a <= h
       /\ body = Min(Max(2,n), Max(0,h-2*top-c))
       /\ (n >= available => a = h)
Bounds ==
    \A c \in 5..14, m \in 0..4, n \in 0..90 : Fits(c,m,n)
====
