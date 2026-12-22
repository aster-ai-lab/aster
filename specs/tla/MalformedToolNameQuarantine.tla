---- MODULE MalformedToolNameQuarantine ----
EXTENDS Naturals, Sequences, FiniteSets

\* Formal model of Issue #405:
\* Model-emitted malformed tool names (empty, whitespace-only, >1024 bytes,
\* control chars) are quarantined at ingest across top-level and delegated
\* subtask runs into a bounded sentinel identity paired with `__parse_error`,
\* while keeping durable ToolPreparedV1::validate() strictly enforced.

CONSTANTS
    MaxRounds,      \* Maximum model rounds per run (e.g. 3)
    MaxParseRetries \* Bounded consecutive malformed-call retries before clean failure (e.g. 2)

VARIABLES
    runKind,                \* "Parent" | "Subtask"
    phase,                  \* "Model" | "Prepare" | "Result" | "Done" | "FailedBounded"
    round,                  \* 0..MaxRounds
    consecutiveMalformed,   \* 0..MaxParseRetries
    pendingCallId,          \* 0 if none, else 1..MaxRounds
    pendingRawKind,         \* "None" | "Valid" | "Empty" | "TooLong" | "ControlChars"
    pendingQuarantined,     \* BOOLEAN
    pendingName,            \* "None" | "read" | "__invalid_tool_name__" | "Empty" | "TooLong" | "ControlChars"
    durablePrepared,        \* Set of [id |-> Nat, name |-> String]
    durableResults,         \* Set of [id |-> Nat, ok |-> BOOLEAN, recoverable |-> BOOLEAN]
    executedTools,          \* Set of [id |-> Nat, name |-> String]
    rawMalformedLogged,     \* BOOLEAN: defect flag if raw malformed content was logged
    runAbortedBySchema      \* BOOLEAN: defect flag if ToolPreparedV1::validate failed

vars == <<
    runKind, phase, round, consecutiveMalformed,
    pendingCallId, pendingRawKind, pendingQuarantined, pendingName,
    durablePrepared, durableResults, executedTools,
    rawMalformedLogged, runAbortedBySchema
>>

ValidDurableNames == {"read", "__invalid_tool_name__"}
RawMalformedKinds == {"Empty", "TooLong", "ControlChars"}

TypeOK ==
    /\ runKind \in {"Parent", "Subtask"}
    /\ phase \in {"Model", "Prepare", "Result", "Done", "FailedBounded"}
    /\ round \in 0..MaxRounds
    /\ consecutiveMalformed \in 0..MaxParseRetries
    /\ pendingCallId \in 0..MaxRounds
    /\ pendingRawKind \in {"None", "Valid", "Empty", "TooLong", "ControlChars"}
    /\ pendingQuarantined \in BOOLEAN
    /\ pendingName \in {"None", "read", "__invalid_tool_name__", "Empty", "TooLong", "ControlChars"}
    /\ rawMalformedLogged \in BOOLEAN
    /\ runAbortedBySchema \in BOOLEAN

Init ==
    /\ runKind \in {"Parent", "Subtask"}
    /\ phase = "Model"
    /\ round = 0
    /\ consecutiveMalformed = 0
    /\ pendingCallId = 0
    /\ pendingRawKind = "None"
    /\ pendingQuarantined = FALSE
    /\ pendingName = "None"
    /\ durablePrepared = {}
    /\ durableResults = {}
    /\ executedTools = {}
    /\ rawMalformedLogged = FALSE
    /\ runAbortedBySchema = FALSE

\* Model emits either a valid tool call or a malformed tool name; ingest
\* quarantines malformed names BEFORE durable fact preparation and logs only
\* metadata (reason + byte length), never raw malformed content.
EmitToolCall(rawKind) ==
    /\ phase = "Model"
    /\ round < MaxRounds
    /\ LET nextId == round + 1
           isMalformed == rawKind \in RawMalformedKinds
       IN  /\ round' = nextId
           /\ pendingCallId' = nextId
           /\ pendingRawKind' = rawKind
           /\ pendingQuarantined' = isMalformed
           /\ pendingName' = IF isMalformed THEN "__invalid_tool_name__" ELSE "read"
           /\ phase' = "Prepare"
           /\ UNCHANGED <<
                runKind, consecutiveMalformed, durablePrepared, durableResults,
                executedTools, rawMalformedLogged, runAbortedBySchema
              >>

