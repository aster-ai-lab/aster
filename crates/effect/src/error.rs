use thiserror::Error;

/// Expected failures of the actor runtime. Defects use [`crate::Exit::Die`].
#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum ActorError {
    #[error("fact log is busy in another instance")]
    LogBusy,
    #[error("fact log owner epoch {actual} is stale (active epoch {active})")]
    StaleOwnerEpoch { actual: u64, active: u64 },
    #[error("fact key {key} was reused with a different payload")]
    DuplicateFact { key: String },
    #[error("two components enabled transition {key}")]
    DuplicateTransition { key: String },
    #[error("settled after {limit} transitions without becoming quiescent")]
    StepLimit { limit: u32 },
    #[error("thread id {thread_id:?} is not a single path segment")]
    BadThreadId { thread_id: String },
    #[error("fact schema: {0}")]
    Schema(String),
    /// An older file prune removed the identities needed by a retained tail.
    #[error(
        "compaction {compaction_seq} retained {missing_results} tool results whose call identities were removed by an older log prune. Use /compact in the same session to summarize the surviving history before retrying"
    )]
    RetainedToolHistoryUnavailable {
        compaction_seq: u64,
        missing_results: usize,
    },
    /// The fact log cannot admit another fact without pruning a covered span.
    /// Typed so callers can stop a run instead of retrying a durable failure.
    #[error("fact schema: fact log byte limit exceeded: {detail}")]
    FactLogByteLimit { detail: String },
    /// The durable fact-store directory or file backing this log disappeared or
    /// became inaccessible after initialization (e.g., external deletion of the
    /// state root). Callers must fail closed and surface a typed terminal
    /// outcome instead of continuing or retrying.
    #[error("fact store unavailable: {detail}")]
    FactStoreUnavailable { detail: String },
    #[error("config: {0}")]
    Config(String),
    /// A defect. The coding fold does not retry it and does not append a fact.
    #[error("{0}")]
    Defect(String),
    /// The provider rejected the prompt for exceeding its context window.
    #[error("{0}")]
    ContextOverflow(String),
    /// The provider rejected request tokenization (e.g. control bytes,
    /// special-token delimiters, or oversized prompt).
    #[error("{0}")]
    TokenizationFailure(String),
    #[error("transition {key} failed: {message}")]
    Handler { key: String, message: String },
}
