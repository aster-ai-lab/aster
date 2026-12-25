---------------------------- MODULE ScopeTree ----------------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC

\* Bounded fact-log-driven subtask scope tree with LIFO right-edge folding,
\* kernel-bound effect digests, fail-closed unsafe-obligation guards,
\* compaction lineage barriers, and crash-replay equivalence.
CONSTANTS MaxDepth, MaxNodes, MaxCompactions, MaxCrashes, CheckUnsafeOnClose

Ids == 1..MaxNodes

VARIABLES mode, nextId, status, parent, edge, changed,
          unsafeRaised, unsafeSettled, closedDigest,
          durableLog, vStack, vCompiled, compacted, crashes, crashed, prefixOk

vars == <<mode, nextId, status, parent, edge, changed,
          unsafeRaised, unsafeSettled, closedDigest,
          durableLog, vStack, vCompiled, compacted, crashes, crashed, prefixOk>>

UnsafePending == unsafeRaised \ unsafeSettled
Top(s) == s[Len(s)]
Pop(s) == IF Len(s) <= 1 THEN <<>> ELSE SubSeq(s, 1, Len(s) - 1)
PrefixOf(seq, n) == IF n <= 0 THEN <<>> ELSE SubSeq(seq, 1, n)

\* Pure fold over the durable append-only event log: returns [stack, compiled, edges].
RECURSIVE FoldStep(_, _, _, _, _)
FoldStep(log, idx, st, comp, ed) ==
    IF idx > Len(log) THEN [stack |-> st, compiled |-> comp, edges |-> ed]
    ELSE LET ev == log[idx]
             kind == ev[1]
         IN IF kind = "open" THEN
                LET id == ev[2]
                    e == Len(comp)
                IN FoldStep(log, idx + 1, Append(st, id), Append(comp, <<"open", id>>), [ed EXCEPT ![id] = e])
            ELSE IF kind = "work" THEN
                LET id == ev[2]
                IN FoldStep(log, idx + 1, st, Append(comp, <<"work", id>>), ed)
            ELSE IF kind = "close" THEN
                LET id == ev[2]
                    dig == ev[3]
                    e == ed[id]
                IN FoldStep(log, idx + 1, Pop(st), Append(PrefixOf(comp, e), <<"folded", id, dig>>), ed)
            ELSE IF kind = "next" THEN
                LET oldId == ev[2]
                    dig == ev[3]
                    newId == ev[4]
                    e == ed[oldId]
                    folded == Append(PrefixOf(comp, e), <<"folded", oldId, dig>>)
                    newEdge == Len(folded)
                IN FoldStep(log, idx + 1, Append(Pop(st), newId), Append(folded, <<"open", newId>>), [ed EXCEPT ![newId] = newEdge])
            ELSE \* "compact" barrier preserves stack lineage and compiled slots
                FoldStep(log, idx + 1, st, comp, ed)

FoldLog(log) == FoldStep(log, 1, <<>>, <<>>, [i \in Ids |-> 0])

Init ==
    /\ mode \in {"default", "plan"}
    /\ nextId = 1
    /\ status = [i \in Ids |-> "unused"]
    /\ parent = [i \in Ids |-> 0]
    /\ edge = [i \in Ids |-> 0]
    /\ changed = {}
    /\ unsafeRaised = {}
    /\ unsafeSettled = {}
    /\ closedDigest = [i \in Ids |-> "none"]
    /\ durableLog = <<>>
    /\ vStack = <<>>
    /\ vCompiled = <<>>
    /\ compacted = 0
    /\ crashes = 0
    /\ crashed = FALSE
    /\ prefixOk = TRUE

