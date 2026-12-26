//! WC-BG1: background execution as a Run-owned governed effect.
//!
//! Design contract (docs/aster-world-class-gap-roadmap.md, `WC-BG1`):
//! a model-facing tool starts a process in the background and its output
//! lines arrive as `background.output` facts through the normal ingest path
//! — the session's one fact log, appended via the Run's shared `FileLog`
//! instance so seq assignment serializes against the actor's own appends.
//! There is no component-internal timer and no second loop: the reader is
//! effect-owned I/O, the model sees arrivals at its next natural call, and
//! the existing scope-close semantics settle the task before the Run's
//! successful completion is published.
//!
//! Cancellation follows ownership: the effect is registered BEFORE a
//! Run-supervised worker calls the configured sandbox, so teardown always
//! has a cancellation path. A task started
//! without a capability context (plain host-direct context) is refused —
//! an unowned background process is a leak, not a degradation.

use std::collections::{HashMap, VecDeque};
use std::sync::Arc;
use std::time::Duration;

use aster_effect::{background_output_fact, FileLog, LogStore};
use async_trait::async_trait;

use crate::tools::types::{Tool, ToolContext, ToolErrorKind, ToolOutput};
use crate::workspace::{CommandOutputObserver, CommandOutputSummary};

#[cfg(test)]
pub(crate) mod test_backend;

/// Concurrent background tasks one Run may own. Exceeding the ceiling is a
/// tool error, never a queue.
pub(crate) const BG_PER_RUN_CEILING: usize = 4;
const BG_MAX_TASK_NAME_BYTES: usize = 128;
/// One emitted line is truncated to this many bytes before it is recorded.
pub(crate) const BG_MAX_LINE_BYTES: usize = 4_096;
/// Total recorded facts per task (stdout + stderr + markers). Past the cap
/// one truncation fact lands and the stream is no longer recorded.
pub(crate) const BG_FACT_LINES_PER_TASK: u64 = 256;
/// Retained window for `tail`, bounded in lines.
pub(crate) const BG_RING_LINES: usize = 64;
/// Upper bound a `tail` may wait for a pattern.
pub(crate) const BG_TAIL_MAX_WAIT_MS: u64 = 30_000;
/// Upper bound the `tail` result text may occupy.
pub(crate) const BG_TAIL_OUTPUT_CAP: usize = 16 * 1024;
/// Grace for termination at settlement and at explicit `stop`.
/// Strictly < `DEFAULT_SCOPE_CLOSE_TIMEOUT` (6s) while exceeding slow monorepo `git status`.
const BG_GRACE: Duration = Duration::from_secs(4);
// Reserve the remainder of BG_GRACE for appending the terminal and waking close.
const BG_OBSERVE_BUDGET: Duration = Duration::from_millis(3_200);
const BG_OBSERVE_ATTEMPTS: u8 = 3;
/// Background commands are additionally bounded even if their Run remains open.
const BG_EXECUTION_TIMEOUT_MS: u64 = 3_600_000;
/// Lower bound for an explicit `execution_timeout_ms` on `start` / `extend`.
const BG_MIN_EXECUTION_TIMEOUT_MS: u64 = 1_000;
/// Upper ceiling for initial or extended background execution lifetime (8 hours).
const BG_MAX_EXECUTION_TIMEOUT_MS: u64 = 28_800_000;
/// Headroom added to the sandbox's internal timeout so the outer deadline in
/// `execute_background` always runs `drop(execution)` under `BackendDropContract`
/// strictly before the sandbox's own timer fires.
const BG_SANDBOX_TIMEOUT_HEADROOM_MS: u64 = 60_000;
/// Warn in `tail` output when fewer than 5 minutes remain before expiry.
const BG_EXPIRY_WARNING_MS: u64 = 300_000;

/// Durable terminal classification. Failed, timed-out, and unknown effects
/// never gain a successful settlement proof from their display text.
/// `Signalled` records a process that exited via an OS signal (no POSIX exit
/// code) while the sandbox, output capture, and workspace observation all
/// completed cleanly.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum BackgroundDisposition {
    Completed,
    Signalled,
    Cancelled,
    Failed,
    TimedOut,
    Unknown,
}

impl BackgroundDisposition {
    pub(crate) fn parse(value: &str) -> anyhow::Result<Self> {
        match value {
            "completed" => Ok(Self::Completed),
            "signalled" => Ok(Self::Signalled),
            "cancelled" => Ok(Self::Cancelled),
            "failed" => Ok(Self::Failed),
            "timed_out" => Ok(Self::TimedOut),
            "unknown" => Ok(Self::Unknown),
            other => anyhow::bail!(
                "background disposition must be one of the closed set [completed, signalled, cancelled, failed, timed_out, unknown]; got {other:?}"
            ),
        }
    }

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Completed => "completed",
            Self::Signalled => "signalled",
            Self::Cancelled => "cancelled",
            Self::Failed => "failed",
            Self::TimedOut => "timed_out",
            Self::Unknown => "unknown",
        }
    }
}

/// The bounded evidence used to acknowledge the process lifetime. The drop
/// contract is explicitly opted into by the host backend; no OS wait status
/// or complete pipe drain is invented for a cancelled execution future.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum ProcessSettlementBasis {
    ExecutionReturned,
    BackendDropContract,
    Unproven,
    /// The backend returned a typed pre-spawn refusal. No process was
    /// created, so there is no lifetime left to prove.
    AdmissionRefused,
}

impl ProcessSettlementBasis {
    pub(crate) fn parse(value: &str) -> anyhow::Result<Self> {
        match value {
            "execution_returned" => Ok(Self::ExecutionReturned),
            "backend_drop_contract" => Ok(Self::BackendDropContract),
            "unproven" => Ok(Self::Unproven),
            "admission_refused" => Ok(Self::AdmissionRefused),
            other => anyhow::bail!(
                "background process settlement basis must be one of the closed set [execution_returned, backend_drop_contract, unproven, admission_refused]; got {other:?}"
            ),
        }
    }

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::ExecutionReturned => "execution_returned",
            Self::BackendDropContract => "backend_drop_contract",
            Self::Unproven => "unproven",
            Self::AdmissionRefused => "admission_refused",
        }
    }
}

#[derive(Default)]
struct OutputLineBuffer {
    pending: String,
    truncated: bool,
}

struct BackgroundTask {
    name: String,
    task_id: String,
    /// Agent admission identity, distinct from the capability scope UUID.
    source_run: String,
    run: uuid::Uuid,
    log: Arc<FileLog>,
    thread: String,
    parent_session_id: String,
    command: String,
    started_ms: u64,
    events: Option<tokio::sync::broadcast::Sender<crate::agent::AgentEvent>>,
    tracker: Option<Arc<crate::subagent_task_tracker::InMemorySubagentTaskTracker>>,
    /// Request to terminate; the reaper owns the child and performs the
    /// kill so exactly one owner waits on it.
    kill_switch: tokio_util::sync::CancellationToken,
    /// Final disposition, set once by the reaper.
    status: std::sync::Mutex<Option<String>>,
    /// First failure to retain evidence. A process exit cannot erase it.
    failure: Arc<std::sync::Mutex<Option<String>>>,
    output_evidence_failed: Arc<std::sync::atomic::AtomicBool>,
    /// A released backend may still owe workspace or output evidence.
    process_released: std::sync::atomic::AtomicBool,
    append_order: Arc<std::sync::Mutex<()>>,
    output_lines: std::sync::Mutex<OutputLineBuffer>,
    output_summary: std::sync::Mutex<Option<CommandOutputSummary>>,
    observed_output_bytes: std::sync::atomic::AtomicU64,
    /// Retained output lines for `tail`.
    ring: std::sync::Mutex<VecDeque<String>>,
    /// Counters owned by the reader/reaper tasks.
    emitted: std::sync::atomic::AtomicU64,
    truncated_noted: std::sync::atomic::AtomicBool,
    /// Signalled on every recorded line and at exit.
    notify: tokio::sync::Notify,
    /// Renewable execution deadline enforced by `execute_background`.
    deadline: std::sync::Mutex<tokio::time::Instant>,
    /// Absolute ceiling that `extend` may never push `deadline` past.
    max_deadline: tokio::time::Instant,
    /// Signalled when `extend` advances `deadline`.
    deadline_notify: tokio::sync::Notify,
}

