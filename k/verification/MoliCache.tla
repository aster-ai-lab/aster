----------------------------- MODULE MoliCache -----------------------------
EXTENDS Naturals
CONSTANT Writers
ASSUME 3 \notin Writers /\ 0 \notin Writers
VARIABLES phase, owner, image, receipt, damaged, accepted, verified
vars == <<phase, owner, image, receipt, damaged, accepted, verified>>

Init == /\ phase = [w \in Writers |-> "waiting"]
        /\ owner = 0 /\ image = 0 /\ receipt = 0
        /\ damaged = FALSE /\ accepted = {} /\ verified = {}

Acquire(w) == /\ phase[w] = "waiting" /\ owner = 0
              /\ owner' = w
              /\ phase' = [phase EXCEPT ![w] = "locked"]
              /\ UNCHANGED <<image, receipt, damaged, accepted, verified>>

Validate(w) == /\ owner = w /\ phase[w] = "locked"
               /\ verified' = verified \cup {w}
               /\ phase' = [phase EXCEPT ![w] = "pinned"]
               /\ UNCHANGED <<owner, image, receipt, damaged, accepted>>

Rename(w) == /\ owner = w /\ phase[w] = "pinned"
             /\ image' = w
             /\ phase' = [phase EXCEPT ![w] = "renamed"]
             /\ UNCHANGED <<owner, receipt, damaged, accepted, verified>>

Commit(w) == /\ owner = w /\ phase[w] = "renamed"
             /\ receipt' = w /\ owner' = 0
             /\ phase' = [phase EXCEPT ![w] = "finished"]
             /\ UNCHANGED <<image, damaged, accepted, verified>>

Abort(w) == /\ phase[w] # "finished"
            /\ owner' = IF owner = w THEN 0 ELSE owner
            /\ phase' = [phase EXCEPT ![w] = "finished"]
            /\ UNCHANGED <<image, receipt, damaged, accepted, verified>>

Step(w) == Acquire(w) \/ Validate(w) \/ Rename(w) \/ Commit(w) \/ Abort(w)
Damage == /\ ~damaged /\ image # 0
          /\ damaged' = TRUE /\ image' = 3
          /\ UNCHANGED <<owner, phase, receipt, accepted, verified>>

\* Receipt and image are digest identities at validation, not a guarantee
\* about a subsequent exec. The receipt directory is trusted.
Read == /\ receipt # 0 /\ receipt = image
        /\ accepted' = accepted \cup {<<image, receipt>>}
        /\ UNCHANGED <<phase, owner, receipt, image, damaged, verified>>
Done == \A w \in Writers : phase[w] = "finished"
Next == (\E w \in Writers : Step(w)) \/ Damage \/ Read \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ (\A w \in Writers : WF_vars(Step(w)))
Exclusion == {w \in Writers : phase[w] \in {"locked", "pinned", "renamed"}}
               = IF owner = 0 THEN {} ELSE {owner}
Pinned == /\ accepted \subseteq {<<v,v>> : v \in verified} /\ verified \subseteq Writers
          /\ receipt \in verified \cup {0}
          /\ image \in verified \cup {0, 3}
Progress == <>Done
============================================================================
