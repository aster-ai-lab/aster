---- MODULE ShortHistory ----
EXTENDS Integers
VARIABLE height, prompt, shortcuts
Init == /\ height \in 6..16
        /\ prompt \in 1..(height \div 2)
        /\ shortcuts \in 0..1
Next == UNCHANGED <<height, prompt, shortcuts>>
Min(a,b) == IF a < b THEN a ELSE b
Reserved == 1 + 5 + prompt + shortcuts
Reclaimed == IF Reserved > height THEN Min(Reserved - height,4) ELSE 0
History == height - 1 - prompt - shortcuts
Fits == /\ History >= 1
        /\ 5 - Reclaimed <= History
        /\ 5 - Reclaimed = Min(5,History)
        /\ 1 + History + prompt + shortcuts = height
====
