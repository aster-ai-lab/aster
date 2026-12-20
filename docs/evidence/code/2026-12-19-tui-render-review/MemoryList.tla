--------------------- MODULE MemoryList ---------------------
EXTENDS Integers
VARIABLE h
Init == h = 6
Next == h' = IF h < 80 THEN h+1 ELSE h
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Margin(a,c,m) == Min(m, Max(0,a-c-3) \div 2)
Fit(c,m,n) ==
    LET top == Margin(h,c,m)
        body == Max(0,h-2*top-c)
        clipped == Min(h,2*m+c+n)
        after == Margin(clipped,c,m)
    IN /\ after = top
       /\ Max(0,clipped-2*after-c) = Min(n,body)
       /\ (n >= body => clipped = h)
\* c includes borders, padding and footer. n includes search, status and gap.
Stable ==
    \A c \in 3..14, m \in 0..3, n \in 4..82 : Fit(c,m,n)
=============================================================
