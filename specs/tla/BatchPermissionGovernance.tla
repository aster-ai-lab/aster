---- MODULE BatchPermissionGovernance ----
EXTENDS FiniteSets

(*
 * Models Issue #395: batch container posture governance + session-scoped
 * allow-always for repeatable tools while escalated bash always asks
 * and Plan posture clears and blocks mutations.
 *)

Tools == {"batch", "write", "bash_escalated"}
RepeatableTools == {"batch", "write"}

VARIABLES
    posture,             \* "default" | "plan" | "auto" | "yolo"
    sessionAllowedTools, \* SUBSET RepeatableTools
    lastTool,            \* "none" | Tools
    lastDecision,        \* "none" | "allowed_auto" | "allowed_session" | "asked_once" | "asked_always" | "denied"
    nestedEscalatedAsked \* BOOLEAN

vars == <<posture, sessionAllowedTools, lastTool, lastDecision, nestedEscalatedAsked>>

TypeOK ==
    /\ posture \in {"default", "plan", "auto", "yolo"}
    /\ sessionAllowedTools \subseteq RepeatableTools
    /\ lastTool \in ({"none"} \cup Tools)
    /\ lastDecision \in {"none", "allowed_auto", "allowed_session", "asked_once", "asked_always", "denied"}
    /\ nestedEscalatedAsked \in BOOLEAN

Init ==
    /\ posture \in {"default", "plan", "auto", "yolo"}
    /\ sessionAllowedTools = {}
    /\ lastTool = "none"
    /\ lastDecision = "none"
    /\ nestedEscalatedAsked = FALSE

SetPosture(next) ==
    /\ next \in {"default", "plan", "auto", "yolo"}
    /\ next # posture
    /\ posture' = next
    /\ sessionAllowedTools' = IF next = "plan" THEN {} ELSE sessionAllowedTools
    /\ lastTool' = "none"
    /\ lastDecision' = "none"
    /\ nestedEscalatedAsked' = FALSE

InvokeBatchWithNestedEscalated ==
    /\ lastTool' = "batch"
    /\ IF posture = "plan"
       THEN /\ lastDecision' = "denied"
            /\ nestedEscalatedAsked' = FALSE
            /\ UNCHANGED <<posture, sessionAllowedTools>>
       ELSE IF posture \in {"auto", "yolo"}
            THEN /\ lastDecision' = "allowed_auto"
                 /\ nestedEscalatedAsked' = (posture = "auto")
                 /\ UNCHANGED <<posture, sessionAllowedTools>>
            ELSE IF "batch" \in sessionAllowedTools
                 THEN /\ lastDecision' = "allowed_session"
                      /\ nestedEscalatedAsked' = TRUE
                      /\ UNCHANGED <<posture, sessionAllowedTools>>
                 ELSE \/ /\ lastDecision' = "asked_once"
                         /\ nestedEscalatedAsked' = TRUE
                         /\ UNCHANGED <<posture, sessionAllowedTools>>
                      \/ /\ lastDecision' = "asked_always"
                         /\ sessionAllowedTools' = sessionAllowedTools \cup {"batch"}
                         /\ nestedEscalatedAsked' = TRUE
                         /\ UNCHANGED posture

InvokeWrite ==
    /\ lastTool' = "write"
    /\ nestedEscalatedAsked' = FALSE
    /\ IF posture = "plan"
       THEN /\ lastDecision' = "denied"
            /\ UNCHANGED <<posture, sessionAllowedTools>>
       ELSE IF posture \in {"auto", "yolo"}
            THEN /\ lastDecision' = "allowed_auto"
                 /\ UNCHANGED <<posture, sessionAllowedTools>>
            ELSE IF "write" \in sessionAllowedTools
                 THEN /\ lastDecision' = "allowed_session"
                      /\ UNCHANGED <<posture, sessionAllowedTools>>
                 ELSE \/ /\ lastDecision' = "asked_once"
                         /\ UNCHANGED <<posture, sessionAllowedTools>>
                      \/ /\ lastDecision' = "asked_always"
                         /\ sessionAllowedTools' = sessionAllowedTools \cup {"write"}
                         /\ UNCHANGED posture

InvokeEscalatedBash ==
    /\ lastTool' = "bash_escalated"
    /\ nestedEscalatedAsked' = FALSE
    /\ IF posture = "plan"
       THEN /\ lastDecision' = "denied"
            /\ UNCHANGED <<posture, sessionAllowedTools>>
       ELSE IF posture = "yolo"
            THEN /\ lastDecision' = "allowed_auto"
                 /\ UNCHANGED <<posture, sessionAllowedTools>>
            ELSE \* Neither default nor auto ever allows escalated bash automatically or via session allow-always
                 /\ lastDecision' = "asked_once"
                 /\ UNCHANGED <<posture, sessionAllowedTools>>

Next ==
    \/ \E p \in {"default", "plan", "auto", "yolo"}: SetPosture(p)
    \/ InvokeBatchWithNestedEscalated
    \/ InvokeWrite
    \/ InvokeEscalatedBash

Spec == Init /\ [][Next]_vars

\* Safety invariants
EscalatedBashNeverLearned ==
    "bash_escalated" \notin sessionAllowedTools

EscalatedBashAlwaysAsksInDefaultAndAuto ==
    (lastTool = "bash_escalated" /\ posture \in {"default", "auto"}) => (lastDecision = "asked_once")

NestedEscalatedStillAsksInsideAutoBatch ==
    (lastTool = "batch" /\ posture = "auto") => (lastDecision = "allowed_auto" /\ nestedEscalatedAsked = TRUE)

PlanPostureClearsSessionGrantsAndDenies ==
    (posture = "plan") => (sessionAllowedTools = {} /\ (lastTool # "none" => lastDecision = "denied"))

====
