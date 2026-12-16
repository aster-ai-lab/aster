---------------------------- MODULE DesktopStream ----------------------------
EXTENDS Naturals, Sequences
\* One contiguous run of deltas for one message. Sequence numbers stand for
\* unique payloads. A control event ends the run and forces a synchronous flush.
VARIABLES received, batch, store, visible, done
vars == <<received, batch, store, visible, done>>
Prefix(n) == [i \in 1..n |-> i]
Limit == 8

Init == /\ received = 0 /\ batch = <<>> /\ store = <<>>
        /\ visible = <<>> /\ done = FALSE

Receive == /\ ~done /\ received < Limit
           /\ received' = received + 1
           /\ batch' = Append(batch, received')
           /\ UNCHANGED <<store, visible, done>>

Snapshot == /\ ~done
            /\ \E k \in (Len(store)+1)..received : store' = Prefix(k)
            /\ UNCHANGED <<received, batch, visible, done>>

Publish == LET skip == Len(batch) + Len(store) - received
           IN store \o SubSeq(batch, skip + 1, Len(batch))

Frame == /\ ~done /\ (batch # <<>> \/ visible # store)
         /\ store' = Publish /\ batch' = <<>>
         /\ \E k \in Len(visible)..Len(store') : visible' = SubSeq(store', 1, k)
         /\ UNCHANGED <<received, done>>

Finish == /\ ~done /\ store' = Publish /\ visible' = store'
          /\ batch' = <<>> /\ done' = TRUE /\ UNCHANGED received

Next == Receive \/ Snapshot \/ Frame \/ Finish \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Finish)
Safe == /\ Len(visible) <= Len(store) /\ Len(store) <= received
        /\ store = Prefix(Len(store)) /\ visible = Prefix(Len(visible))
        /\ done => (visible = Prefix(received) /\ batch = <<>>)
Monotone == [][Len(visible') >= Len(visible)]_vars
CaughtUp == [](received > Len(visible) => <>(Len(visible) = received))
=============================================================================
