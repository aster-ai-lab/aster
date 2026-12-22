---------------------- MODULE TerminalFormSubmission ----------------------
EXTENDS Naturals
\* Text is initially populated. A cleared optional draft is absent on the
\* elicitation wire. A response can race a timeout or arrive for another id.
VARIABLES phase, draft, wire, result, outcome, owner, accepted
vars == <<phase,draft,wire,result,outcome,owner,accepted>>
Init ==
    /\ phase = "editing" /\ draft = "initial" /\ wire = "absent"
    /\ result = "none" /\ outcome = "pending" /\ owner = 1 /\ accepted = 0
Edit ==
    /\ phase = "editing" /\ draft' \in {"initial","edited","empty"}
    /\ UNCHANGED <<phase,wire,result,outcome,owner,accepted>>
Reply ==
    /\ phase = "editing" /\ phase' = "reply" /\ owner' \in {1,2}
    /\ outcome' \in {"values","cancel","decline","invalid"}
    /\ wire' = IF draft = "empty" THEN "absent" ELSE draft
    /\ UNCHANGED <<draft,result,accepted>>
Timeout ==
    /\ phase # "done" /\ phase' = "done" /\ outcome' = "timeout"
    /\ UNCHANGED <<draft,wire,result,owner,accepted>>
Receive ==
    /\ phase = "reply" /\ phase' = "done"
    /\ IF owner = 1 /\ outcome = "values"
       THEN /\ result' = IF wire = "absent" THEN "empty" ELSE wire
            /\ accepted' = accepted + 1
       ELSE UNCHANGED <<result,accepted>>
    /\ UNCHANGED <<draft,wire,outcome,owner>>
Next == Edit \/ Reply \/ Timeout \/ Receive \/ (phase = "done" /\ UNCHANGED vars)
NoSpuriousSubmit == (result # "none") => (owner = 1 /\ outcome = "values" /\ phase = "done")
NoLostEdit == (phase = "done" /\ outcome = "values" /\ owner = 1) => result = draft
AtMostOnce == accepted \in 0..1 /\ (accepted = 1 <=> result # "none")
=============================================================================
