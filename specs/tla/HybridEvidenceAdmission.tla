---------------------- MODULE HybridEvidenceAdmission ----------------------
EXTENDS Naturals
\* A catalog may advance before either provider returns or during reranking.
\* A preview observes current evidence but must never authorize completion.
Channels == {"symbol","lexical","semantic"}
VARIABLES live, symbol, stale, vector, stage, ranks, preview, proof
vars == <<live, symbol, stale, vector, stage, ranks, preview, proof>>
Init ==
    /\ live = 1 /\ symbol \in 0..2 /\ stale \in BOOLEAN /\ vector \in 0..2
    /\ stage = "query" /\ ranks = {} /\ preview = 0 /\ proof = 0
Advance ==
    /\ stage # "done" /\ live = 1 /\ live' = 2
    /\ UNCHANGED <<stage, symbol, stale, vector, ranks, preview, proof>>
Fuse ==
    /\ stage = "query"
    /\ ranks' = {"lexical"} \cup (IF symbol = 1 /\ ~stale THEN {"symbol"} ELSE {})
                           \cup (IF vector = 1 THEN {"semantic"} ELSE {})
    /\ stage' = "ranked" /\ preview' = live
    /\ UNCHANGED <<live, symbol, stale, vector, proof>>
Commit ==
    /\ stage = "ranked" /\ stage' = "done"
    /\ ranks' = IF live = 1 THEN ranks ELSE {}
    /\ proof' \in {0,live}
    /\ UNCHANGED <<live, symbol, stale, vector, preview>>
Next == Advance \/ Fuse \/ Commit \/ (stage = "done" /\ UNCHANGED vars)
Fresh == stage = "done" =>
    /\ ("symbol" \in ranks => symbol = live /\ ~stale)
    /\ ("semantic" \in ranks => vector = live)
    /\ (live # 1 => ranks = {})
    /\ (live = 1 => "lexical" \in ranks)
PreviewIsNotProof == (stage # "done" => proof = 0) /\ proof \in {0,live}
=============================================================================
