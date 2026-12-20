-------------------------- MODULE MemoryToggle -------------------------------
EXTENDS Naturals
VARIABLES enabled, allowed, prior, pending, fullscreen
vars == <<enabled, allowed, prior, pending, fullscreen>>
Actionable == ~pending /\ (enabled \/ allowed)
Init == /\ enabled \in BOOLEAN
        /\ allowed \in BOOLEAN
        /\ prior = enabled
        /\ pending = FALSE
        /\ fullscreen = FALSE
Toggle == /\ Actionable
          /\ prior' = enabled /\ enabled' = ~enabled
          /\ pending' = TRUE /\ UNCHANGED <<allowed, fullscreen>>
Reply == /\ pending
         /\ pending' = FALSE
         /\ enabled' \in BOOLEAN /\ allowed' \in BOOLEAN
         /\ UNCHANGED <<prior, fullscreen>>
Failure == /\ pending
           /\ pending' = FALSE
           /\ enabled' = prior
           /\ UNCHANGED <<prior, allowed, fullscreen>>
Resize == /\ fullscreen' = ~fullscreen
          /\ UNCHANGED <<enabled, allowed, prior, pending>>
Next == Toggle \/ Reply \/ Failure \/ Resize
Spec == Init /\ [][Next]_vars
Safe == /\ (pending => ~Actionable /\ prior # enabled)
        /\ (~enabled /\ ~allowed => ~Actionable)
Recovery == [][Failure => enabled' = prior /\ Actionable']_vars
=============================================================================
