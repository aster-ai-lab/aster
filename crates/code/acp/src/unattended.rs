//! `aster-acp --unattended`: one task run with nobody on the other end of
//! the wire, such as a Terminal-Bench trial driven by Harbor's ACP client.
//!
//! Interactive launches never build an [`Unattended`]. With it, the agent
//! answers its own confirmations and questions, keeps harness state outside
//! the graded workspace, and wraps each prompt in the host admission loop the
//! native `terminal_bench_runner` uses.

#[path = "unattended/result.rs"]
pub(crate) mod result;
#[cfg(test)]
#[path = "unattended/tests.rs"]
mod tests;

use anyhow::{bail, Context, Result};
use aster_core::goal_control::GoalContinuationPolicyV1;
use aster_core::verification::{VerificationCheck, VerificationReport, VerificationStatus};
use aster_core::{AgentEvent, AgentStyle, PlanningMode, SessionOptions, SystemPromptSlots};
use std::collections::HashSet;
use std::num::NonZeroU64;
use std::path::PathBuf;
use std::sync::Arc;

use result::{count_artifact_evidence, RunProgress};

/// Same default as the native runner: inside Harbor's outer agent timeout.
pub const DEFAULT_EXECUTION_BUDGET_MS: u64 = 840_000;

/// Every hard threshold the unattended loop enforces, with the reason it
/// exists. Values stay compile-time (specs/010 P3): no runtime surface can
/// widen or narrow them, and each name cites its origin.
pub(crate) struct LoopPolicy {
    /// Idle host stream retries before giving up on the attempt. Origin:
    /// headless stream dropouts on flaky links (PR #8 era).
    pub(crate) host_idle_attempts: usize,
    /// Provider cycles after HTTP retries, isolated from model progress (#295).
    pub(crate) host_provider_attempts: usize,
    /// Unproven stops tolerated before the attempt is treated as
    /// non-terminal. Origin: verifier latency spikes mid-run.
    pub(crate) host_unproven_stops: usize,
    /// Distinct host gate-bind digests allowed in one unattended run.
    /// Origin: #392 — unbounded distinct binds allowed 16-25+ cycle spin loops
    /// when edits kept producing new side-effect files or failing to converge.
    pub(crate) host_max_gate_binds: usize,
    /// Tool rounds inside one unattended attempt. Origin: terminal-bench
    /// long tasks need >50 interactive rounds; 256 leaves 5x headroom.
    pub(crate) max_tool_rounds: usize,
    /// Continuation turns across the attempt. Origin: goal slices
    /// multiplied by per-slice turns observed on bench corpus.
    pub(crate) max_continuation_turns: u32,
}

pub(crate) const LOOP_POLICY: LoopPolicy = LoopPolicy {
    host_idle_attempts: HOST_IDLE_ATTEMPTS,
    host_provider_attempts: HOST_PROVIDER_ATTEMPTS,
    host_unproven_stops: HOST_UNPROVEN_STOPS,
    host_max_gate_binds: HOST_MAX_GATE_BINDS,
    max_tool_rounds: MAX_TOOL_ROUNDS,
    max_continuation_turns: MAX_CONTINUATION_TURNS,
};

/// Retries when a stream makes no new workspace mutation: the model ends
/// before any admission gate, ends idle after a bind, or the stream dies
/// without a terminal event. A distinct mutation digest is progress and does
/// not consume this budget, up to `HOST_MAX_GATE_BINDS`. The same digest twice
/// still fails closed.
const HOST_IDLE_ATTEMPTS: usize = 16;
/// Separate provider cycles after Core's HTTP retries (#295).
const HOST_PROVIDER_ATTEMPTS: usize = 3;
/// A tool call after a host bind is not evidence the task grader would pass.
/// Ask the model to prove the original requirements again, this many times.
const HOST_UNPROVEN_STOPS: usize = 3;
/// Maximum distinct host-bound mutation digests per unattended run (#392).
const HOST_MAX_GATE_BINDS: usize = 8;
/// One streamed model call. The resilience default of 120s cancels a
/// deep-effort turn that is still emitting tokens.
const LLM_TIMEOUT_MS: u64 = 600_000;
const DEFAULT_REASONING_EFFORT: &str = "max";
const MAX_TOOL_ROUNDS: usize = 256;
const MAX_CONTINUATION_TURNS: u32 = 32;
/// Sibling child agents one delegation may run at once.
const MAX_PARALLEL_TASKS: usize = 4;

