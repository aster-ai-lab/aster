---- MODULE FactStoreLossTerminalSettlement ----
EXTENDS Naturals, FiniteSets

\* Formal model of Issue #404:
\* Unattended ACP host state-root isolation and fail-closed typed terminal
\* settlement when the durable fact store disappears mid-run.

CONSTANTS
    MaxTurns,       \* Maximum turns in a bounded run (e.g. 2)
    MaxToolsPerTurn,\* Maximum tool calls per turn (e.g. 2)
    MaxRetries      \* Maximum host non-terminal retries (e.g. 2)

VARIABLES
    storeAlive,             \* BOOLEAN: whether the durable fact-store directory exists & is linked
    storeLostAt,            \* 0 if never lost, else step counter when lost
    phase,                  \* "Init" | "Streaming" | "ToolRunning" | "NextSlice" | "Settled"
    turn,                   \* 0..MaxTurns
    toolsInTurn,            \* 0..MaxToolsPerTurn
    committedFacts,         \* Count of facts committed while storeAlive
    silentCommitAfterLoss,  \* BOOLEAN: defect flag if any fact commits after store loss
    silentEmptyReadAfterLoss, \* BOOLEAN: defect flag if read returns Ok(empty) after loss
    retryCount,             \* Host retry counter
    terminalEvent,          \* BOOLEAN: whether a typed terminal event was emitted
    outcome,                \* "None" | "Succeeded" | "Failed"
    reason,                 \* "None" | "AgentEnd" | "FactStoreUnavailable" | "ExecutionFailed"
    rpcErrorKind,           \* "None" | "Ok" | "FactStoreUnavailable" | "OpaqueInternalError"
    diagnosticsPresent,     \* BOOLEAN: whether lastError/diagnostics are non-empty on failure
    resultFileWritten       \* BOOLEAN: whether TerminalBenchRunResultV1 was persisted

vars == <<
    storeAlive, storeLostAt, phase, turn, toolsInTurn, committedFacts,
    silentCommitAfterLoss, silentEmptyReadAfterLoss, retryCount,
    terminalEvent, outcome, reason, rpcErrorKind, diagnosticsPresent,
    resultFileWritten
>>

MaxFacts == MaxTurns * (1 + 2 * MaxToolsPerTurn)

Phases == {"Init", "Streaming", "ToolRunning", "NextSlice", "Settled"}
Outcomes == {"None", "Succeeded", "Failed"}
Reasons == {"None", "AgentEnd", "FactStoreUnavailable", "ExecutionFailed"}
RpcKinds == {"None", "Ok", "FactStoreUnavailable", "OpaqueInternalError"}

TypeOK ==
    /\ storeAlive \in BOOLEAN
    /\ storeLostAt \in 0..(MaxFacts + 1)
    /\ phase \in Phases
    /\ turn \in 0..MaxTurns
    /\ toolsInTurn \in 0..MaxToolsPerTurn
    /\ committedFacts \in 0..MaxFacts
    /\ silentCommitAfterLoss \in BOOLEAN
    /\ silentEmptyReadAfterLoss \in BOOLEAN
    /\ retryCount \in 0..MaxRetries
    /\ terminalEvent \in BOOLEAN
    /\ outcome \in Outcomes
    /\ reason \in Reasons
    /\ rpcErrorKind \in RpcKinds
    /\ diagnosticsPresent \in BOOLEAN
    /\ resultFileWritten \in BOOLEAN

Init ==
    /\ storeAlive = TRUE
    /\ storeLostAt = 0
    /\ phase = "Init"
    /\ turn = 0
    /\ toolsInTurn = 0
    /\ committedFacts = 0
    /\ silentCommitAfterLoss = FALSE
    /\ silentEmptyReadAfterLoss = FALSE
    /\ retryCount = 0
    /\ terminalEvent = FALSE
    /\ outcome = "None"
    /\ reason = "None"
    /\ rpcErrorKind = "None"
    /\ diagnosticsPresent = FALSE
    /\ resultFileWritten = FALSE

