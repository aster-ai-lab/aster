---- MODULE AcpToolReplay ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* One replay entry with up to three calls and three results. A result
\* index represents its complete output and status. Zero means no result.
EXTENDS Naturals, Sequences
CONSTANT KeyCount

Keys == 1..KeyCount
Inputs == UNION { [1..length -> Keys] : length \in 0..3 }

\* anchor calls: crates/code/acp/src/agent/extensions.rs:90-95@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor results: crates/code/acp/src/agent/extensions.rs:90-94@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor indexed: model-only — number of results ingested in result order
\* anchor emitted: model-only — number of calls emitted in call order
\* anchor slots: crates/code/acp/src/agent/extensions.rs:114-120@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor delivered: crates/code/acp/src/agent/extensions.rs:135-153@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
VARIABLES calls, results, indexed, emitted, slots, delivered
vars == <<calls, results, indexed, emitted, slots, delivered>>

Init == /\ calls \in Inputs
        /\ results \in Inputs
        /\ indexed = 0
        /\ emitted = 0
        /\ slots = [key \in Keys |-> 0]
        /\ delivered = <<>>

FirstResult(key, count) ==
    LET matches == {i \in 1..count : results[i] = key}
    IN IF matches = {} THEN 0
       ELSE CHOOSE i \in matches: \A j \in matches: i <= j

LastCall(key) ==
    CHOOSE i \in DOMAIN calls:
        calls[i] = key /\ \A j \in DOMAIN calls: calls[j] = key => j <= i

\* anchor IndexResult: crates/code/acp/src/agent/extensions.rs:114-120@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
IndexResult ==
    /\ indexed < Len(results)
    /\ LET next == indexed + 1
           key == results[next]
       IN /\ indexed' = next
          /\ slots' = IF slots[key] = 0 THEN [slots EXCEPT ![key] = next] ELSE slots
    /\ UNCHANGED <<calls, results, emitted, delivered>>

\* anchor EmitCall: crates/code/acp/src/agent/extensions.rs:130-153@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
EmitCall ==
    /\ indexed = Len(results)
    /\ emitted < Len(calls)
    /\ LET next == emitted + 1
           key == calls[next]
       IN /\ emitted' = next
          /\ delivered' = Append(delivered, slots[key])
          /\ slots' = IF next = LastCall(key) THEN [slots EXCEPT ![key] = 0] ELSE slots
    /\ UNCHANGED <<calls, results, indexed>>

\* anchor Done: model-only — allows a completed replay to idle
Done == /\ indexed = Len(results)
        /\ emitted = Len(calls)
        /\ UNCHANGED vars

Next == IndexResult \/ EmitCall \/ Done

IndexedResultsRetainFirstMatch ==
    emitted = 0 => \A key \in Keys: slots[key] = FirstResult(key, indexed)

PendingCallsRetainTheirOutput ==
    indexed = Len(results) =>
        \A i \in (emitted + 1)..Len(calls):
            slots[calls[i]] = FirstResult(calls[i], Len(results))

DeliveredResultsFollowCallOrder ==
    /\ Len(delivered) = emitted
    /\ \A i \in DOMAIN delivered: delivered[i] = FirstResult(calls[i], Len(results))
====