/// The reply to every `ask_user` question. Nobody is there to answer.
pub(crate) const QUESTION_ANSWER: &str = "Nobody is available to answer. \
Continue with your best judgment from the task instructions.";

/// Shown on every turn. It restates the host's own rule: the host bind is not
/// the grader. It names no task and no hidden check.
const TASK_PROOF_NOTE: &str = "\
Host note: A host admission bind only reopens the completion gate. It is not \
the task grader. Before you stop, re-read every requirement in the task and \
check it with a tool. A check that reports forbidden output, a warning, or a \
failed criterion means that requirement is still open. Change the program \
until every requirement holds at the same time, including on an input the \
task says must work and that is not the unchanged sample. Do not keep \
forbidden output because a sample path appears to need it. Do not stop with \
a status summary. Delete only temporary files you created yourself for a check; \
never remove host runtime or state directories. The tree you leave is what gets \
graded.";

/// The `--unattended` launch: execution budget and optional result record.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unattended {
    pub(crate) max_execution_ms: u64,
    pub(crate) result_file: Option<PathBuf>,
    pub(crate) reasoning_effort: &'static str,
    /// A validated engineering policy name; every session carries its policy.
    pub(crate) engineering_policy: Option<String>,
    /// The first attempt runs as one Core goal slice bound to the task.
    pub(crate) goal_continuation: bool,
}

impl Unattended {
    pub fn new(max_execution_ms: u64, result_file: Option<PathBuf>) -> Result<Self> {
        if max_execution_ms == 0 {
            bail!("--max-execution-ms must be greater than zero");
        }
        Ok(Self {
            max_execution_ms,
            result_file,
            reasoning_effort: DEFAULT_REASONING_EFFORT,
            engineering_policy: Some("engineering-v1".into()),
            goal_continuation: true,
        })
    }

    /// Bind each task as a durable goal and keep admitting slices until the
    /// goal is finished or the host policy stops it.
    pub fn with_goal_continuation(mut self) -> Self {
        self.goal_continuation = true;
        self
    }

    pub fn without_goal_continuation(mut self) -> Self {
        self.goal_continuation = false;
        self
    }

    /// The `goal_control` policy a goal launch needs when the ACL declares
    /// none. Productive slices can continue until the run deadline; three
    /// settled slices without a workspace mutation stop automatic admission.
    pub fn goal_control(&self, now_unix_ms: u64) -> Result<Option<GoalContinuationPolicyV1>> {
        if !self.goal_continuation {
            return Ok(None);
        }
        let deadline = NonZeroU64::new(now_unix_ms.saturating_add(self.max_execution_ms))
            .context("goal deadline needs a positive host clock")?;
        GoalContinuationPolicyV1::until_deadline(deadline)
            .map(Some)
            .map_err(anyhow::Error::from)
    }

    /// Run every session under a named engineering policy (`engineering-v1`).
    pub fn with_engineering_policy(mut self, name: &str) -> Result<Self> {
        if name == "none" {
            self.engineering_policy = None;
            return Ok(self);
        }
        crate::engineering::named_policy(name).map_err(anyhow::Error::msg)?;
        self.engineering_policy = Some(name.to_string());
        Ok(self)
    }

    /// Native effort selection, validated against the model when it is selected.
    pub fn with_reasoning_effort(mut self, effort: &str) -> Result<Self> {
        let level = aster_core::config::ReasoningEffort::parse(&effort.to_ascii_lowercase())?;
        if level == aster_core::config::ReasoningEffort::Ultracode {
            bail!("ultracode is not a native reasoning effort");
        }
        self.reasoning_effort = level.as_str();
        Ok(self)
    }

