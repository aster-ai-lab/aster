---------------------- MODULE RunFieldPublication ----------------------
EXTENDS Naturals, Sequences
\* Two protected streams may interleave fragments, barriers and cancellation.
\* A completed field is represented by its run id. A partial field has no
\* public representation. Sanitize is abstract, tested separately in Rust.
Runs == {1,2}
VARIABLES phase, pending, stored, sent
vars == <<phase, pending, stored, sent>>
Init ==
    /\ phase = [r \in Runs |-> "open"]
    /\ pending = [r \in Runs |-> <<>>]
    /\ stored = [r \in Runs |-> <<>>]
    /\ sent = [r \in Runs |-> <<>>]
Receive(r) ==
    /\ phase[r] = "open" /\ Len(pending[r]) < 2
    /\ pending' = [pending EXCEPT ![r] = Append(@,r)]
    /\ UNCHANGED <<phase, stored, sent>>
Finish(r) ==
    /\ phase[r] = "open" /\ Len(pending[r]) = 2
    /\ phase' = [phase EXCEPT ![r] = "stored"]
    /\ stored' = [stored EXCEPT ![r] = Append(@,pending[r])]
    /\ pending' = [pending EXCEPT ![r] = <<>>]
    /\ UNCHANGED sent
Publish(r) ==
    /\ phase[r] = "stored"
    /\ sent' = [sent EXCEPT ![r] = Append(@,Head(stored[r]))]
    /\ phase' = [phase EXCEPT ![r] = "closed"]
    /\ UNCHANGED <<pending, stored>>
Cancel(r) ==
    /\ phase[r] \in {"open","stored"}
    /\ phase' = [phase EXCEPT ![r] = "cancelled"]
    /\ pending' = [pending EXCEPT ![r] = <<>>]
    /\ UNCHANGED <<stored,sent>>
Next ==
    \/ \E r \in Runs : Receive(r) \/ Finish(r) \/ Publish(r) \/ Cancel(r)
    \/ (\A r \in Runs : phase[r] \in {"closed","cancelled"}) /\ UNCHANGED vars
Scoped == \A r \in Runs : stored[r] \in {<<>>, << <<r,r>> >>}
StoredBeforePublic == \A r \in Runs : sent[r] = <<>> \/ sent[r] = stored[r]
DeliveredOnce == \A r \in Runs : (phase[r] = "closed") <=> (Len(sent[r]) = 1)
NoPendingAfterClose == \A r \in Runs : phase[r] # "open" => pending[r] = <<>>
=============================================================================