Open ==
    /\ ~crashed
    /\ mode # "plan"
    /\ Len(vStack) < MaxDepth
    /\ nextId <= MaxNodes
    /\ LET id == nextId
           p == IF Len(vStack) = 0 THEN 0 ELSE Top(vStack)
           e == Len(vCompiled)
           nextComp == Append(vCompiled, <<"open", id>>)
       IN /\ nextId' = nextId + 1
          /\ status' = [status EXCEPT ![id] = "open"]
          /\ parent' = [parent EXCEPT ![id] = p]
          /\ edge' = [edge EXCEPT ![id] = e]
          /\ durableLog' = Append(durableLog, <<"open", id>>)
          /\ vStack' = Append(vStack, id)
          /\ vCompiled' = nextComp
          /\ prefixOk' = (prefixOk /\ PrefixOf(nextComp, e) = PrefixOf(vCompiled, e))
    /\ UNCHANGED <<mode, changed, unsafeRaised, unsafeSettled, closedDigest,
                   compacted, crashes, crashed>>

Mutate ==
    /\ ~crashed
    /\ mode # "plan"
    /\ Len(vStack) > 0
    /\ LET id == Top(vStack)
           e == edge[id]
           nextComp == Append(vCompiled, <<"work", id>>)
       IN /\ id \notin changed
          /\ changed' = changed \cup {id}
          /\ durableLog' = Append(durableLog, <<"work", id>>)
          /\ vCompiled' = nextComp
          /\ prefixOk' = (prefixOk /\ PrefixOf(nextComp, e) = PrefixOf(vCompiled, e))
    /\ UNCHANGED <<mode, nextId, status, parent, edge, unsafeRaised, unsafeSettled,
                   closedDigest, vStack, compacted, crashes, crashed>>

RaiseUnsafe ==
    /\ ~crashed
    /\ mode # "plan"
    /\ Len(vStack) > 0
    /\ LET id == Top(vStack)
       IN /\ id \notin unsafeRaised
          /\ unsafeRaised' = unsafeRaised \cup {id}
    /\ UNCHANGED <<mode, nextId, status, parent, edge, changed, unsafeSettled,
                   closedDigest, durableLog, vStack, vCompiled, compacted,
                   crashes, crashed, prefixOk>>

SettleUnsafe ==
    /\ ~crashed
    /\ Len(vStack) > 0
    /\ LET id == Top(vStack)
       IN /\ id \in UnsafePending
          /\ unsafeSettled' = unsafeSettled \cup {id}
    /\ UNCHANGED <<mode, nextId, status, parent, edge, changed, unsafeRaised,
                   closedDigest, durableLog, vStack, vCompiled, compacted,
                   crashes, crashed, prefixOk>>

Close ==
    /\ ~crashed
    /\ mode # "plan"
    /\ Len(vStack) > 0
    /\ LET id == Top(vStack)
           e == edge[id]
           dig == IF id \in changed THEN "bound" ELSE "empty"
           nextComp == Append(PrefixOf(vCompiled, e), <<"folded", id, dig>>)
       IN /\ (~CheckUnsafeOnClose \/ id \notin UnsafePending)
          /\ status' = [status EXCEPT ![id] = "closed"]
          /\ closedDigest' = [closedDigest EXCEPT ![id] = dig]
          /\ durableLog' = Append(durableLog, <<"close", id, dig>>)
          /\ vStack' = Pop(vStack)
          /\ vCompiled' = nextComp
          /\ prefixOk' = (prefixOk /\ e <= Len(vCompiled) /\ PrefixOf(nextComp, e) = PrefixOf(vCompiled, e))
    /\ UNCHANGED <<mode, nextId, parent, edge, changed, unsafeRaised, unsafeSettled,
                   compacted, crashes, crashed>>