    /// Core options for every unattended session. Every capability the
    /// interactive host offers stays on — `aster-vec` FTS search, Code
    /// Intelligence, file memory, skills, web tools, delegation — while the
    /// interactive guardrail and skill watching are absent: one asks a person,
    /// the other waits for installs nobody makes. File memory and indexes land
    /// under the private state root, not the graded workspace.
    pub(crate) fn session_options(
        &self,
        session_id: &str,
        model_id: &str,
        skill_dirs: Vec<PathBuf>,
    ) -> Result<SessionOptions, String> {
        let mut options = SessionOptions::new()
            .with_assistant_final_response(true)
            .with_session_id(session_id.to_string())
            .with_model(model_id.to_string())
            .with_confirmation_manager(Arc::new(aster_core::hitl::AutoApproveConfirmation))
            // Task text is arbitrary. Pin the writable general style so words
            // in a task cannot select a read-only style.
            .with_prompt_slots(SystemPromptSlots {
                style: Some(AgentStyle::GeneralPurpose),
                extra: Some(TASK_PROOF_NOTE.to_string()),
                ..SystemPromptSlots::default()
            })
            // The model receives the task verbatim, not a planner rewrite.
            .with_planning_mode(PlanningMode::Disabled)
            .with_reasoning_effort(self.reasoning_effort)
            .with_resilience_defaults()
            .with_llm_api_timeout(LLM_TIMEOUT_MS)
            .with_auto_compact(true)
            .with_max_tool_rounds(LOOP_POLICY.max_tool_rounds)
            .with_max_continuation_turns(LOOP_POLICY.max_continuation_turns)
            .with_code_intelligence()
            .with_manual_delegation_enabled(true)
            .with_auto_delegation_enabled(true)
            .with_auto_parallel_delegation(true)
            .with_max_parallel_tasks(MAX_PARALLEL_TASKS);
        if !skill_dirs.is_empty() {
            options = options.with_skill_dirs(skill_dirs);
        }
        if let Some(name) = &self.engineering_policy {
            options = options.with_work_policy(crate::engineering::named_policy(name)?);
        }
        if self.goal_continuation {
            // A goal slice executes its accepted plan step.
            options = options
                .with_planning_mode(PlanningMode::Enabled)
                .with_goal_tracking(true);
        }
        options.max_execution_time_ms = Some(self.max_execution_ms);
        Ok(options)
    }
}

/// Create a private state root outside the workspace and outside `/tmp`
/// cleanup globs (e.g. `rm -rf /tmp/aster-acp-*`), and make it the
/// process-wide harness state directory. Call once, before any session opens.
pub fn install_state_root() -> Result<PathBuf> {
    install_state_root_with_workspace(None)
}

/// Like [`install_state_root`], additionally ensuring the chosen host state
/// directory never lands inside `workspace` even when `$HOME` points at the
/// graded workspace.
pub fn install_state_root_outside(workspace: &std::path::Path) -> Result<PathBuf> {
    install_state_root_with_workspace(Some(workspace))
}

fn install_state_root_with_workspace(workspace: Option<&std::path::Path>) -> Result<PathBuf> {
    let candidates = unattended_state_parent_candidates(workspace);
    let mut last_error = None;
    for parent in candidates {
        match create_private_run_dir(&parent) {
            Ok(root) => {
                aster_core::state_root::set_state_root_override(&root)?;
                return Ok(root);
            }
            Err(error) => {
                tracing::debug!(
                    parent = %parent.display(),
                    "skipping unusable unattended state parent: {error:#}"
                );
                last_error = Some(error);
            }
        }
    }
    Err(last_error.unwrap_or_else(|| {
        anyhow::anyhow!("no writable directory available for unattended state root")
    }))
}

fn create_private_run_dir(parent: &std::path::Path) -> Result<PathBuf> {
    let mut parent_builder = std::fs::DirBuilder::new();
    parent_builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut parent_builder, 0o700);
    parent_builder
        .create(parent)
        .with_context(|| format!("create unattended state parent {}", parent.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
    }
    let root = parent.join(format!("run-{}", uuid::Uuid::new_v4().simple()));
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder
        .create(&root)
        .with_context(|| format!("create unattended state root {}", root.display()))?;
    Ok(root)
}

