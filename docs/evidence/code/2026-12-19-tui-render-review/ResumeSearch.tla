---- MODULE ResumeSearch ----
EXTENDS Integers
VARIABLE width
Init == width = 8
Next == width' = IF width < 140 THEN width + 1 ELSE width
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Reserve(w) == Max(6,Min(w-7,11))
Filter(w,l) ==
    LET budget == w-Reserve(w)-4
    IN IF budget < 2 THEN 1 ELSE Min(l,budget)+2
Search(w,l) == w-Filter(w,l)-2
Prompt(s,q) ==
    CASE s < 6 -> 2
      [] (s < 8 \/ s = 9) /\ q >= 3 -> IF s = 6 THEN 1 ELSE 2
      [] OTHER -> IF s < 12 \/ q+10 > s THEN 3 ELSE 9
Visible(w,l,q) ==
    LET s == Search(w,l)
    IN Min(q,s-Prompt(s,q)-1)
Layout ==
    \A l \in {3,5,6,8,10} :
        /\ Search(width,l) >= 5
        /\ Filter(width,l) >= 1
        /\ width >= 13 => Filter(width,l) >= 5
        /\ width >= 16 => Visible(width,l,6) = 6
        /\ \A q \in 0..40 : Visible(width,l,q) <= Visible(width+1,l,q)
====