NextScope ==
    /\ ~crashed
    /\ mode # "plan"
    /\ Len(vStack) > 0
    /\ nextId <= MaxNodes
    /\ LET oldId == Top(vStack)
           newId == nextId
           e == edge[oldId]
           dig == IF oldId \in changed THEN "bound" ELSE "empty"
           folded == Append(PrefixOf(vCompiled, e), <<"folded", oldId, dig>>)
           nextComp == Append(folded, <<"open", newId>>)
       IN /\ (~CheckUnsafeOnClose \/ oldId \notin UnsafePending)
          /\ nextId' = nextId + 1
          /\ status' = [status EXCEPT ![oldId] = "closed", ![newId] = "open"]
          /\ parent' = [parent EXCEPT ![newId] = parent[oldId]]
          /\ edge' = [edge EXCEPT ![newId] = Len(folded)]
          /\ closedDigest' = [closedDigest EXCEPT ![oldId] = dig]
          /\ durableLog' = Append(durableLog, <<"next", oldId, dig, newId>>)
          /\ vStack' = Append(Pop(vStack), newId)
          /\ vCompiled' = nextComp
          /\ prefixOk' = (prefixOk /\ e <= Len(vCompiled) /\ PrefixOf(nextComp, e) = PrefixOf(vCompiled, e))
    /\ UNCHANGED <<mode, changed, unsafeRaised, unsafeSettled, compacted, crashes, crashed>>

CompactBarrier ==
    /\ ~crashed
    /\ mode # "plan"
    /\ compacted < MaxCompactions
    /\ Len(vStack) > 0
    /\ compacted' = compacted + 1
    /\ durableLog' = Append(durableLog, <<"compact", vStack>>)
    /\ UNCHANGED <<mode, nextId, status, parent, edge, changed, unsafeRaised,
                   unsafeSettled, closedDigest, vStack, vCompiled, crashes,
                   crashed, prefixOk>>

Crash ==
    /\ ~crashed
    /\ crashes < MaxCrashes
    /\ Len(durableLog) > 0
    /\ crashed' = TRUE
    /\ crashes' = crashes + 1
    /\ vStack' = <<>>
    /\ vCompiled' = <<>>
    /\ UNCHANGED <<mode, nextId, status, parent, edge, changed, unsafeRaised,
                   unsafeSettled, closedDigest, durableLog, compacted, prefixOk>>

Replay ==
    /\ crashed
    /\ LET rebuilt == FoldLog(durableLog)
       IN /\ vStack' = rebuilt.stack
          /\ vCompiled' = rebuilt.compiled
          /\ crashed' = FALSE
    /\ UNCHANGED <<mode, nextId, status, parent, edge, changed, unsafeRaised,
                   unsafeSettled, closedDigest, durableLog, compacted, crashes, prefixOk>>

Done == ~crashed /\ vStack = <<>> /\ UnsafePending = {}
Next == Open \/ Mutate \/ RaiseUnsafe \/ SettleUnsafe \/ Close \/ NextScope
        \/ CompactBarrier \/ Crash \/ Replay \/ (Done /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars /\ WF_vars(SettleUnsafe) /\ WF_vars(Close) /\ WF_vars(Replay)

TypeOK ==
    /\ mode \in {"default", "plan"}
    /\ nextId \in 1..(MaxNodes + 1)
    /\ \A i \in Ids : status[i] \in {"unused", "open", "closed"}
    /\ \A i \in Ids : parent[i] \in 0..MaxNodes
    /\ \A i \in Ids : closedDigest[i] \in {"none", "empty", "bound"}
    /\ changed \subseteq Ids
    /\ unsafeRaised \subseteq Ids
    /\ unsafeSettled \subseteq unsafeRaised
    /\ compacted \in 0..MaxCompactions
    /\ crashes \in 0..MaxCrashes
    /\ crashed \in BOOLEAN
    /\ prefixOk \in BOOLEAN

BoundedDepth == Len(vStack) <= MaxDepth

PlanReadOnly == mode = "plan" => (durableLog = <<>> /\ vStack = <<>> /\ nextId = 1)

PrefixCachePreserved == prefixOk = TRUE

NoHiddenUnsafeObligation ==
    \A i \in Ids : status[i] = "closed" => i \notin UnsafePending

DigestBoundClosure ==
    \A i \in Ids : (status[i] = "closed" /\ i \in changed) => closedDigest[i] = "bound"

ReplayEquivalence ==
    ~crashed =>
        LET rebuilt == FoldLog(durableLog)
        IN vStack = rebuilt.stack /\ vCompiled = rebuilt.compiled

EventuallySettled == <> Done
============================================================================