fn unattended_state_parent_candidates(workspace: Option<&std::path::Path>) -> Vec<PathBuf> {
    let temp_dir = std::env::temp_dir();
    let workspace =
        workspace.map(|path| std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf()));
    let mut candidates = Vec::new();
    let mut push_isolated = |candidate: PathBuf| {
        if !candidate.is_absolute() {
            return;
        }
        if candidate.starts_with(&temp_dir) {
            return;
        }
        if workspace
            .as_deref()
            .is_some_and(|ws| candidate.starts_with(ws) || ws.starts_with(&candidate))
        {
            return;
        }
        if !candidates.contains(&candidate) {
            candidates.push(candidate);
        }
    };

    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Some(runtime_dir) = nonempty_env_path("XDG_RUNTIME_DIR") {
            push_isolated(runtime_dir.join("aster-host-state"));
        }
        if let Some(state_home) = nonempty_env_path("XDG_STATE_HOME") {
            push_isolated(state_home.join("aster").join("unattended-runs"));
        }
        if let Some(home) = nonempty_env_path("HOME") {
            push_isolated(
                home.join(".local")
                    .join("state")
                    .join("aster")
                    .join("unattended-runs"),
            );
        }
    }

    #[cfg(target_os = "macos")]
    {
        if let Some(home) = nonempty_env_path("HOME") {
            push_isolated(
                home.join("Library")
                    .join("Application Support")
                    .join("Aster")
                    .join("State")
                    .join("unattended-runs"),
            );
        }
    }

    #[cfg(windows)]
    {
        if let Some(local) = nonempty_env_path("LOCALAPPDATA") {
            push_isolated(local.join("Aster").join("State").join("unattended-runs"));
        }
    }

    // Last-resort fallback when no user-private home/runtime directory exists
    // (for example, a minimal read-only rootfs container). Uses a dot-prefixed
    // directory so `/tmp/aster-acp-*` and `/tmp/aster*` globs never match it.
    let fallback = temp_dir.join(".aster-host-state");
    if workspace
        .as_deref()
        .is_none_or(|ws| !fallback.starts_with(ws) && !ws.starts_with(&fallback))
    {
        candidates.push(fallback);
    }
    candidates
}

