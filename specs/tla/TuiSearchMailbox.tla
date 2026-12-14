---- MODULE TuiSearchMailbox ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* The anchors identify the previous search flow. Submit and Notify model
\* the working tree's separate pending-request swap and wake-channel send.
\* Generations stand for immutable pairs of a query and its corpus.
\* Finish models the last cancellation check. A successful scan can still
\* race with a new submission before Publish; ApplyResult validates it again.
EXTENDS Naturals, Sequences
CONSTANT Bound

\* anchor issued: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:323-336@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor pending: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:138-151@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor wake: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:204-217@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor needsWake: model-only — UI step between replacing pending work and notifying the worker
\* anchor claimed: model-only — worker step between receiving a wake and taking work
\* anchor active: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:221-238@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor finished: model-only — a scan has passed its last cancellation check and has still to publish
\* anchor published: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:239-243@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor accepted: model-only — result generation and UI generation observed by the most recent successful poll
\* anchor closed: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:255-259@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
VARIABLES issued, pending, wake, needsWake, claimed, active, finished, published, accepted, closed

vars == <<issued, pending, wake, needsWake, claimed, active, finished, published, accepted, closed>>
Empty == <<>>

Init ==
    /\ issued = 0
    /\ pending = Empty
    /\ wake = FALSE
    /\ needsWake = FALSE
    /\ claimed = FALSE
    /\ active = 0
    /\ finished = FALSE
    /\ published = 0
    /\ accepted = <<0, 0>>
    /\ closed = FALSE

\* anchor Submit: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:327-336@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Submit ==
    /\ ~closed /\ ~needsWake /\ issued < Bound
    /\ issued' = issued + 1
    /\ pending' = <<issued + 1>>
    /\ needsWake' = TRUE
    /\ UNCHANGED <<wake, claimed, active, finished, published, accepted, closed>>

\* anchor Notify: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:332-339@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Notify ==
    /\ needsWake
    /\ wake' = TRUE
    /\ needsWake' = FALSE
    /\ UNCHANGED <<issued, pending, claimed, active, finished, published, accepted, closed>>

\* anchor Receive: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:212-217@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Receive ==
    /\ wake /\ ~claimed /\ active = 0
    /\ wake' = FALSE
    /\ claimed' = TRUE
    /\ UNCHANGED <<issued, pending, needsWake, active, finished, published, accepted, closed>>

\* anchor Take: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:216-229@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Take ==
    /\ claimed
    /\ claimed' = FALSE
    /\ active' = IF Len(pending) > 0 THEN Head(pending) ELSE 0
    /\ pending' = IF Len(pending) > 0 THEN Tail(pending) ELSE Empty
    /\ UNCHANGED <<issued, wake, needsWake, finished, published, accepted, closed>>

\* anchor Cancel: model-only — a scan checkpoint observes a newer generation or a closed mailbox
Cancel ==
    /\ active > 0 /\ ~finished /\ (closed \/ active # issued)
    /\ active' = 0
    /\ UNCHANGED <<issued, pending, wake, needsWake, claimed, finished, published, accepted, closed>>

\* anchor Finish: model-only — the final scan checkpoint still observes the request as current
Finish ==
    /\ active > 0 /\ ~finished /\ ~closed /\ active = issued
    /\ finished' = TRUE
    /\ UNCHANGED <<issued, pending, wake, needsWake, claimed, active, published, accepted, closed>>

\* anchor Publish: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:231-243@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Publish ==
    /\ active > 0 /\ finished
    /\ published' = active
    /\ active' = 0
    /\ finished' = FALSE
    /\ UNCHANGED <<issued, pending, wake, needsWake, claimed, accepted, closed>>

\* anchor ApplyResult: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:374-392@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
ApplyResult ==
    /\ ~closed /\ ~needsWake
    /\ published > 0 /\ accepted[1] # published
    /\ published = issued
    /\ accepted' = <<published, issued>>
    /\ UNCHANGED <<issued, pending, wake, needsWake, claimed, active, finished, published, closed>>

\* anchor Close: crates/terminal/crates/codegen/aster-pager/src/scrollback/search.rs:255-259@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Close ==
    /\ ~closed /\ ~needsWake
    /\ closed' = TRUE
    /\ pending' = Empty
    /\ UNCHANGED <<issued, wake, needsWake, claimed, active, finished, published, accepted>>

\* anchor Done: model-only — closed session or completed finite input script, with no worker work left
Done ==
    /\ pending = Empty /\ active = 0 /\ ~claimed /\ ~wake /\ ~needsWake
    /\ (closed \/ (issued = Bound /\ accepted[1] = issued))
    /\ UNCHANGED vars

Next == Submit \/ Notify \/ Receive \/ Take \/ Cancel \/ Finish \/ Publish \/ ApplyResult \/ Close \/ Done

OnePendingRequest == Len(pending) <= 1
PendingRequestHasWake == closed \/ Len(pending) = 0 \/ needsWake \/ wake \/ claimed
AppliedResultWasCurrent == accepted[1] = accepted[2]
ClosedMailboxIsEmpty == closed => pending = Empty
====
