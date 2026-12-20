--------------------------- MODULE InitialRouting ---------------------------
EXTENDS Naturals, Sequences
VARIABLES pending, enabled, manual, request, protocol, phase, routed
vars == <<pending, enabled, manual, request, protocol, phase, routed>>
Kinds == {"plain", "checks", "named", "other"}
Input == <<request, "host", protocol>>

Init == /\ pending \in BOOLEAN /\ enabled \in BOOLEAN /\ manual \in BOOLEAN
        /\ request \in Kinds /\ protocol \in Kinds
        /\ phase = 0 /\ routed = {}
Route == /\ phase = 0
         /\ LET explicit == Head(Input) = "named"
                implicit == Head(Input) = "checks"
                eligible == IF pending THEN {"verification"} ELSE {}
            IN routed' = IF explicit /\ (enabled \/ manual) THEN {"verification"}
                         ELSE IF enabled /\ implicit THEN eligible ELSE {}
         /\ phase' = 1
         /\ UNCHANGED <<pending, enabled, manual, request, protocol>>
Replay == /\ phase = 1 /\ pending' \in BOOLEAN /\ protocol' \in Kinds
          /\ phase' = 0 /\ routed' = {}
          /\ UNCHANGED <<enabled, manual, request>>
Next == Route \/ Replay
Safe == /\ ((~pending /\ request # "named") => routed = {})
        /\ ((request = "plain" \/ request = "other") => routed = {})
        /\ (phase = 1 /\ request = "named" /\ (enabled \/ manual) => routed # {})
        /\ (phase = 1 /\ request = "checks" /\ enabled /\ pending => routed # {})
        /\ (~enabled /\ ~manual => routed = {})
=============================================================================