fn nonempty_env_path(name: &str) -> Option<PathBuf> {
    std::env::var_os(name)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

pub(crate) fn first_prompt(task: &str) -> String {
    format!("{task}\n\n{TASK_PROOF_NOTE}")
}

pub(crate) fn bind_continuation(
    digest: &str,
    gate_message: Option<&str>,
    bind_count: usize,
) -> String {
    let guidance = gate_message
        .filter(|message| message.starts_with("completion gate:"))
        .map(|message| format!("Previous completion gate guidance:\n{message}\n\n"))
        .unwrap_or_default();
    let spin_warning = if bind_count >= 2 {
        format!(
            " Repeated host gate bind ({bind_count}/{}): you are repeatedly \
             mutating the workspace without converging. Inspect which files \
             changed, remove any temporary or backup side-effect files, run \
             one read-only verification pass across all requirements, and do \
             not modify files further unless a concrete check fails.",
            LOOP_POLICY.host_max_gate_binds
        )
    } else {
        String::new()
    };
    format!(
        "{guidance}Continue the task. The host bound admission digest {digest} only so \
         the completion gate can reopen. That bind is not the task grader. \
         Paths named by the gate are files the edit already touched, not a \
         list of missing deliverables. Re-read the original requirements and \
         prove each one with a tool. A warning or forbidden output means that \
         requirement is still open. Prove it on an input the task says must \
         work and that is not the unchanged sample. Do not stop with a status \
         summary.{spin_warning}"
    )
}

/// Summary focus for the one fresh reading after a capped stop: keep the
/// requirements and the current program, drop claims that a check passed.
pub(crate) const FRESH_REVIEW_FOCUS: &str = "Keep the task requirements, the current program, and every requirement a check showed is still open. Drop claims that a check already proved the task.";

pub(crate) const UNPROVEN_STOP_CONTINUATION: &str = "You used tools and then \
stopped. The task has not been graded. The host admission bind is not the task \
grader. Re-read the original requirements and prove each one again with a \
tool. A warning or forbidden output means that requirement is still open. \
Prove it on an input the task says must work and that is not the unchanged \
sample. Do not stop with a status summary.";

pub(crate) const IDLE_AFTER_BIND_CONTINUATION: &str = "You stopped without \
taking further tool actions after the host admission bind. The task grader \
has not passed yet. Continue investigating and fixing until the task \
requirements are met; do not stop with a status summary.";

pub(crate) const BEFORE_ANY_GATE_CONTINUATION: &str = "You stopped before \
producing a graded workspace solution. The verifier still has nothing to \
accept. Continue implementing the task with concrete file edits and local \
checks; do not stop with a short status word or plan-only summary.";

pub(crate) fn non_terminal_continuation(detail: &str) -> String {
    format!(
        "The previous attempt ended abruptly ({detail}). Continue solving the \
         task with the available tools (bash/read/write/edit). Do not call \
         Skill tools that are not installed."
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum HostAdmissionStep {
    BindNewDigest,
    SameDigestStillOpen,
    /// Distinct mutation digests exceeded `LOOP_POLICY.host_max_gate_binds`.
    GateBindBudgetExhausted,
    NudgeIdleAfterBind,
    NudgeBeforeAnyGate,
    /// Tools ran after a bind, then the model stopped. That is not a grade.
    NudgeUnprovenStop,
    /// The proof cap was used. Drop the anchored transcript once and read the
    /// task again. This is not a grade and does not forgive an open digest.
    FreshContextReview,
    RetryNonTerminal,
    Finish,
    NonTerminalExhausted,
}

#[derive(Debug, Default)]
pub(crate) struct HostAdmissionBudget {
    idle_used: usize,
    non_terminal_used: usize,
    unproven_stops: usize,
    fresh_review_used: bool,
    pub(crate) provider_failures: usize,
}

impl HostAdmissionBudget {
    pub(crate) fn provider_retry_delay(&mut self) -> Option<std::time::Duration> {
        self.provider_failures += 1;
        (self.provider_failures < LOOP_POLICY.host_provider_attempts)
            .then(|| std::time::Duration::from_secs(1 << (self.provider_failures - 1)))
    }
}

fn idle_retry_available(used: usize) -> bool {
    used.saturating_add(1) < LOOP_POLICY.host_idle_attempts
}

/// What one stream attempt showed the host.
#[derive(Debug, Default)]
pub(crate) struct AttemptFacts {
    pub(crate) gate_digest: Option<String>,
    pub(crate) tools: usize,
    pub(crate) failed: bool,
    pub(crate) last_error: Option<String>,
    pub(crate) provider_failure: Option<aster_core::llm::RetryableProviderFailure>,
    pub(crate) reconciliation: Option<aster_core::harness_loop::ToolEffectUnresolved>,
    pub(crate) fact_store_unavailable: Option<String>,
}

/// Decide the next host-admission cycle from the stream that just ended.
///
/// Inserts a digest only when it is new. Callers record the host report for
/// `BindNewDigest` and fail closed for `SameDigestStillOpen`.
pub(crate) fn host_admission_step(
    bound_digests: &mut HashSet<String>,
    budget: &mut HostAdmissionBudget,
    facts: &AttemptFacts,
    terminal_event: bool,
) -> HostAdmissionStep {
    if let Some(digest) = &facts.gate_digest {
        if !bound_digests.insert(digest.clone()) {
            return HostAdmissionStep::SameDigestStillOpen;
        }
        if bound_digests.len() > LOOP_POLICY.host_max_gate_binds {
            return HostAdmissionStep::GateBindBudgetExhausted;
        }
        return HostAdmissionStep::BindNewDigest;
    }
    if facts.tools == 0 && !bound_digests.is_empty() {
        if idle_retry_available(budget.idle_used) {
            budget.idle_used += 1;
            return HostAdmissionStep::NudgeIdleAfterBind;
        }
    } else if bound_digests.is_empty() && !facts.failed && terminal_event {
        if idle_retry_available(budget.idle_used) {
            budget.idle_used += 1;
            return HostAdmissionStep::NudgeBeforeAnyGate;
        }
    } else if !bound_digests.is_empty() && facts.tools > 0 && terminal_event && !facts.failed {
        if budget.unproven_stops < LOOP_POLICY.host_unproven_stops {
            budget.unproven_stops += 1;
            return HostAdmissionStep::NudgeUnprovenStop;
        }
        if !budget.fresh_review_used {
            // One fresh reading gets its own proof budget. A second capped
            // stop finishes. The same digest stays fail-closed.
            budget.fresh_review_used = true;
            budget.unproven_stops = 0;
            return HostAdmissionStep::FreshContextReview;
        }
    }
    if !terminal_event {
        if idle_retry_available(budget.non_terminal_used) {
            budget.non_terminal_used += 1;
            return HostAdmissionStep::RetryNonTerminal;
        }
        return HostAdmissionStep::NonTerminalExhausted;
    }
    HostAdmissionStep::Finish
}

/// The host's own check for a digest it chose to bind. The task verifier,
/// not this report, decides acceptance.
pub(crate) fn host_verification_report(digest: &str) -> VerificationReport {
    VerificationReport::new(
        "harbor:terminal-bench",
        vec![VerificationCheck::required(
            "check:harbor-host",
            "host",
            "Harbor TB host accepts this workspace mutation digest; Harbor's native verifier owns task acceptance.",
        )
        .with_status(VerificationStatus::Passed)],
    )
    .with_effect_digest(digest.to_string())
}

/// Count one core event into the run record and this attempt's facts.
pub(crate) fn note_event(progress: &mut RunProgress, facts: &mut AttemptFacts, event: &AgentEvent) {
    match event {
        AgentEvent::CompletionGateContinued { .. } => {
            progress.gate_continuation_count += 1;
        }
        // Core may emit turn 0 for the first round; count starts as well.
        AgentEvent::TurnStart { turn } => {
            progress.turns = progress.turns.saturating_add(1).max(*turn);
        }
        // The ACP stream does not announce every call with ToolStart. Every
        // attempted call, failed or not, ends with ToolEnd.
        AgentEvent::ToolEnd {
            exit_code,
            metadata,
            output,
            ..
        } => {
            progress.tool_calls += 1;
            facts.tools += 1;
            if *exit_code == 0 {
                progress.successful_tool_calls += 1;
                if let Some(metadata) = metadata {
                    progress.artifact_evidence_count += count_artifact_evidence(metadata);
                }
            } else if result::is_provider_rejection(output) {
                result::note_provider_rejection(progress, output);
                facts.failed = true;
                facts.last_error = Some(output.clone());
            }
        }
        AgentEvent::PermissionDenied { .. } => {
            // Permission-denied calls do not emit `ToolEnd`, but ACP emits a
            // failed `tool_call` / `tool_call_update`; count them so `toolCalls`
            // matches the wire tool stream without inflating `successfulToolCalls`.
            progress.tool_calls += 1;
            facts.tools += 1;
        }
        AgentEvent::ToolEffectUnresolved { error } => {
            progress.error_count += 1;
            let rendered = error.to_string();
            progress.remember_error(&rendered);
            facts.failed = true;
            facts.last_error = Some(rendered);
            facts.reconciliation = Some(error.clone());
        }
        AgentEvent::FactStoreUnavailable { message } => {
            progress.error_count += 1;
            progress.remember_error(message);
            progress.terminal_event = true;
            facts.failed = true;
            facts.last_error = Some(message.clone());
            facts.fact_store_unavailable = Some(message.clone());
        }
        AgentEvent::Error { message }
        | AgentEvent::RunCloseBlocked { message }
        | AgentEvent::PriorVerificationPending { message }
        | AgentEvent::FactLogByteLimit { message } => {
            progress.error_count += 1;
            progress.remember_error(message);
            facts.failed = true;
            facts.last_error = Some(message.clone());
            if let Some(digest) = aster_core::harness_loop::unbound_mutation_digest(message) {
                facts.gate_digest = Some(digest.to_string());
            }
        }
        AgentEvent::End { .. } => progress.terminal_event = true,
        _ => {}
    }
}
