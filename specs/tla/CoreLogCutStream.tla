---- MODULE CoreLogCutStream ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* Two records with short symbolic fields. "hashed" is the ordered
\* input to SHA-256. The model does not represent the hash internals.
EXTENDS Naturals, Sequences
CONSTANT Capacity

Records == 1..2

\* anchor payloadSizes: crates/effect/src/fact.rs:16-16@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor withCause: crates/effect/src/fact.rs:15-15@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor record: crates/effect/src/fact.rs:60-60@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor field: model-only — next symbolic field to write from the record
\* anchor buffer: model-only — bytes queued in the simulated writer
\* anchor hashed: crates/effect/src/fact.rs:61-68@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor complete: model-only — the digest input is finalized
VARIABLES payloadSizes, withCause, record, field, buffer, hashed, complete
vars == <<payloadSizes, withCause, record, field, buffer, hashed, complete>>

Init == /\ payloadSizes \in [Records -> 1..4]
        /\ withCause \in [Records -> BOOLEAN]
        /\ record = 1
        /\ field = 1
        /\ buffer = <<>>
        /\ hashed = <<>>
        /\ complete = FALSE

SequenceToken(n) == IF n = 1 THEN "seq1" ELSE "seq2"
Cause(n) == IF withCause[n] THEN <<"cause">> ELSE <<>>
Payload(n) == [i \in 1..payloadSizes[n] |-> "payload"]
WholeRecord(n) ==
    <<SequenceToken(n), "kind", "key">> \o Cause(n) \o Payload(n) \o <<"separator">>
LegacyBytes == WholeRecord(1) \o WholeRecord(2)

Part ==
    CASE field = 1 -> <<SequenceToken(record)>>
      [] field = 2 -> <<"kind">>
      [] field = 3 -> <<"key">>
      [] field = 4 -> Cause(record)
      [] field = 5 -> Payload(record)
      [] OTHER -> <<"separator">>

\* anchor WritePart: crates/effect/src/fact.rs:60-67@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
WritePart ==
    /\ record \in Records
    /\ LET chunk == Part
           flush == Len(buffer) + Len(chunk) > Capacity
           input == IF flush THEN hashed \o buffer ELSE hashed
           pending == IF flush THEN <<>> ELSE buffer
       IN IF Len(chunk) >= Capacity
          THEN /\ hashed' = input \o chunk
               /\ buffer' = pending
          ELSE /\ hashed' = input
               /\ buffer' = pending \o chunk
    /\ record' = IF field = 6 THEN record + 1 ELSE record
    /\ field' = IF field = 6 THEN 1 ELSE field + 1
    /\ UNCHANGED <<payloadSizes, withCause, complete>>

\* anchor FinishDigest: crates/effect/src/fact.rs:68-68@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
FinishDigest ==
    /\ record = 3
    /\ ~complete
    /\ hashed' = hashed \o buffer
    /\ buffer' = <<>>
    /\ complete' = TRUE
    /\ UNCHANGED <<payloadSizes, withCause, record, field>>

\* anchor Done: model-only — allows the completed writer to idle
Done == /\ complete
        /\ UNCHANGED vars

Next == WritePart \/ FinishDigest \/ Done

BufferedBytesFollowLegacyFraming ==
    LET written == hashed \o buffer
    IN written = SubSeq(LegacyBytes, 1, Len(written))

CompletedDigestIncludesEveryByte ==
    complete => (hashed = LegacyBytes /\ buffer = <<>>)

BufferWithinCapacity == Len(buffer) <= Capacity
====