\* External fault: something deletes the state root at any non-settled point.
ExternalDeleteStore ==
    /\ storeAlive = TRUE
    /\ phase # "Settled"
    /\ storeAlive' = FALSE
    /\ storeLostAt' = committedFacts + 1
    /\ UNCHANGED <<
        phase, turn, toolsInTurn, committedFacts, silentCommitAfterLoss,
        silentEmptyReadAfterLoss, retryCount, terminalEvent,
        outcome, reason, rpcErrorKind, diagnosticsPresent, resultFileWritten
       >>

\* Helper: fail closed into typed terminal FactStoreUnavailable settlement.
FailClosedStoreUnavailable ==
    /\ phase' = "Settled"
    /\ terminalEvent' = TRUE
    /\ outcome' = "Failed"
    /\ reason' = "FactStoreUnavailable"
    /\ rpcErrorKind' = "FactStoreUnavailable"
    /\ diagnosticsPresent' = TRUE
    /\ resultFileWritten' = TRUE
    /\ UNCHANGED <<
        storeAlive, storeLostAt, turn, toolsInTurn, committedFacts,
        silentCommitAfterLoss, silentEmptyReadAfterLoss, retryCount
       >>

\* Start a run / slice: checks state_root::verify_override_intact() & FileLog::ensure_dir_live().
StartTurn ==
    /\ phase \in {"Init", "NextSlice"}
    /\ turn < MaxTurns
    /\ IF storeAlive
       THEN /\ phase' = "Streaming"
            /\ turn' = turn + 1
            /\ toolsInTurn' = 0
            /\ committedFacts' = committedFacts + 1
            /\ UNCHANGED <<
                storeAlive, storeLostAt, silentCommitAfterLoss,
                silentEmptyReadAfterLoss, retryCount, terminalEvent,
                outcome, reason, rpcErrorKind, diagnosticsPresent, resultFileWritten
               >>
       ELSE FailClosedStoreUnavailable

\* Model calls a tool: commits ToolPreparedV1 when storeAlive, else fails closed.
BeginTool ==
    /\ phase = "Streaming"
    /\ toolsInTurn < MaxToolsPerTurn
    /\ IF storeAlive
       THEN /\ phase' = "ToolRunning"
            /\ toolsInTurn' = toolsInTurn + 1
            /\ committedFacts' = committedFacts + 1
            /\ UNCHANGED <<
                storeAlive, storeLostAt, turn, silentCommitAfterLoss,
                silentEmptyReadAfterLoss, retryCount, terminalEvent,
                outcome, reason, rpcErrorKind, diagnosticsPresent, resultFileWritten
               >>
       ELSE FailClosedStoreUnavailable

\* Tool finishes and attempts to commit ToolExecutionResultV1.
\* If the tool itself deleted the state root, FileLog::ensure_dir_live() detects
\* nlink == 0 / ENOENT and emits ActorError::FactStoreUnavailable -> AgentEvent::FactStoreUnavailable.
CommitToolResult ==
    /\ phase = "ToolRunning"
    /\ IF storeAlive
       THEN /\ phase' = "Streaming"
            /\ committedFacts' = committedFacts + 1
            /\ UNCHANGED <<
                storeAlive, storeLostAt, turn, toolsInTurn, silentCommitAfterLoss,
                silentEmptyReadAfterLoss, retryCount, terminalEvent,
                outcome, reason, rpcErrorKind, diagnosticsPresent, resultFileWritten
               >>
       ELSE FailClosedStoreUnavailable

\* Turn finishes cleanly and either advances to next goal slice or settles Succeeded.
CompleteTurnToNextSlice ==
    /\ phase = "Streaming"
    /\ turn < MaxTurns
    /\ IF storeAlive
       THEN /\ phase' = "NextSlice"
            /\ UNCHANGED <<
                storeAlive, storeLostAt, turn, toolsInTurn, committedFacts,
                silentCommitAfterLoss, silentEmptyReadAfterLoss, retryCount,
                terminalEvent, outcome, reason, rpcErrorKind, diagnosticsPresent,
                resultFileWritten
               >>
       ELSE FailClosedStoreUnavailable

