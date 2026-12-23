-------------------------- MODULE DesktopOfficeContext --------------------------
EXTENDS Naturals

\* Two open documents. Blocked represents a closed, read-only or out-of-scope
\* document. Stale means the live editor no longer matches its review snapshot.
Docs == {1, 2}
VARIABLES active, delivery, phase, blocked, scope, selected, stale, applied
vars == <<active, delivery, phase, blocked, scope, selected, stale, applied>>

Init == /\ active \in Docs
        /\ delivery \in {"pending", "history"}
        /\ phase = "idle"
        /\ blocked \in SUBSET Docs
        /\ scope = {} /\ selected = {} /\ stale = {} /\ applied = {}

\* Only a new verified result is eligible. User navigation consumes eligibility.
Finish(d, ok) ==
  /\ delivery \in {"pending", "history", "interrupted"}
  /\ delivery' = "done"
  /\ active' = IF ok /\ delivery = "pending" THEN d ELSE active
  /\ UNCHANGED <<phase, blocked, scope, selected, stale, applied>>

Navigate(d) ==
  /\ active' = d
  /\ delivery' = IF delivery = "pending" THEN "interrupted" ELSE delivery
  /\ UNCHANGED <<phase, blocked, scope, selected, stale, applied>>

\* Explicitly add open documents. Staging from chat does not send.
Stage(batch) ==
  /\ phase = "idle" /\ active \in batch /\ batch \cap blocked = {}
  /\ phase' = "preview" /\ scope' = batch
  /\ UNCHANGED <<active, delivery, blocked, selected, stale, applied>>

Send ==
  /\ phase = "preview"
  /\ phase' = "sent"
  /\ UNCHANGED <<active, delivery, blocked, scope, selected, stale, applied>>

Reply(valid) ==
  /\ phase = "sent"
  /\ phase' = IF valid THEN "review" ELSE "rejected"
  /\ selected' = IF valid THEN scope ELSE {}
  /\ UNCHANGED <<active, delivery, blocked, scope, stale, applied>>

Choose(subset) ==
  /\ phase = "review" /\ subset \subseteq scope /\ selected' = subset
  /\ UNCHANGED <<active, delivery, phase, blocked, scope, stale, applied>>

Invalidate(d, closed) ==
  /\ phase \in {"preview", "sent", "review"}
  /\ stale' = stale \cup {d}
  /\ blocked' = IF closed THEN blocked \cup {d} ELSE blocked
  /\ UNCHANGED <<active, delivery, phase, scope, selected, applied>>

Apply ==
  /\ phase = "review" /\ selected # {}
  /\ LET fresh == selected \cap (stale \cup blocked) = {}
     IN /\ phase' = IF fresh THEN "applied" ELSE "conflict"
        /\ applied' = IF fresh THEN selected ELSE {}
  /\ UNCHANGED <<active, delivery, blocked, scope, selected, stale>>

Cancel ==
  /\ phase \in {"preview", "sent", "review"} /\ phase' = "cancelled"
  /\ UNCHANGED <<active, delivery, blocked, scope, selected, stale, applied>>

Next == (\E d \in Docs: Navigate(d) \/ (\E b \in BOOLEAN: Finish(d,b) \/ Invalidate(d,b)))
        \/ (\E batch \in SUBSET Docs: Stage(batch) \/ Choose(batch))
        \/ Send \/ (\E b \in BOOLEAN: Reply(b)) \/ Apply \/ Cancel

Scoped == selected \subseteq scope /\ scope \subseteq Docs
AllReviewed == IF phase = "applied" THEN applied = selected /\ applied # {} ELSE applied = {}
NoOverwrite == applied \cap (stale \cup blocked) = {}
NoRefocus == [][(delivery \in {"history", "interrupted"} /\ delivery' = "done") => active' = active]_vars
OnlyOnReview == [][(applied' # applied) => (phase = "review" /\ applied' = selected)]_vars
Confirmed == [][(phase # "sent" /\ phase' = "sent") => phase = "preview"]_vars
BoundScope == [][phase # "idle" => scope' = scope]_vars
=============================================================================
