------------------------------ MODULE AgentTabs ------------------------------
EXTENDS Naturals
VARIABLES height, buttons, other, demand
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Init == /\ height \in 16..64
        /\ buttons \in 1..5
        /\ other \in 1..5
        /\ demand \in 6..40
Next == /\ buttons' = other /\ other' = buttons
        /\ UNCHANGED <<height,demand>>
Spec == Init /\ [][Next]_<<height,buttons,other,demand>>
Footer(a,b) == Min(height - 10, 1 + Max(a,b))
Space(f) == height - 4 - f
Gap(f,n) == Max(Min(1,(Space(f)-6) \div 2), Max(0, Space(f)-n) \div 2)
Body(f,n) == Space(f) - 2 * Gap(f,n)
F == Footer(buttons,other)
Form == Body(buttons+1,12)
Layout == /\ F >= Max(buttons,other)
          /\ Body(F,demand) >= 6
          /\ Gap(F,demand) = Gap(Footer(other,buttons),demand)
          /\ (Space(F) >= demand + 2 => Body(F,demand) \in demand..(demand+1))
          /\ (buttons <= 2 => ((IF Form >= 12 THEN 2 ELSE 1) * 5 + 2 <= Form))
==============================================================================
