--------------------- MODULE DesktopSpiritHandoff ---------------------
EXTENDS Naturals
\* Two identities and three revisions allow a transfer out and back.
VARIABLES owner, target, rev, draft, phase, enabled, history, archived
vars == <<owner, target, rev, draft, phase, enabled, history, archived>>
Current == <<owner,target,rev>>
Init ==
  /\ owner = 1 /\ target = 2 /\ rev = 1 /\ draft = <<>>
  /\ phase = "planned" /\ enabled = TRUE /\ history = FALSE /\ archived = FALSE
Preview ==
  /\ enabled /\ phase = "planned" /\ draft = <<>>
  /\ draft' = Current
  /\ UNCHANGED <<owner,target,rev,phase,enabled,history,archived>>
Discard ==
  /\ draft # <<>> /\ draft' = <<>>
  /\ UNCHANGED <<owner,target,rev,phase,enabled,history,archived>>
Toggle ==
  /\ enabled' = ~enabled
  /\ UNCHANGED <<owner,target,rev,draft,phase,history,archived>>
Send ==
  /\ enabled /\ draft = Current /\ phase = "planned"
  /\ draft' = <<>> /\ phase' = "working"
  /\ UNCHANGED <<owner,target,rev,enabled,history,archived>>
Handoff ==
  /\ phase \in {"planned","review"} /\ rev < 3
  /\ owner' \in 1..2 /\ target' \in 1..2 /\ rev' = rev + 1
  /\ history' = (history \/ phase = "review")
  /\ phase' = "planned" /\ archived' = FALSE
  /\ UNCHANGED <<draft,enabled>>
Finish ==
  /\ phase = "working" /\ phase' = "review"
  /\ UNCHANGED <<owner,target,rev,draft,enabled,history,archived>>
Archive ==
  /\ phase \in {"working","review"} /\ archived' = TRUE /\ phase' = "review"
  /\ UNCHANGED <<owner,target,rev,draft,enabled,history>>
Close ==
  /\ phase \in {"planned","review"} /\ phase' = "closed"
  /\ UNCHANGED <<owner,target,rev,draft,enabled,history,archived>>
Remove ==
  /\ phase = "closed" /\ phase' = "removed"
  /\ UNCHANGED <<owner,target,rev,draft,enabled,history,archived>>
Next == Preview \/ Discard \/ Toggle \/ Send \/ Handoff \/ Finish \/ Archive \/ Close \/ Remove
Spec == Init /\ [][Next]_vars
Safe == /\ (archived => phase # "working")
        /\ (phase = "working" => draft = <<>>)
SendCurrent == [][(phase # "working" /\ phase' = "working") =>
  (enabled /\ draft = Current /\ phase = "planned")]_vars
KeepHistory == [][(phase = "review" /\ target' # target) => history']_vars
OnlyClosed == [][(phase' = "removed" /\ phase # "removed") => phase = "closed"]_vars
=======================================================================