\* Model finishes with a clean text answer once no pending call remains.
EmitFinalAnswer ==
    /\ phase = "Model"
    /\ phase' = "Done"
    /\ UNCHANGED <<
        runKind, round, consecutiveMalformed, pendingCallId, pendingRawKind,
        pendingQuarantined, pendingName, durablePrepared, durableResults,
        executedTools, rawMalformedLogged, runAbortedBySchema
       >>

\* Strict ToolPreparedV1::validate() gate: only ValidDurableNames are admitted.
\* Quarantined calls NEVER enter tool execution and record a recoverable ToolEnd/ToolResult.
PrepareTool ==
    /\ phase = "Prepare"
    /\ IF pendingName \in ValidDurableNames
       THEN /\ durablePrepared' = durablePrepared \union {[id |-> pendingCallId, name |-> pendingName]}
            /\ executedTools' = IF pendingQuarantined
                                THEN executedTools
                                ELSE executedTools \union {[id |-> pendingCallId, name |-> pendingName]}
            /\ phase' = "Result"
            /\ UNCHANGED <<
                runKind, round, consecutiveMalformed, pendingCallId, pendingRawKind,
                pendingQuarantined, pendingName, durableResults,
                rawMalformedLogged, runAbortedBySchema
               >>
       ELSE /\ runAbortedBySchema' = TRUE
            /\ phase' = "FailedBounded"
            /\ UNCHANGED <<
                runKind, round, consecutiveMalformed, pendingCallId, pendingRawKind,
                pendingQuarantined, pendingName, durablePrepared, durableResults,
                executedTools, rawMalformedLogged
               >>

\* Emit paired ToolExecutionResultV1 with matching call_id.
\* Quarantined calls return recoverable error (ok = FALSE, recoverable = TRUE)
\* and increment consecutiveMalformed; valid calls reset consecutiveMalformed.
SettleToolResult ==
    /\ phase = "Result"
    /\ durableResults' = durableResults \union {
           [id |-> pendingCallId, ok |-> ~pendingQuarantined, recoverable |-> pendingQuarantined]
       }
    /\ IF pendingQuarantined
       THEN IF consecutiveMalformed + 1 >= MaxParseRetries
            THEN /\ consecutiveMalformed' = consecutiveMalformed + 1
                 /\ phase' = "FailedBounded"
            ELSE /\ consecutiveMalformed' = consecutiveMalformed + 1
                 /\ phase' = "Model"
       ELSE /\ consecutiveMalformed' = 0
            /\ phase' = IF round = MaxRounds THEN "Done" ELSE "Model"
    /\ pendingCallId' = 0
    /\ pendingRawKind' = "None"
    /\ pendingQuarantined' = FALSE
    /\ pendingName' = "None"
    /\ UNCHANGED <<
        runKind, round, durablePrepared, executedTools,
        rawMalformedLogged, runAbortedBySchema
       >>

Stutter ==
    /\ phase \in {"Done", "FailedBounded"}
    /\ UNCHANGED vars

Next ==
    \/ \E k \in {"Valid", "Empty", "TooLong", "ControlChars"} : EmitToolCall(k)
    \/ EmitFinalAnswer
    \/ PrepareTool
    \/ SettleToolResult
    \/ Stutter

Spec ==
    Init /\ [][Next]_vars /\ WF_vars(PrepareTool \/ SettleToolResult \/ EmitFinalAnswer)

\* --- Safety Invariants ---

\* 1. Strict durable fact invariant: every prepared tool fact has a valid
\*    bounded tool identity; raw malformed names NEVER enter durable facts.
DurableFactsStrictlyValid ==
    /\ ~runAbortedBySchema
    /\ \A p \in durablePrepared : p.name \in ValidDurableNames

\* 2. Quarantined calls never execute as real tools.
QuarantinedNeverExecutes ==
    \A e \in executedTools : e.name # "__invalid_tool_name__"

\* 3. Call-ID pairing invariant: once settled back to Model / Done / FailedBounded,
\*    every prepared call_id has a matching durable tool result with the exact same id.
CallIdPairingPreserved ==
    (phase \in {"Model", "Done", "FailedBounded"}) =>
        {p.id : p \in durablePrepared} = {r.id : r \in durableResults}

\* 4. Raw malformed tool names are never logged.
NoRawMalformedLeak ==
    ~rawMalformedLogged

\* --- Liveness ---
EventuallyTerminates == <>(phase \in {"Done", "FailedBounded"})

====
