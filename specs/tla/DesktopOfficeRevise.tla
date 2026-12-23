---------------------- MODULE DesktopOfficeRevise ----------------------
EXTENDS Naturals
\* Start after a valid reply. The visible suggestion and its selection
\* must survive a failed revision but cannot be applied during a new turn.
VARIABLES phase, seq, shown, active, picked, prior, stale, content, committed
vars == <<phase, seq, shown, active, picked, prior, stale, content, committed>>
Targets == {1,2}
Init == /\ phase = "review" /\ seq = 1 /\ shown = 1 /\ active = 0
        /\ content = "model" /\ picked = Targets /\ prior = {} /\ stale = FALSE /\ committed = {}
Choose == /\ phase = "review" /\ picked' \in SUBSET Targets
          /\ UNCHANGED <<phase,seq,shown,active,prior,stale,content,committed>>
Revise == /\ phase = "review" /\ phase' = "draft" /\ prior' = picked
          /\ UNCHANGED <<seq,shown,active,picked,stale,content,committed>>
Back == /\ phase = "draft" /\ phase' = "review" /\ prior' = {}
        /\ UNCHANGED <<seq,shown,active,picked,stale,content,committed>>
Send == /\ phase = "draft" /\ seq < 4 /\ seq' = seq+1 /\ active' = seq'
        /\ phase' = "pending" /\ UNCHANGED <<shown,picked,prior,stale,content,committed>>
Reject == /\ phase = "pending" /\ phase' = "draft" /\ active' = 0
          /\ UNCHANGED <<seq,shown,picked,prior,stale,content,committed>>
Reply(id) == /\ phase = "pending" /\ id = active
             /\ shown' = id /\ active' = 0 /\ phase' = "review"
             /\ content' = "model" /\ picked' = Targets /\ prior' = {}
             /\ UNCHANGED <<seq,stale,committed>>
Intervene == /\ phase # "closed" /\ stale' = TRUE
             /\ UNCHANGED <<phase,seq,shown,active,picked,prior,content,committed>>
Leave == /\ phase' = "closed" /\ active' = 0
         /\ UNCHANGED <<seq,shown,picked,prior,stale,content,committed>>
Apply == /\ phase = "review" /\ ~stale /\ picked # {}
         /\ committed' = {<<shown,t,content>> : t \in picked} /\ phase' = "closed"
         /\ UNCHANGED <<seq,shown,active,picked,prior,stale,content>>
Adjust == /\ phase = "review" /\ phase' = "editing"
          /\ UNCHANGED <<seq,shown,active,picked,prior,stale,content,committed>>
ReviewEdit == /\ phase = "editing" /\ phase' = "review"
              /\ content' \in {content, "human"}
              /\ UNCHANGED <<seq,shown,active,picked,prior,stale,committed>>
Next == Adjust \/ ReviewEdit \/ Choose \/ Revise \/ Back \/ Send \/ Reject \/ Intervene \/ Leave
        \/ Apply \/ (\E id \in 1..seq: Reply(id))
Preserved == phase \in {"draft","pending"} => picked = prior
Bound == (phase = "pending" => active = seq /\ active > shown) /\ shown \in 1..seq
CanReturn == phase = "draft" => ENABLED Back
LateIgnored == \A id \in 1..seq: id # active => ~ENABLED Reply(id)
Authorized == committed # {} =>
  (phase = "closed" /\ ~stale /\ committed = {<<shown,t,content>> : t \in picked})
OnlyReviewed == [][(committed' # committed => phase = "review" /\ picked # {}
  /\ committed' = {<<shown,t,content>> : t \in picked})]_vars
LocalEdits == [][(phase = "editing" => UNCHANGED <<seq,shown,picked,committed>>)]_vars
OnlyNewReply == [][(shown' # shown => phase = "pending" /\ shown' = active
  /\ picked' = Targets /\ stale' = stale /\ content' = "model")]_vars
=============================================================================