FinishRunCleanly ==
    /\ phase = "Streaming"
    /\ IF storeAlive
       THEN /\ phase' = "Settled"
            /\ terminalEvent' = TRUE
            /\ outcome' = "Succeeded"
            /\ reason' = "AgentEnd"
            /\ rpcErrorKind' = "Ok"
            /\ diagnosticsPresent' = FALSE
            /\ resultFileWritten' = TRUE
            /\ UNCHANGED <<
                storeAlive, storeLostAt, turn, toolsInTurn, committedFacts,
                silentCommitAfterLoss, silentEmptyReadAfterLoss, retryCount
               >>
       ELSE FailClosedStoreUnavailable

\* A transient non-terminal stream failure (only when store is alive) may retry up to MaxRetries.
TransientStreamFailure ==
    /\ phase = "Streaming"
    /\ storeAlive = TRUE
    /\ IF retryCount < MaxRetries /\ turn < MaxTurns
       THEN /\ retryCount' = retryCount + 1
            /\ phase' = "NextSlice"
            /\ UNCHANGED <<
                storeAlive, storeLostAt, turn, toolsInTurn, committedFacts,
                silentCommitAfterLoss, silentEmptyReadAfterLoss,
                terminalEvent, outcome, reason, rpcErrorKind, diagnosticsPresent,
                resultFileWritten
               >>
       ELSE /\ phase' = "Settled"
            /\ terminalEvent' = FALSE
            /\ outcome' = "Failed"
            /\ reason' = "ExecutionFailed"
            /\ rpcErrorKind' = "OpaqueInternalError"
            /\ diagnosticsPresent' = TRUE
            /\ resultFileWritten' = TRUE
            /\ UNCHANGED <<
                storeAlive, storeLostAt, turn, toolsInTurn, committedFacts,
                silentCommitAfterLoss, silentEmptyReadAfterLoss, retryCount
               >>

Stutter ==
    /\ phase = "Settled"
    /\ UNCHANGED vars

Next ==
    \/ ExternalDeleteStore
    \/ StartTurn
    \/ BeginTool
    \/ CommitToolResult
    \/ CompleteTurnToNextSlice
    \/ FinishRunCleanly
    \/ TransientStreamFailure
    \/ Stutter

Spec ==
    Init /\ [][Next]_vars /\ WF_vars(StartTurn \/ BeginTool \/ CommitToolResult \/ FinishRunCleanly)

\* --- Safety Invariants ---

\* 1. Once the durable fact store is lost, no further fact ever commits silently
\*    and no read silently pretends the log is empty.
FailClosedNoSilentProgress ==
    /\ ~silentCommitAfterLoss
    /\ ~silentEmptyReadAfterLoss
    /\ (~storeAlive => (committedFacts + 1 = storeLostAt))
    /\ (~storeAlive => outcome # "Succeeded")

\* 2. Every settled run after store loss carries typed FactStoreUnavailable
\*    reason, terminalEvent = TRUE, structured RPC kind (never OpaqueInternalError),
\*    persisted result file, and non-empty diagnostics.
TypedTerminalDiagnosticsOnLoss ==
    (phase = "Settled" /\ ~storeAlive) =>
        /\ terminalEvent = TRUE
        /\ outcome = "Failed"
        /\ reason = "FactStoreUnavailable"
        /\ rpcErrorKind = "FactStoreUnavailable"
        /\ diagnosticsPresent = TRUE
        /\ resultFileWritten = TRUE

\* 3. A run that finishes with Succeeded must have an intact durable store.
SucceededRequiresIntactStore ==
    (outcome = "Succeeded") => (storeAlive /\ terminalEvent /\ resultFileWritten)

\* --- Liveness ---
EventuallySettled == <>(phase = "Settled")

====