impl BackgroundTask {
    #[allow(clippy::too_many_arguments)]
    fn new(
        name: String,
        task_id: String,
        source_run: String,
        run: uuid::Uuid,
        log: Arc<FileLog>,
        thread: String,
        parent_session_id: String,
        command: String,
        events: Option<tokio::sync::broadcast::Sender<crate::agent::AgentEvent>>,
        tracker: Option<Arc<crate::subagent_task_tracker::InMemorySubagentTaskTracker>>,
        initial_timeout_ms: u64,
        max_execution_ms: u64,
    ) -> Self {
        let now = tokio::time::Instant::now();
        let initial_deadline = now + Duration::from_millis(initial_timeout_ms);
        let max_deadline = now + Duration::from_millis(max_execution_ms.max(initial_timeout_ms));
        Self {
            name,
            task_id,
            source_run,
            run,
            log,
            thread,
            parent_session_id,
            command,
            started_ms: unix_now_ms(),
            events,
            tracker,
            kill_switch: tokio_util::sync::CancellationToken::new(),
            status: std::sync::Mutex::new(None),
            failure: Arc::new(std::sync::Mutex::new(None)),
            output_evidence_failed: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            process_released: std::sync::atomic::AtomicBool::new(false),
            append_order: Arc::new(std::sync::Mutex::new(())),
            output_lines: std::sync::Mutex::new(OutputLineBuffer::default()),
            output_summary: std::sync::Mutex::new(None),
            observed_output_bytes: std::sync::atomic::AtomicU64::new(0),
            ring: std::sync::Mutex::new(VecDeque::new()),
            emitted: std::sync::atomic::AtomicU64::new(0),
            truncated_noted: std::sync::atomic::AtomicBool::new(false),
            notify: tokio::sync::Notify::new(),
            deadline: std::sync::Mutex::new(initial_deadline),
            max_deadline,
            deadline_notify: tokio::sync::Notify::new(),
        }
    }

