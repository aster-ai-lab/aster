-------------------------- MODULE UsageReceipts --------------------------
EXTENDS Naturals, Sequences, FiniteSets

\* Each event represents a completed exchange. Zero is explicit, "none"
\* means absent, and "lost" means the entire receipt was unavailable.
Cases == {"lost", "none", "zero", "read", "write", "both"}
Read == {"zero", "read", "both"}
Write == {"zero", "write", "both"}
VARIABLES history, calls, measured, reads, writes, hits, created, epoch
vars == <<history, calls, measured, reads, writes, hits, created, epoch>>
Init == /\ history = <<>> /\ epoch = 0
        /\ calls = 0 /\ measured = 0 /\ reads = 0
        /\ writes = 0 /\ hits = 0 /\ created = 0
Bit(p) == IF p THEN 1 ELSE 0

Receive(c) ==
    /\ calls < 4
    /\ history' = Append(history, c)
    /\ calls' = calls + 1
    /\ measured' = measured + Bit(c # "lost")
    /\ reads' = reads + Bit(c \in Read)
    /\ writes' = writes + Bit(c \in Write)
    /\ hits' = hits + Bit(c \in {"read", "both"})
    /\ created' = created + Bit(c \in {"write", "both"})
    /\ UNCHANGED epoch

Resume == /\ epoch = 0 /\ calls > 0
          /\ epoch' = 1 /\ history' = <<>>
          /\ calls' = 0 /\ measured' = 0 /\ reads' = 0
          /\ writes' = 0 /\ hits' = 0 /\ created' = 0

Next == (\E c \in Cases : Receive(c)) \/ Resume
        \/ (epoch = 1 /\ calls = 4 /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
Count(S) == Cardinality({i \in DOMAIN history : history[i] \in S})
Conserved ==
    /\ calls = Len(history)
    /\ measured = calls - Count({"lost"})
    /\ reads = Count({"read"}) + Count({"both"}) + Count({"zero"})
    /\ writes = Count({"write"}) + Count({"both"}) + Count({"zero"})
    /\ hits = reads - Count({"zero"})
    /\ created = writes - Count({"zero"})
    /\ reads <= measured /\ writes <= measured
=============================================================================
