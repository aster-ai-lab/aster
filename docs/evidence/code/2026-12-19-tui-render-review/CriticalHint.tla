----------------------- MODULE CriticalHint -----------------------
EXTENDS Integers
VARIABLES width, message, dismissible
Init == /\ width \in 2..120 /\ message \in 0..120
        /\ dismissible \in BOOLEAN
Next == UNCHANGED <<width,message,dismissible>>
Min(a,b) == IF a < b THEN a ELSE b
Space == width - 2
Gap == IF message=0 THEN 0 ELSE 2
Hint == 25
Preview == Min(message,8)
Show == dismissible /\ Space >= Hint + Gap + Preview
Budget == IF Show THEN Space - Hint - Gap ELSE Space
Used == Min(message,Budget)
Fits == /\ Used >= Min(Preview,Space)
        /\ Used <= Space
        /\ (Show => Used + Gap + Hint <= Space)
        /\ (~Show => Used = Min(message,Space))
===================================================================