    fn current_deadline(&self) -> tokio::time::Instant {
        *self
            .deadline
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn remaining_ms(&self) -> u64 {
        let now = tokio::time::Instant::now();
        let remaining = self.current_deadline().saturating_duration_since(now);
        u64::try_from(remaining.as_millis()).unwrap_or(u64::MAX)
    }

    fn extend_deadline(&self, additional_ms: u64) -> Result<u64, String> {
        if self.status().is_some() {
            return Err(format!(
                "background task '{}' has already exited and cannot be extended",
                self.name
            ));
        }
        let now = tokio::time::Instant::now();
        let mut guard = self
            .deadline
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let base = (*guard).max(now);
        let requested = base
            .checked_add(Duration::from_millis(additional_ms))
            .unwrap_or(self.max_deadline);
        let updated = requested.min(self.max_deadline);
        *guard = updated;
        drop(guard);
        self.deadline_notify.notify_waiters();
        let remaining = updated.saturating_duration_since(now);
        Ok(u64::try_from(remaining.as_millis()).unwrap_or(u64::MAX))
    }

    fn is_settled_exited(&self) -> bool {
        self.status().is_some() && self.is_process_released() && self.failure().is_none()
    }

    async fn emit_start(&self) {
        let start = crate::agent::AgentEvent::SubagentStart {
            task_id: self.task_id.clone(),
            session_id: self.task_id.clone(),
            parent_session_id: self.parent_session_id.clone(),
            agent: "local_bash".to_string(),
            description: self.name.clone(),
            started_ms: self.started_ms,
        };
        let progress = crate::agent::AgentEvent::SubagentProgress {
            task_id: self.task_id.clone(),
            session_id: self.task_id.clone(),
            status: "started".to_string(),
            metadata: serde_json::json!({
                "command": self.command,
                "disposition": "in_progress",
            }),
        };
        if let Some(tracker) = &self.tracker {
            tracker.record_event(&start).await;
            tracker.record_event(&progress).await;
        }
        if let Some(events) = &self.events {
            let _ = events.send(start);
            let _ = events.send(progress);
        }
    }

    async fn emit_observation_retry(&self, attempt: u8) {
        let progress = crate::agent::AgentEvent::SubagentProgress {
            task_id: self.task_id.clone(),
            session_id: self.task_id.clone(),
            status: "retrying_workspace_observation".to_string(),
            metadata: serde_json::json!({
                "attempt": attempt,
                "max_attempts": BG_OBSERVE_ATTEMPTS,
            }),
        };
        if let Some(tracker) = &self.tracker {
            tracker.record_event(&progress).await;
        }
        if let Some(events) = &self.events {
            let _ = events.send(progress);
        }
    }

    async fn emit_end(
        &self,
        disposition: BackgroundDisposition,
        exit_code: Option<i32>,
        status: &str,
    ) {
        let progress = crate::agent::AgentEvent::SubagentProgress {
            task_id: self.task_id.clone(),
            session_id: self.task_id.clone(),
            status: "finished".to_string(),
            metadata: serde_json::json!({
                "command": self.command,
                "disposition": disposition.as_str(),
                "exitCode": exit_code,
            }),
        };
        let success = disposition == BackgroundDisposition::Completed && exit_code == Some(0);
        let end = crate::agent::AgentEvent::SubagentEnd {
            task_id: self.task_id.clone(),
            session_id: self.task_id.clone(),
            agent: "local_bash".to_string(),
            output: status.to_string(),
            success,
            finished_ms: unix_now_ms(),
        };
        if let Some(tracker) = &self.tracker {
            tracker.record_event(&progress).await;
            tracker.record_event(&end).await;
        }
        if let Some(events) = &self.events {
            let _ = events.send(progress);
            let _ = events.send(end);
        }
    }

    async fn register_canceller(&self) {
        if let Some(tracker) = &self.tracker {
            tracker
                .register_canceller(&self.task_id, self.kill_switch.clone())
                .await;
        }
    }

    async fn clear_canceller(&self) {
        if let Some(tracker) = &self.tracker {
            tracker.clear_canceller(&self.task_id).await;
        }
    }

    fn remember_failure(&self, message: String) {
        let mut failure = self
            .failure
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if failure.is_none() {
            *failure = Some(truncate_utf8(&message, BG_MAX_LINE_BYTES));
        }
    }

    fn failure(&self) -> Option<String> {
        self.failure
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    fn stamp_fact(&self, mut fact: aster_effect::NewFact) -> aster_effect::NewFact {
        // Names may be reused by later Runs on the same session log. The
        // immutable task identity, rather than its display name, owns keys.
        fact.key = format!(
            "bg:{}:{}",
            self.task_id,
            fact.key.rsplit(':').next().unwrap_or("0")
        );
        fact.payload["task_id"] = serde_json::json!(self.task_id);
        fact.payload["source_run"] = serde_json::json!(self.source_run);
        fact.payload["run"] = serde_json::json!(self.run.to_string());
        fact
    }

    async fn append_batch_async(&self, facts: Vec<aster_effect::NewFact>) {
        if facts.is_empty() {
            return;
        }
        let log = Arc::clone(&self.log);
        let thread = self.thread.clone();
        let append_order = Arc::clone(&self.append_order);
        let output_evidence_failed = Arc::clone(&self.output_evidence_failed);
        let failure = Arc::clone(&self.failure);
        let kill_switch = self.kill_switch.clone();
        let result = tokio::task::spawn_blocking(move || {
            // Serialize per-task fact appends on the blocking pool and update
            // failure state inside the closure so dropping an in-flight observer
            // future on cancel cannot reorder writes past `exited` or drop errors.
            let _order = append_order
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Err(error) = log.append(&thread, &facts, None) {
                output_evidence_failed.store(true, std::sync::atomic::Ordering::SeqCst);
                let mut slot = failure
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if slot.is_none() {
                    *slot = Some(truncate_utf8(
                        &format!("background evidence append failed: {error}"),
                        BG_MAX_LINE_BYTES,
                    ));
                }
                kill_switch.cancel();
            }
        })
        .await;
        if let Err(error) = result {
            self.output_evidence_failed
                .store(true, std::sync::atomic::Ordering::SeqCst);
            self.remember_failure(format!("background evidence append join failed: {error}"));
            self.kill_switch.cancel();
        }
    }

    async fn drain_pending_appends(&self) {
        let append_order = Arc::clone(&self.append_order);
        let _ = tokio::task::spawn_blocking(move || {
            let _order = append_order
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
        })
        .await;
    }

    fn is_process_released(&self) -> bool {
        self.process_released
            .load(std::sync::atomic::Ordering::SeqCst)
    }

    fn prepare_line_fact(&self, line: &str, stream: Option<&str>) -> Option<aster_effect::NewFact> {
        let line = truncate_utf8(line, BG_MAX_LINE_BYTES);
        let seq = self
            .emitted
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst)
            + 1;
        let fact = if seq > BG_FACT_LINES_PER_TASK {
            if !self
                .truncated_noted
                .swap(true, std::sync::atomic::Ordering::SeqCst)
            {
                Some(self.stamp_fact(background_output_fact(
                    &self.name,
                    "",
                    seq,
                    Some("truncated"),
                    stream,
                )))
            } else {
                None
            }
        } else {
            Some(self.stamp_fact(background_output_fact(&self.name, &line, seq, None, stream)))
        };
        let mut ring = self
            .ring
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if ring.len() >= BG_RING_LINES {
            ring.pop_front();
        }
        ring.push_back(match stream {
            Some("stderr") => format!("(stderr) {line}"),
            _ => line,
        });
        self.notify.notify_waiters();
        fact
    }

    #[cfg(test)]
    fn record_line(&self, line: &str, stream: Option<&str>) {
        if let Some(fact) = self.prepare_line_fact(line, stream) {
            if let Err(error) = self.log.append(&self.thread, &[fact], None) {
                self.output_evidence_failed
                    .store(true, std::sync::atomic::Ordering::SeqCst);
                self.remember_failure(format!("background evidence append failed: {error}"));
                self.kill_switch.cancel();
            }
        }
    }

    fn status(&self) -> Option<String> {
        self.status
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    async fn wait_for_settlement(&self) -> bool {
        let deadline = tokio::time::Instant::now() + BG_GRACE;
        loop {
            // Subscribe before inspecting state: Notify::notify_waiters does
            // not retain a wakeup for a waiter created after completion.
            let notified = self.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.status().is_some() {
                return true;
            }
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return false;
            }
            let _ = tokio::time::timeout(remaining, notified).await;
        }
    }

    async fn finish_partial_output(&self) {
        let partial = {
            let mut lines = self
                .output_lines
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !lines.pending.is_empty() || lines.truncated {
                let mut line = std::mem::take(&mut lines.pending);
                if std::mem::take(&mut lines.truncated) {
                    line.push('…');
                }
                self.prepare_line_fact(&line, None)
            } else {
                None
            }
        };
        if let Some(fact) = partial {
            self.append_batch_async(vec![fact]).await;
        }
    }

    async fn finish_unstarted(&self, status: String) {
        let status = truncate_utf8(&status, BG_MAX_LINE_BYTES);
        self.process_released
            .store(true, std::sync::atomic::Ordering::SeqCst);
        *self
            .status
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(status.clone());
        self.emit_end(BackgroundDisposition::Failed, None, &status)
            .await;
        self.notify.notify_waiters();
    }

    async fn finish(&self, status: String, mut metadata: serde_json::Value) {
        let status = truncate_utf8(&status, BG_MAX_LINE_BYTES);
        let disposition = metadata
            .get("disposition")
            .and_then(serde_json::Value::as_str)
            .and_then(|value| BackgroundDisposition::parse(value).ok());
        let exit_code = metadata
            .get("exit_code")
            .and_then(serde_json::Value::as_i64)
            .and_then(|value| i32::try_from(value).ok());
        self.finish_partial_output().await;
        self.drain_pending_appends().await;
        let retained = !self
            .output_evidence_failed
            .load(std::sync::atomic::Ordering::SeqCst);
        metadata["output_facts_retained"] = serde_json::json!(retained);
        if !retained {
            // A transient append failure can recover before the terminal is
            // written. Persist its failure instead of losing it on restart.
            metadata["disposition"] = serde_json::json!(BackgroundDisposition::Unknown.as_str());
            metadata["process_settled"] = serde_json::json!(false);
            metadata["process_settlement_basis"] =
                serde_json::json!(ProcessSettlementBasis::Unproven.as_str());
        }
        let process_released = metadata
            .get("process_released")
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(false);
        self.process_released
            .store(process_released, std::sync::atomic::Ordering::SeqCst);
        let seq = self
            .emitted
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst)
            + 1;
        let mut fact = background_output_fact(&self.name, &status, seq, Some("exited"), None);
        if let Some(fields) = metadata.as_object() {
            for (key, value) in fields {
                fact.payload[key] = value.clone();
            }
        }
        self.append_batch_async(vec![self.stamp_fact(fact)]).await;
        // The terminal records the actual process exit. A failed observation
        // still makes the task unsuccessful for the host and completion gate.
        let (disposition, status) = if metadata["observation_incomplete"] == true
            || self
                .output_evidence_failed
                .load(std::sync::atomic::Ordering::SeqCst)
        {
            (
                BackgroundDisposition::Unknown,
                self.failure().unwrap_or(status),
            )
        } else {
            (
                disposition.unwrap_or(BackgroundDisposition::Unknown),
                status,
            )
        };
        *self
            .status
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(status.clone());
        self.emit_end(disposition, exit_code, &status).await;
        self.notify.notify_waiters();
    }
}

fn unix_now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0)
}

