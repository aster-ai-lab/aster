--------------------- MODULE ToolOutputAndProgramRouting ---------------------
EXTENDS Naturals
\* A request is classified before an artifact lookup or tool dispatch.
\* The JS input classes are syntax tree results, independent of the parser.
VARIABLES request, length, hex, retained, allowed, phase, lookedUp, dispatched
vars == <<request, length, hex, retained, allowed, phase, lookedUp, dispatched>>
Read == request \in {"read","search"}
Valid == length = 64 /\ hex
Init ==
    /\ request \in {"read","search","text","global","shortcut","proxy"}
    /\ length \in 0..65
    /\ hex \in BOOLEAN
    /\ retained \in BOOLEAN
    /\ allowed \in BOOLEAN
    /\ phase = "input"
    /\ lookedUp = FALSE
    /\ dispatched = FALSE

Next ==
    /\ UNCHANGED <<request,length,hex,retained,allowed>>
    /\ CASE phase = "input" ->
              /\ phase' = CASE Read -> IF Valid THEN "lookup" ELSE "format"
                            [] request = "text" -> "literal"
                            [] request = "global" -> "blocked"
                            [] request = "shortcut" -> "suggest"
                            [] OTHER -> "gateway"
              /\ UNCHANGED <<lookedUp,dispatched>>
         [] phase = "lookup" ->
              /\ phase' = IF retained THEN "content" ELSE "missing"
              /\ lookedUp' = TRUE
              /\ UNCHANGED dispatched
         [] phase = "gateway" ->
              /\ phase' = IF allowed THEN "invoke" ELSE "denied"
              /\ dispatched' = allowed
              /\ UNCHANGED lookedUp
         [] OTHER -> UNCHANGED <<phase,lookedUp,dispatched>>

LookupOnlyForValid == lookedUp => Read /\ Valid
MissingOnlyAfterLookup == (phase = "missing") => lookedUp /\ ~retained
NoBypass == dispatched => request = "proxy" /\ allowed
Refusal == (phase # "input" /\ Read /\ ~Valid) => phase = "format"
GlobalBlocked == (phase # "input" /\ request = "global") => phase = "blocked"
ReachableProxy == (request = "proxy" /\ allowed /\ phase \notin {"input","gateway"}) => dispatched
=============================================================================
