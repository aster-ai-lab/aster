---- MODULE CoreFactAppend ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* One log and serialized appends of up to two admitted facts at a time.
\* Record order represents the increasing sequence numbers. The two values
\* distinguish exact retries from a reused key with a changed fact.
EXTENDS Naturals, Sequences
CONSTANT Capacity

Keys == 1..(Capacity + 1)
Rows == [key : Keys, value : 1..2]
Batches == UNION { [1..length -> Rows] : length \in 0..2 }

\* anchor journal: crates/effect/src/log.rs:695-705@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor previous: model-only — immutable input log for the latest append
\* anchor lastBatch: crates/effect/src/log.rs:34-38@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor outcome: model-only — distinguishes successful growth, retry, and refusal
VARIABLES journal, previous, lastBatch, outcome

Init == /\ journal = <<>>
        /\ previous = <<>>
        /\ lastBatch = <<>>
        /\ outcome = "initial"

UniqueKeys(log) ==
    \A i, j \in DOMAIN log: i # j => log[i].key # log[j].key

SameRow(log, row) == \E i \in DOMAIN log: log[i] = row
ExactRetry(log, batch) == \A i \in DOMAIN batch: SameRow(log, batch[i])
Overlap(log, batch) ==
    \E i \in DOMAIN log, j \in DOMAIN batch: log[i].key = batch[j].key

\* anchor Decide: crates/effect/src/log.rs:39-77@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor Decide: crates/effect/src/log.rs:704-706@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Decide(log, batch) ==
    IF ~UniqueKeys(batch) THEN "conflict"
    ELSE IF ExactRetry(log, batch) THEN "retry"
    ELSE IF Overlap(log, batch) THEN "conflict"
    ELSE IF Len(log) + Len(batch) > Capacity THEN "limit"
    ELSE "added"

\* anchor AppendBatch: crates/effect/src/log.rs:700-711@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor AppendBatch: crates/effect/src/log.rs:723-735@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
AppendBatch ==
    \E batch \in Batches:
        /\ previous' = journal
        /\ lastBatch' = batch
        /\ LET verdict == Decide(journal, batch)
           IN /\ outcome' = verdict
              /\ journal' = IF verdict = "added" THEN journal \o batch ELSE journal

Next == AppendBatch

MixedOrConflictingBatchIsRefused ==
    (Overlap(previous, lastBatch) /\ ~ExactRetry(previous, lastBatch)) =>
        outcome = "conflict" /\ journal = previous

ExactRetryKeepsCommittedFacts ==
    (outcome # "initial" /\ UniqueKeys(lastBatch) /\ ExactRetry(previous, lastBatch)) =>
        outcome = "retry" /\ journal = previous

SuccessfulBatchKeepsOrder ==
    outcome = "added" =>
        /\ Len(journal) = Len(previous) + Len(lastBatch)
        /\ SubSeq(journal, 1, Len(previous)) = previous
        /\ \A i \in DOMAIN lastBatch: journal[Len(previous) + i] = lastBatch[i]

RefusalKeepsCommittedFacts ==
    outcome \in {"conflict", "limit"} => journal = previous

JournalWithinLimits == UniqueKeys(journal) /\ Len(journal) <= Capacity
====