#[async_trait]
impl CommandOutputObserver for BackgroundTask {
    async fn on_output_delta(&self, delta: &str) {
        self.observed_output_bytes.fetch_add(
            u64::try_from(delta.len()).unwrap_or(u64::MAX),
            std::sync::atomic::Ordering::Relaxed,
        );
        let facts = {
            let mut lines = self
                .output_lines
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let mut batch = Vec::new();
            // A producer can emit an arbitrarily long unterminated line. Keep
            // bounded UTF-8 state while continuing to drain the sandbox observer.
            for character in delta.chars() {
                if character == '\n' {
                    let mut line = std::mem::take(&mut lines.pending);
                    if std::mem::take(&mut lines.truncated) {
                        line.push('…');
                    }
                    if let Some(fact) = self.prepare_line_fact(line.trim_end_matches('\r'), None) {
                        batch.push(fact);
                    }
                } else if !lines.truncated {
                    if lines.pending.len() + character.len_utf8() <= BG_MAX_LINE_BYTES {
                        lines.pending.push(character);
                    } else {
                        lines.truncated = true;
                    }
                }
            }
            batch
        };
        self.append_batch_async(facts).await;
    }

    async fn on_output_complete(&self, summary: &CommandOutputSummary) {
        *self
            .output_summary
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(*summary);
    }
}

fn truncate_utf8(value: &str, max: usize) -> String {
    if value.len() <= max {
        return value.to_string();
    }
    let mut boundary = max;
    while !value.is_char_boundary(boundary) {
        boundary -= 1;
    }
    format!("{}…", &value[..boundary])
}

/// Live background tasks keyed by owning Run (instance id) then task name.
#[derive(Default)]
struct BackgroundRuns(std::sync::Mutex<HashMap<uuid::Uuid, HashMap<String, Arc<BackgroundTask>>>>);

impl BackgroundRuns {
    fn names_for(&self, run: uuid::Uuid) -> Vec<String> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&run)
            .map(|tasks| tasks.keys().cloned().collect())
            .unwrap_or_default()
    }

    fn insert(&self, run: uuid::Uuid, task: Arc<BackgroundTask>) -> bool {
        let mut runs = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let tasks = runs.entry(run).or_default();
        if let Some(existing) = tasks.get(&task.name) {
            if !existing.is_settled_exited() {
                return false;
            }
            tasks.remove(&task.name);
        }
        if tasks.len() >= BG_PER_RUN_CEILING {
            // Reclaim one cleanly settled exited slot before enforcing the live ceiling.
            if let Some(reclaimable) = tasks
                .iter()
                .find(|(_, candidate)| candidate.is_settled_exited())
                .map(|(name, _)| name.clone())
            {
                tasks.remove(&reclaimable);
            } else {
                return false;
            }
        }
        tasks.insert(task.name.clone(), task);
        true
    }

    fn get(&self, run: uuid::Uuid, name: &str) -> Option<Arc<BackgroundTask>> {
        self.0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&run)
            .and_then(|tasks| tasks.get(name).cloned())
    }

    fn remove(&self, run: uuid::Uuid, name: &str, task_id: &str) {
        let mut runs = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(tasks) = runs.get_mut(&run) {
            if tasks.get(name).is_some_and(|task| task.task_id == task_id) {
                tasks.remove(name);
            }
            if tasks.is_empty() {
                runs.remove(&run);
            }
        }
    }
}

/// The Run-owned settlement effect: terminate the task, let the reaper land
/// the final `exited` fact, and only then allow the Run to complete. A task
/// that refuses to die inside the grace window refuses the Run's successful
/// completion instead of leaking silently.
struct BackgroundSettlementEffect {
    runs: Arc<BackgroundRuns>,
    run: uuid::Uuid,
    task: Arc<BackgroundTask>,
}

#[async_trait]
impl crate::capability::CapabilityEffect for BackgroundSettlementEffect {
    fn name(&self) -> &str {
        "background-process-settlement"
    }

    async fn close(self: Box<Self>) -> Result<(), crate::capability::CapabilityEffectError> {
        self.task.kill_switch.cancel();
        if !self.task.wait_for_settlement().await {
            return Err(crate::capability::CapabilityEffectError::new(format!(
                "background task '{}' did not settle within the grace window",
                self.task.name
            )));
        }
        self.task.clear_canceller().await;
        self.runs
            .remove(self.run, &self.task.name, &self.task.task_id);
        if let Some(failure) = self.task.failure() {
            return Err(if self.task.is_process_released() {
                crate::capability::CapabilityEffectError::settled_with_diagnostic(failure)
            } else {
                crate::capability::CapabilityEffectError::new(failure)
            });
        }
        Ok(())
    }
}

pub struct BackgroundTool {
    runs: Arc<BackgroundRuns>,
    tracker: Option<Arc<crate::subagent_task_tracker::InMemorySubagentTaskTracker>>,
}

impl Default for BackgroundTool {
    fn default() -> Self {
        Self {
            runs: Arc::new(BackgroundRuns::default()),
            tracker: None,
        }
    }
}

impl BackgroundTool {
    pub(crate) fn with_subagent_tracker(
        tracker: Arc<crate::subagent_task_tracker::InMemorySubagentTaskTracker>,
    ) -> Self {
        Self {
            runs: Arc::new(BackgroundRuns::default()),
            tracker: Some(tracker),
        }
    }
}

#[async_trait]
impl Tool for BackgroundTool {
    fn name(&self) -> &str {
        "background"
    }

    fn description(&self) -> &str {
        "Sandboxed background cmd (<=4/Run, 256 lines, default 1h, max 8h): start (streams next turn, stops on Run end), tail, extend, or stop."
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["start", "tail", "extend", "stop"]
                },
                "name": {
                    "type": "string",
                    "description": "Unique task name."
                },
                "command": {
                    "type": "string",
                    "description": "Shell cmd (start)."
                },
                "execution_timeout_ms": {
                    "type": "integer",
                    "description": "Execution lifetime (start) or extension increment (extend) in ms (default 3600000, min 1000, max 28800000)."
                },
                "wait_for": {
                    "type": "string",
                    "description": "Tail until line matches."
                },
                "timeout_ms": {
                    "type": "integer",
                    "description": "Tail wait ms for wait_for (default 5000) or next output/exit when wait_for is omitted (max 30000)."
                }
            },
            "required": ["action", "name"]
        })
    }

    fn capabilities(&self, args: &serde_json::Value) -> crate::tools::ToolCapabilities {
        if args.get("action").and_then(serde_json::Value::as_str) == Some("tail") {
            return crate::tools::ToolCapabilities::read_only();
        }
        crate::tools::ToolCapabilities::conservative()
    }

    fn validate_execution_available(
        &self,
        args: &serde_json::Value,
        ctx: &ToolContext,
    ) -> anyhow::Result<()> {
        // An unavailable command backend must not open an observation debt.
        // Tail and stop remain available for cleanup of existing children.
        if args.get("action").and_then(serde_json::Value::as_str) != Some("start") {
            return Ok(());
        }
        let Some(sandbox) = &ctx.sandbox else {
            anyhow::bail!("background execution requires a configured sandbox");
        };
        sandbox.validate_execution_available()?;
        anyhow::ensure!(
            sandbox.supports_background_execution(),
            "this sandbox backend does not support background execution; run commands in the foreground with 'bash' instead and do not retry 'background'"
        );
        Ok(())
    }

    async fn execute(
        &self,
        args: &serde_json::Value,
        ctx: &ToolContext,
    ) -> anyhow::Result<ToolOutput> {
        let action = args.get("action").and_then(|v| v.as_str()).unwrap_or("");
        let name = args
            .get("name")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|name| !name.is_empty());
        let Some(name) = name else {
            return Ok(ToolOutput::error(
                "name parameter is required (non-empty task name)",
            ));
        };
        if name.len() > BG_MAX_TASK_NAME_BYTES {
            return Ok(ToolOutput::error(format!(
                "background task name exceeds the {BG_MAX_TASK_NAME_BYTES}-byte bound"
            )));
        }
        match action {
            "start" => self.start(args, name, ctx).await,
            "tail" => self.tail(args, name, ctx).await,
            "extend" => self.extend(args, name, ctx).await,
            "stop" => self.stop(name, ctx).await,
            other => Ok(ToolOutput::error(format!(
                "unknown action '{other}': the closed set is start, tail, extend, stop"
            ))),
        }
    }
}

