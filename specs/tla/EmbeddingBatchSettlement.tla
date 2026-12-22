-------------------- MODULE EmbeddingBatchSettlement --------------------
EXTENDS Naturals, Sequences
\* Two batches, one retry per batch. Each item represents a vector by input ID.
\* Shape and model revision are abstracted to a single validation bit.
VARIABLES phase, batch, attempt, staged, output, cancelled
vars == <<phase,batch,attempt,staged,output,cancelled>>
Init ==
    /\ phase = "calling" /\ batch = 1 /\ attempt = 1
    /\ staged = <<>> /\ output = <<>> /\ cancelled = {}
First == 2 * batch - 1
Second == 2 * batch
Reply(ids, valid) ==
    /\ phase = "calling"
    /\ IF valid /\ {ids[1],ids[2]} = {First,Second}
       THEN /\ LET ordered == IF ids[1] = First THEN ids ELSE <<ids[2],ids[1]>>
               IN staged' = staged \o ordered
            /\ phase' = IF batch = 1 THEN "calling" ELSE "success"
            /\ output' = IF batch = 1 THEN <<>> ELSE staged'
            /\ batch' = batch + 1 /\ attempt' = 1
       ELSE /\ phase' = "invalid" /\ UNCHANGED <<batch,attempt,staged,output>>
    /\ UNCHANGED cancelled
Stop(reason) ==
    /\ phase = "calling"
    /\ cancelled' = cancelled \cup {<<batch,attempt>>}
    /\ IF reason = "timeout" /\ attempt = 1
       THEN /\ phase' = "calling" /\ attempt' = 2
       ELSE /\ phase' = reason /\ UNCHANGED attempt
    /\ UNCHANGED <<batch,staged,output>>
Next ==
    \/ \E ids \in [1..2 -> 1..4], valid \in BOOLEAN : Reply(ids,valid)
    \/ Stop("timeout") \/ Stop("cancel")
    \/ phase # "calling" /\ UNCHANGED vars
Atomic == IF phase = "success" THEN output = <<1,2,3,4>> ELSE output = <<>>
Bounded == batch \in 1..3 /\ attempt \in 1..2 /\ Len(staged) = (batch-1)*2
RetryAfterCancel == (attempt = 2 => <<batch,1>> \in cancelled)
    /\ (phase = "calling" => <<batch,attempt>> \notin cancelled)
=============================================================================