impl BackgroundTool {
    async fn start(
        &self,
        args: &serde_json::Value,
        name: &str,
        ctx: &ToolContext,
    ) -> anyhow::Result<ToolOutput> {
        let Some(run) = ctx.capability_run_instance_id().ok() else {
            return Ok(ToolOutput::error(
                "background execution requires a Run-owned capability context; \
                 this context owns no Run, and an unowned background process \
                 would be a leak. Run the command in the foreground instead.",
            ));
        };
        let Some(source_run) = ctx
            .run_id()
            .filter(|run| !run.trim().is_empty() && run.len() <= 1_024)
        else {
            return Ok(ToolOutput::error(
                "background execution requires an admitted source Run identity",
            ));
        };
        let Some(log) = ctx.fact_log.clone() else {
            return Ok(ToolOutput::error(
                "background execution requires the Run's shared fact log; \
                 this context does not carry one",
            ));
        };
        let Some(session_id) = ctx.session_id.as_deref() else {
            return Ok(ToolOutput::error(
                "background execution requires a session identity",
            ));
        };
        let Some(command) = args.get("command").and_then(|v| v.as_str()) else {
            return Ok(ToolOutput::error(
                "command parameter is required for background start",
            ));
        };
        let Some(sandbox) = ctx
            .sandbox
            .clone()
            .filter(|sandbox| sandbox.supports_background_execution())
        else {
            let message = "background execution requires a configured sandbox with streaming output, capture accounting, and cancellation guarantees; this backend does not support background execution";
            let mut output = ToolOutput::error(message);
            output.error_kind = Some(ToolErrorKind::Unsupported {
                message: message.to_string(),
            });
            return Ok(output);
        };
        if ctx.workspace_services.local_root().is_none() {
            return Ok(ToolOutput::error(
                "background execution requires an observable local workspace",
            ));
        }
        if let Err(error) = ctx
            .workspace_operation(crate::capability::WorkspaceOperation::Execute)
            .and_then(|access| access.check())
        {
            return Ok(ToolOutput::error(format!(
                "background execution workspace authority is unavailable: {error}"
            )));
        }
        let Some(capability) = ctx.capability_context() else {
            return Ok(ToolOutput::error(
                "background execution requires a live Run owner",
            ));
        };
        let run_cancellation = match capability.background_scope().cancellation() {
            Ok(cancellation) => cancellation,
            Err(error) => {
                return Ok(ToolOutput::error(format!(
                    "background Run owner is unavailable: {error}"
                )));
            }
        };
        let requested_timeout_ms = match parse_execution_timeout_ms(args) {
            Ok(ms) => ms,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let requested_sandbox_ceiling =
            BG_MAX_EXECUTION_TIMEOUT_MS.saturating_add(BG_SANDBOX_TIMEOUT_HEADROOM_MS);
        let sandbox_timeout_ms = match sandbox.effective_timeout_ms(requested_sandbox_ceiling) {
            Ok(cap) if cap > 0 => cap,
            Ok(_) => requested_sandbox_ceiling,
            Err(error) => {
                return Ok(ToolOutput::error(format!(
                    "background execution timeout policy refused request: {error}"
                )));
            }
        };
        // Keep the outer renewable deadline strictly below the sandbox's own
        // timer whenever the sandbox has a finite cap, so deadline expiry runs
        // `drop(execution)` under `BackendDropContract` rather than racing the
        // inner sandbox timeout.
        let max_execution_ms = if sandbox_timeout_ms > BG_SANDBOX_TIMEOUT_HEADROOM_MS {
            (sandbox_timeout_ms - BG_SANDBOX_TIMEOUT_HEADROOM_MS).min(BG_MAX_EXECUTION_TIMEOUT_MS)
        } else {
            sandbox_timeout_ms
                .saturating_sub(1_000)
                .clamp(1, BG_MAX_EXECUTION_TIMEOUT_MS)
        };
        let execution_timeout_ms = requested_timeout_ms.min(max_execution_ms);

        let existing = self.runs.names_for(run);
        if let Some(prev) = self.runs.get(run, name) {
            if !prev.is_settled_exited() {
                return Ok(ToolOutput::error(format!(
                    "a background task named '{name}' already exists in this Run; names are unique per Run"
                )));
            }
        }
        let active_names: Vec<String> = existing
            .iter()
            .filter(|candidate| {
                candidate.as_str() != name
                    && self
                        .runs
                        .get(run, candidate)
                        .is_some_and(|candidate_task| !candidate_task.is_settled_exited())
            })
            .cloned()
            .collect();
        if active_names.len() >= BG_PER_RUN_CEILING {
            return Ok(ToolOutput::error(format!(
                "this Run already owns {}/{} background tasks ({}); the per-Run ceiling is a bound, not a queue — stop one before starting another",
                active_names.len(),
                BG_PER_RUN_CEILING,
                active_names.join(", ")
            )));
        }

        let task_id = format!("background-{}", uuid::Uuid::new_v4());
        let task = Arc::new(BackgroundTask::new(
            name.to_string(),
            task_id.clone(),
            source_run.to_string(),
            run,
            log,
            crate::fact_control::thread_for_session(session_id),
            session_id.to_string(),
            command.to_string(),
            ctx.agent_event_tx.clone(),
            self.tracker.clone(),
            execution_timeout_ms,
            max_execution_ms,
        ));

        if !self.runs.insert(run, Arc::clone(&task)) {
            return Ok(ToolOutput::error(format!(
                "background task '{name}' lost the admission race in this Run"
            )));
        }
        // Both the worker and its settlement acknowledgment belong to the
        // Run before the sandbox can acquire a process.
        if let Err(error) = ctx.register_run_capability_effect(BackgroundSettlementEffect {
            runs: Arc::clone(&self.runs),
            run,
            task: Arc::clone(&task),
        }) {
            self.runs.remove(run, name, &task_id);
            return Ok(ToolOutput::error(format!(
                "background settlement could not be registered to the Run: {error}"
            )));
        }
        crate::porcelain::reserve_workspace_child_with_settlement(
            &task_id,
            task.kill_switch.clone(),
        );
        task.register_canceller().await;
        task.emit_start().await;
        let worker = execute_background(
            Arc::clone(&task),
            sandbox,
            command.to_string(),
            ctx.clone(),
            run_cancellation,
            sandbox_timeout_ms,
        );
        if let Err(error) = capability
            .background_scope()
            .spawn_task(task_id.clone(), worker)
        {
            crate::porcelain::settle_workspace_child_paths(&task_id, Vec::new());
            let _ = crate::porcelain::take_settled_workspace_child(&task_id);
            task.finish_unstarted(format!("worker admission refused: {error}"))
                .await;
            task.clear_canceller().await;
            self.runs.remove(run, name, &task_id);
            return Ok(ToolOutput::error(format!(
                "background worker could not be registered to the Run: {error}"
            ))
            .with_metadata(serde_json::json!({ "command_started": false })));
        }

        Ok(ToolOutput::success(format!(
            "Started background task '{name}' (timeout {}ms, max {}ms). Output lines arrive as facts and reach you on your next turn; call background tail (name: {name}) to read the retained window or wait for a pattern, or background extend (name: {name}) to renew before expiry. The task is terminated when this Run completes.",
            execution_timeout_ms,
            max_execution_ms
        ))
        .with_metadata(serde_json::json!({
            "name": name,
            "run": run.to_string(),
            "source_run": source_run,
            "workspace_child": task_id,
            "execution_timeout_ms": execution_timeout_ms,
            "max_execution_timeout_ms": max_execution_ms,
        })))
    }

    async fn tail(
        &self,
        args: &serde_json::Value,
        name: &str,
        ctx: &ToolContext,
    ) -> anyhow::Result<ToolOutput> {
        let Some(run) = ctx.capability_run_instance_id().ok() else {
            return Ok(ToolOutput::error(
                "background tail requires a Run-owned capability context",
            ));
        };
        let Some(task) = self.runs.get(run, name) else {
            let names = self.runs.names_for(run);
            return Ok(ToolOutput::error(format!(
                "no background task named '{name}' in this Run{}",
                if names.is_empty() {
                    String::new()
                } else {
                    format!("; live tasks: {}", names.join(", "))
                }
            )));
        };
        let wait_for = args.get("wait_for").and_then(|v| v.as_str());
        let explicit_timeout_ms = args.get("timeout_ms").and_then(|v| v.as_u64());
        let timeout_ms = explicit_timeout_ms
            .unwrap_or(5_000)
            .min(BG_TAIL_MAX_WAIT_MS);
        let cancellation = ctx.cancellation_token();
        if let Some(pattern) = wait_for {
            let deadline = tokio::time::Instant::now() + Duration::from_millis(timeout_ms);
            loop {
                let notified = task.notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                let matched = {
                    let ring = task
                        .ring
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    ring.iter().any(|line| line.contains(pattern))
                };
                if matched || task.status().is_some() || cancellation.is_cancelled() {
                    break;
                }
                if tokio::time::Instant::now() >= deadline {
                    break;
                }
                let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
                tokio::select! {
                    biased;
                    _ = cancellation.cancelled() => break,
                    _ = tokio::time::timeout(remaining, notified) => {}
                }
            }
        } else if let Some(wait_ms) = explicit_timeout_ms.filter(|&ms| ms > 0) {
            let initial_emitted = task.emitted.load(std::sync::atomic::Ordering::Relaxed);
            let deadline = tokio::time::Instant::now()
                + Duration::from_millis(wait_ms.min(BG_TAIL_MAX_WAIT_MS));
            loop {
                let notified = task.notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                if task.emitted.load(std::sync::atomic::Ordering::Relaxed) > initial_emitted
                    || task.status().is_some()
                    || cancellation.is_cancelled()
                    || tokio::time::Instant::now() >= deadline
                {
                    break;
                }
                let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
                tokio::select! {
                    biased;
                    _ = cancellation.cancelled() => break,
                    _ = tokio::time::timeout(remaining, notified) => {}
                }
            }
        }
        let lines: Vec<String> = task
            .ring
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
            .cloned()
            .collect();
        let found = wait_for.is_some_and(|pattern| lines.iter().any(|line| line.contains(pattern)));
        let body = render_window(&lines, BG_TAIL_OUTPUT_CAP);
        let status = task.status();
        let mut output = format!("background '{name}' (last {} lines):\n{body}", lines.len());
        if let Some(pattern) = wait_for {
            output.push_str(&format!(
                "\npattern '{pattern}': {}",
                if found { "seen" } else { "not seen" }
            ));
        }
        let remaining_ms = status.is_none().then(|| task.remaining_ms());
        match status {
            Some(status) => output.push_str(&format!("\nstatus: {status}")),
            None => {
                let remaining = remaining_ms.unwrap_or(0);
                output.push_str(&format!(
                    "\nstatus: running (remaining: {}s)",
                    remaining / 1_000
                ));
                if remaining <= BG_EXPIRY_WARNING_MS {
                    output.push_str(&format!(
                        "\nwarning: background task '{name}' is nearing its execution deadline; call background extend (name: {name}) to renew before expiry"
                    ));
                }
            }
        }
        let result = if let Some(failure) = task.failure() {
            ToolOutput::error(format!("{output}\nevidence failure: {failure}"))
        } else {
            ToolOutput::success(output)
        };
        Ok(result.with_metadata(serde_json::json!({
            "name": name,
            "found": found,
            "remaining_ms": remaining_ms,
        })))
    }

    async fn extend(
        &self,
        args: &serde_json::Value,
        name: &str,
        ctx: &ToolContext,
    ) -> anyhow::Result<ToolOutput> {
        let Some(run) = ctx.capability_run_instance_id().ok() else {
            return Ok(ToolOutput::error(
                "background extend requires a Run-owned capability context",
            ));
        };
        let Some(task) = self.runs.get(run, name) else {
            let names = self.runs.names_for(run);
            return Ok(ToolOutput::error(format!(
                "no background task named '{name}' in this Run{}",
                if names.is_empty() {
                    String::new()
                } else {
                    format!("; live tasks: {}", names.join(", "))
                }
            )));
        };
        let additional_ms = match parse_execution_timeout_ms(args) {
            Ok(ms) => ms,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        match task.extend_deadline(additional_ms) {
            Ok(remaining_ms) => Ok(ToolOutput::success(format!(
                "Extended background task '{name}' deadline; remaining: {}ms.",
                remaining_ms
            ))
            .with_metadata(serde_json::json!({
                "name": name,
                "remaining_ms": remaining_ms,
            }))),
            Err(message) => Ok(ToolOutput::error(message)),
        }
    }

    async fn stop(&self, name: &str, ctx: &ToolContext) -> anyhow::Result<ToolOutput> {
        let Some(run) = ctx.capability_run_instance_id().ok() else {
            return Ok(ToolOutput::error(
                "background stop requires a Run-owned capability context",
            ));
        };
        let Some(task) = self.runs.get(run, name) else {
            let names = self.runs.names_for(run);
            return Ok(ToolOutput::error(format!(
                "no background task named '{name}' in this Run{}",
                if names.is_empty() {
                    String::new()
                } else {
                    format!("; live tasks: {}", names.join(", "))
                }
            )));
        };
        task.kill_switch.cancel();
        task.wait_for_settlement().await;
        let lines: Vec<String> = task
            .ring
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
            .cloned()
            .collect();
        let body = render_window(&lines, BG_TAIL_OUTPUT_CAP);
        let Some(status) = task.status() else {
            return Ok(ToolOutput::error(format!(
                "background task '{name}' did not settle within the grace window"
            )));
        };
        if let Some(failure) = task.failure() {
            return Ok(ToolOutput::error(format!(
                "background task '{name}' settled without complete evidence: {failure}"
            )));
        }
        self.runs.remove(run, name, &task.task_id);
        Ok(ToolOutput::success(format!(
            "Stopped background task '{name}'.\nstatus: {status}\nlast {} lines:\n{body}",
            lines.len()
        ))
        .with_metadata(serde_json::json!({ "name": name })))
    }
}

struct BackgroundObservation {
    paths: Vec<String>,
    effects: aster_effect::ToolEffectObservationV1,
    attempts: u8,
    timed_out: bool,
}

impl BackgroundObservation {
    fn unstarted() -> Self {
        Self {
            paths: Vec::new(),
            effects: aster_effect::ToolEffectObservationV1::complete(Vec::new()),
            attempts: 0,
            timed_out: false,
        }
    }

    fn incomplete(&self) -> bool {
        self.timed_out
            || (self.effects.completeness == aster_effect::ToolObservationCompleteness::Incomplete
                && !self.effects.budget_exceeded)
            || self.effects.validate().is_err()
    }
}

/// The single deadline covers scans, byte reads and backoff. A metadata cap
/// belongs to the run scan and cannot be repaired by repeating this read.
async fn observe_background_workspace<F>(
    task: &BackgroundTask,
    workspace: &std::path::Path,
    budget: Duration,
    mut inspect: impl FnMut() -> F,
) -> BackgroundObservation
where
    F: std::future::Future<Output = crate::porcelain::PathDelta>,
{
    let mut observation = BackgroundObservation::unstarted();
    let observed = tokio::time::timeout(budget, async {
        for attempt in 1..=BG_OBSERVE_ATTEMPTS {
            if attempt > 1 {
                task.emit_observation_retry(attempt).await;
                tokio::time::sleep(Duration::from_millis(25 * u64::from(attempt - 1))).await;
            }
            observation.attempts = attempt;
            let mut delta = inspect().await;
            // A failed scan may already have identified some writes. Re-read
            // their final bytes even if a later scan omitted a reverted path.
            delta.paths.append(&mut observation.paths);
            delta.paths.sort();
            delta.paths.dedup();
            observation.paths.clone_from(&delta.paths);
            let root = workspace.to_path_buf();
            observation.effects = tokio::task::spawn_blocking(move || {
                crate::porcelain::observe_path_effects(&root, delta)
            })
            .await
            .unwrap_or_else(|_| {
                aster_effect::ToolEffectObservationV1::incomplete(
                    "background workspace observation worker failed",
                )
            });
            if !observation.incomplete() {
                break;
            }
        }
    })
    .await;
    if observed.is_err() {
        if !observation.incomplete() {
            observation.effects = aster_effect::ToolEffectObservationV1::incomplete(
                "background workspace observation timed out",
            );
        }
        observation.timed_out = true;
    }
    observation
}

/// The Run supervisor owns this worker. Dropping the execution future is
/// supported only by backends that explicitly guarantee descendant cleanup.
async fn execute_background(
    task: Arc<BackgroundTask>,
    sandbox: Arc<dyn crate::sandbox::BashSandbox>,
    command: String,
    ctx: ToolContext,
    run_cancellation: tokio_util::sync::CancellationToken,
    sandbox_timeout_ms: u64,
) -> Result<(), crate::capability::CapabilityEffectError> {
    let mut child_guard = crate::porcelain::WorkspaceChildGuard::new(&task.task_id);
    let watch_cancel = tokio_util::sync::CancellationToken::new();
    let watch_cancel_guard = watch_cancel.clone();
    let run_cancel_for_watch = run_cancellation.clone();
    let kill_switch_for_watch = task.kill_switch.clone();
    let cancel_forwarder = tokio::spawn(async move {
        tokio::select! {
            biased;
            _ = run_cancel_for_watch.cancelled() => watch_cancel_guard.cancel(),
            _ = kill_switch_for_watch.cancelled() => watch_cancel_guard.cancel(),
            _ = watch_cancel_guard.cancelled() => {}
        }
    });
    let span = if run_cancellation.is_cancelled() || task.kill_switch.is_cancelled() {
        None
    } else {
        let span =
            super::bash::CommandSpan::begin_cancellable(ctx.workspace.as_path(), &watch_cancel)
                .await;
        if run_cancellation.is_cancelled() || task.kill_switch.is_cancelled() {
            None
        } else {
            Some(span)
        }
    };
    watch_cancel.cancel();
    cancel_forwarder.abort();
    let (result, cancelled, deadline_reached) = match span.as_ref() {
        Some(span) => {
            let mut execution = Box::pin(sandbox.exec(crate::sandbox::SandboxCommandRequest {
                command: super::bash::command_for_sandbox(&command),
                guest_workspace: "/workspace".to_string(),
                timeout_ms: sandbox_timeout_ms,
                output_observer: Some(Arc::clone(&task) as Arc<dyn CommandOutputObserver>),
                env: span.env(ctx.command_env.clone()),
            }));
            let outcome = loop {
                let deadline_notified = task.deadline_notify.notified();
                tokio::pin!(deadline_notified);
                deadline_notified.as_mut().enable();
                let current_deadline = task.current_deadline();
                tokio::select! {
                    biased;
                    _ = run_cancellation.cancelled() => break (None, true, false),
                    _ = task.kill_switch.cancelled() => break (None, true, false),
                    _ = tokio::time::sleep_until(current_deadline) => {
                        if tokio::time::Instant::now() >= task.current_deadline() {
                            break (None, false, true);
                        }
                    }
                    _ = deadline_notified => continue,
                    result = &mut execution => break (Some(result), false, false),
                }
            };
            // Release the native process-group guard before observing final paths.
            drop(execution);
            outcome
        }
        None => (None, true, false),
    };
    // Cancellation stops execution, not the final read of its side effects.
    // Reuse the original baseline, never submit the command a second time.
    let observation = match &span {
        Some(span) => {
            observe_background_workspace(&task, ctx.workspace.as_path(), BG_OBSERVE_BUDGET, || {
                span.finish_observed(&ctx)
            })
            .await
        }
        None => BackgroundObservation::unstarted(),
    };
    let observation_incomplete = observation.incomplete();
    let effects = observation.effects;
    // Derive fact `changed_paths` strictly from `effects.changes` (matching `subagent.settled`)
    // so `budget_exceeded` builds (>MAX_TOOL_EFFECT_PATHS) never fail `paths_match` in receipts.
    let effect_paths: Vec<String> = effects
        .changes
        .iter()
        .map(|change| change.path.clone())
        .collect();
    let paths = observation.paths;
    if observation_incomplete {
        task.remember_failure(format!(
            "background workspace observation is incomplete (task {}, attempts {}, timed out {})",
            task.task_id, observation.attempts, observation.timed_out
        ));
    }
    let summary = *task
        .output_summary
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let refused_before_start = matches!(
        &result,
        Some(Err(error))
            if crate::sandbox::native::is_native_process_lifetime_unqualified(error)
                || crate::sandbox::native::is_native_pre_spawn_refused(error)
    );
    // Only positive backend release evidence can let the owner go. A failed
    // read after that point still blocks verification of this workspace child.
    let process_released = refused_before_start
        || cancelled
        || deadline_reached
        || matches!(&result, Some(Ok(output)) if !output.timed_out && output.exit_code >= -1);
    let (status, exit_code, timed_out, disposition) = match result {
        Some(Ok(output)) => {
            if summary.is_none() {
                task.remember_failure(
                    "sandbox omitted background output capture accounting".to_string(),
                );
            }
            // The native adapter uses -1 when a signal exit has no POSIX exit
            // code. When the execution future returned cleanly with complete
            // output accounting and complete workspace observation, account for
            // it distinctly as `Signalled` rather than triggering a global
            // `Unknown` lockout; corrupt negative codes (< -1) or missing
            // evidence still fail closed as `Unknown`.
            let exit_code = (output.exit_code >= 0).then_some(output.exit_code);
            let signalled_exit = !output.timed_out && output.exit_code == -1;
            if exit_code.is_none() && !signalled_exit {
                task.remember_failure(format!(
                    "sandbox omitted a known background exit code (task {})",
                    task.task_id
                ));
            }
            let status = if output.timed_out {
                // A sandbox timeout returned normally, so the outer deadline
                // never exercised the backend's drop contract.
                task.remember_failure(format!(
                    "sandbox timed out without proving background process release (task {})",
                    task.task_id
                ));
                "sandbox timed out".to_string()
            } else if signalled_exit {
                "terminated by signal".to_string()
            } else {
                format!("exit status {}", output.exit_code)
            };
            let disposition = if output.timed_out {
                BackgroundDisposition::TimedOut
            } else if summary.is_none() || (signalled_exit && observation_incomplete) {
                BackgroundDisposition::Unknown
            } else if signalled_exit {
                BackgroundDisposition::Signalled
            } else if exit_code.is_none() {
                BackgroundDisposition::Unknown
            } else {
                BackgroundDisposition::Completed
            };
            (status, exit_code, output.timed_out, disposition)
        }
        Some(Err(error)) if refused_before_start => {
            // No process was created. Do not remember this as missing
            // execution evidence; a genuine workspace-watch failure above
            // remains the only uncertainty.
            (
                error.to_string(),
                None,
                false,
                BackgroundDisposition::Failed,
            )
        }
        Some(Err(error)) => {
            task.remember_failure(format!("sandbox background execution failed: {error}"));
            (
                format!("execution failed: {error}"),
                None,
                false,
                BackgroundDisposition::Failed,
            )
        }
        None if cancelled => (
            "terminated by request".to_string(),
            None,
            false,
            if observation_incomplete {
                BackgroundDisposition::Unknown
            } else {
                BackgroundDisposition::Cancelled
            },
        ),
        None => (
            "background execution timed out".to_string(),
            None,
            deadline_reached,
            if observation_incomplete {
                BackgroundDisposition::Unknown
            } else {
                BackgroundDisposition::TimedOut
            },
        ),
    };
    let settlement_basis = if refused_before_start && !observation_incomplete {
        ProcessSettlementBasis::AdmissionRefused
    } else {
        match disposition {
            BackgroundDisposition::Completed | BackgroundDisposition::Signalled => {
                ProcessSettlementBasis::ExecutionReturned
            }
            BackgroundDisposition::Cancelled => ProcessSettlementBasis::BackendDropContract,
            // Only the outer renewable deadline invokes `drop(execution)` under
            // the opted-in backend's explicit drop contract (and when workspace
            // observation is incomplete, `disposition` is already `Unknown`).
            // An inner sandbox `output.timed_out == true` without outer drop stays `Unproven`.
            BackgroundDisposition::TimedOut if deadline_reached && !observation_incomplete => {
                ProcessSettlementBasis::BackendDropContract
            }
            BackgroundDisposition::Failed
            | BackgroundDisposition::TimedOut
            | BackgroundDisposition::Unknown => ProcessSettlementBasis::Unproven,
        }
    };
    let process_settled = settlement_basis != ProcessSettlementBasis::Unproven;
    let capture = summary.map(|summary| {
        serde_json::json!({
            "total_bytes": summary.total_bytes,
            "captured_bytes": summary.captured_bytes,
            "truncated": summary.truncated,
            "discarded_bytes": summary.discarded_bytes(),
            "timed_out": summary.timed_out,
        })
    });
    task.finish(
        status,
        serde_json::json!({
            "workspace_child": task.task_id,
            "changed_paths": effect_paths,
            "observation_incomplete": observation_incomplete,
            "observation_attempts": observation.attempts,
            "observation_timed_out": observation.timed_out,
            "effects": effects,
            "exit_code": exit_code,
            "cancelled": cancelled,
            "timed_out": timed_out,
            "disposition": disposition.as_str(),
            "process_settled": process_settled,
            "process_released": process_released,
            "process_settlement_basis": settlement_basis.as_str(),
            // This worker is reachable only after explicit backend opt-in.
            // drop(execution) above precedes the complete workspace read.
            "execution_future_released": true,
            "output": capture,
            // Cancellation and outer deadline expiry drop the backend future
            // and may leave unread pipe bytes even if a summary arrived first.
            "output_complete": !cancelled && !deadline_reached && summary.is_some(),
            "output_observed_bytes": task.observed_output_bytes.load(std::sync::atomic::Ordering::Relaxed),
        }),
    )
    .await;
    task.clear_canceller().await;
    child_guard.settle_paths(paths);
    match task.failure() {
        Some(failure) => Err(if task.is_process_released() {
            crate::capability::CapabilityEffectError::settled_with_diagnostic(failure)
        } else {
            crate::capability::CapabilityEffectError::new(failure)
        }),
        None => Ok(()),
    }
}

fn parse_execution_timeout_ms(args: &serde_json::Value) -> Result<u64, String> {
    let Some(raw) = args.get("execution_timeout_ms") else {
        return Ok(BG_EXECUTION_TIMEOUT_MS);
    };
    let Some(ms) = raw.as_u64() else {
        return Err(format!(
            "execution_timeout_ms must be an integer between {BG_MIN_EXECUTION_TIMEOUT_MS} and {BG_MAX_EXECUTION_TIMEOUT_MS}"
        ));
    };
    if !(BG_MIN_EXECUTION_TIMEOUT_MS..=BG_MAX_EXECUTION_TIMEOUT_MS).contains(&ms) {
        return Err(format!(
            "execution_timeout_ms must be between {BG_MIN_EXECUTION_TIMEOUT_MS} and {BG_MAX_EXECUTION_TIMEOUT_MS}; got {ms}"
        ));
    }
    Ok(ms)
}

/// Keep the tail of the window within `cap` bytes, dropping whole lines from
/// the front and noting how many went.
fn render_window(lines: &[String], cap: usize) -> String {
    let mut kept: VecDeque<String> = VecDeque::new();
    let mut used = 0usize;
    let mut dropped = 0usize;
    for line in lines {
        let cost = line.len() + 1;
        // Evict from the front until the newest line fits; the window keeps
        // the tail, not the head.
        while used + cost > cap && !kept.is_empty() {
            if let Some(front) = kept.pop_front() {
                used -= front.len() + 1;
                dropped += 1;
            }
        }
        if used + cost > cap {
            // A single line wider than the whole cap: drop it rather than
            // return an unbounded body.
            dropped += 1;
            continue;
        }
        kept.push_back(line.clone());
        used += cost;
    }
    let mut body = kept.into_iter().collect::<Vec<_>>().join("\n");
    if dropped > 0 {
        body = format!("… {dropped} older line(s) dropped\n{body}");
    }
    body
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod timeout_formal_verification;
