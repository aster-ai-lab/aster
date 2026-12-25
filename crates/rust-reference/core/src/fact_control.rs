//! Fact-log control for a coding session.
//!
//! The next transition comes from [`aster_effect::resume_coding`]. This module
//! does not keep a message loop, a confirmation timer, or a question wait
//! table. Steer is another `user.message` fact.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use anyhow::Result;
use aster_effect::{
    answer_fact, confirm_fact, ingest_coding_with_optional_limit, message_fact,
    resume_coding_with_cancel, resume_coding_with_optional_limit, ActorError, CodingPhase,
    CodingServices, CodingView, Compactor, Completion, CompletionMode, CompletionRequest, Exit,
    FileLog, HarnessConfig, HarnessGraph, LogStore, ModelDecision, NewFact, ToolCall, ToolRunner,
    ToolSpec,
};

use crate::ask_user::{self, AskUserError};
use crate::llm::{Attachment, LlmClient, LlmResponse, Message, ToolDefinition};
use crate::permissions::{PermissionChecker, PermissionDecision, PermissionPolicy};
use crate::queue::SessionLane;
use crate::tools::ToolExecutor;
pub(crate) use tool_results::execution_permission;

const THREAD: &str = "thread-1";

#[cfg(test)]
mod batch_history_tests;
mod checkpoints;
mod compaction;
#[cfg(test)]
mod compaction_budget_tests;
mod effect_reconciled;
mod executor_tools;
pub(crate) use executor_tools::host_bridge_event;
mod fact_reads;
mod goal_evidence;
mod history_seed;
mod model_call;
mod model_wait;
mod receipts;
mod recovery_unproved;
pub mod scope_tree;
mod tool_batch;
mod tool_results;
mod turn_facts;

pub(crate) use checkpoints::{
    checkpoint_messages_from_facts, original_public_transcript_from_facts,
};
#[cfg(test)]
use compaction::compact_handoff;
pub(crate) use compaction::workspace_history_for_workspace;
use compaction::{bounded_summary, SessionCompact, UsageStamp};
pub(crate) use effect_reconciled::append_effect_reconciled;
pub use effect_reconciled::EffectReconciliationReport;
#[cfg(test)]
use executor_tools::{batch_can_run_in_parallel, is_parallel_safe_write};
use executor_tools::{is_parallel_safe_read, CheckpointState, ExecutorTools, NoopCompact};
pub(crate) use fact_reads::{
    append_compaction_done, compaction_transcript, compaction_transcript_from_facts,
    goal_scope_sequences_from_facts, retained_transcript, tool_result_fact_output,
    tool_result_weights, tool_result_weights_from_facts, ToolResultWeight,
};
use fact_reads::{exit_to_error, message_from_fact};
pub use fact_reads::{
    goal_scope_sequences, phase_name, project_needs_confirmation, read_workspace_facts,
};
#[cfg(test)]
pub(crate) use goal_evidence::goal_slice_made_progress;
pub(crate) use goal_evidence::{
    assess_goal_step, commit_goal_step, evaluate_goal_step_evidence, evidence_for_goal_step,
    goal_slice_workspace_evidence, settle_goal_slice, GoalEvidenceRejection,
};
use history_seed::{
    attachments_from_user_payload, emit_tool_request_bound, folded_message_with_images,
    images_for_user_line, project_repeated_tool_results, recorded_call_from,
    recorded_tool_calls_in, recorded_tool_messages, repeat_note_prefix,
    scheduler_tool_record_indexes, tool_image_ids_to_stub, user_attachment_plan, user_message_fact,
    user_message_with_images, visible_tool_output, workspace_boundary_error, RecordedCall,
};
#[cfg(test)]
use history_seed::{recorded_tool_calls, PlannedUserImages};
pub(crate) use history_seed::{seed_history, seed_prefix_history};
pub(crate) use model_call::model_error;
#[cfg(test)]
use model_call::project_model_frame;
use model_call::{interrupted_response, model_context_excluding, model_response, record_run_event};
use model_wait::{
    await_model_task_with_idle, execution_time_left, execution_timeout, llm_idle_timeout_error,
    model_idle_sleep, AbortOnDrop,
};
#[cfg(test)]
pub(crate) use receipts::background_terminal_settled;
pub use scope_tree::{
    CompactBarrierV1, CompiledContextPlan, NodeContextCost, ScopeCloseV1, ScopeNextV1, ScopeNode,
    ScopeNodeStatus, ScopeOpenV1, ScopePressureTier, ScopeTreeProjection, ScopeTreeSnapshot,
    ScopeTreeSnapshotNode,
};
pub use tool_results::admit_tool_call;
#[cfg(test)]
use tool_results::attachments_from_fact_tool_images;
#[cfg(test)]
use tool_results::decision_from_response;
pub(crate) use tool_results::exposed_tool_specs;
use tool_results::{
    budget_denied_tool_call, confirmation_parked, decision_from_response_for_run,
    decode_fact_tool_result, definitions_for, fact_tool_runner_value, latest_user_text,
    message_from_folded_tool, model_text_decision, run_permission, skill_denial,
    split_folded_message, tool_attempt_in_text_only_response, verified_turn_text,
    FACT_TOOL_RESULT_KIND,
};
#[cfg(test)]
use turn_facts::append_steer_input;
#[cfg(test)]
pub(crate) use turn_facts::unresolved_obligations;
pub use turn_facts::TURN_COMPLETE_FACT_KIND;
use turn_facts::{
    append_context_sections_fact, apply_run_controls, replay_unsettled_mutations_from_facts,
    surface_fact_log, surface_thread_facts,
};
pub(crate) use turn_facts::{
    append_turn_complete_fact, append_turn_yielded_fact, collect_child_effects_from_log,
    has_unknown_tool_outcomes, has_unsettled_effects, merge_child_effect_observations,
    replay_unsettled_mutations, restore_checkpoint_mutation_cache,
    retain_failed_child_effect_closure, settle_terminal_run_controls, unsettled_mutation_paths,
    CheckpointMutationCacheCoverage,
};

/// Thread id for one session. Valid ids are kept so two sessions in one
/// workspace fold two logs.
pub fn thread_for_session(session_id: &str) -> String {
    let valid = !session_id.is_empty()
        && session_id.len() <= 128
        && session_id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '_' | '.' | ':' | '-'));
    if valid {
        return session_id.to_string();
    }
    let hex: String = session_id.bytes().fold(String::new(), |mut hex, byte| {
        hex.push_str(&format!("{byte:02x}"));
        hex
    });
    let mut thread = format!("s-{hex}");
    thread.truncate(128);
    thread
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InterruptedTurnState {
    Idle,
    Resumable,
    UnresolvedTool,
}

/// Inspect the durable session fact log without spawning transitions, to
/// distinguish an idle thread, a cleanly resumable mid-turn pause/crash,
/// and an unresolved prepared tool invocation.
///
/// # Errors
/// Returns an error if the log cannot be read or its coding facts cannot be classified.
pub fn inspect_interrupted_turn(
    workspace: &Path,
    session_id: &str,
) -> Result<InterruptedTurnState> {
    let thread = thread_for_session(session_id);
    let facts = read_workspace_facts(workspace, &thread)?;
    inspect_interrupted_turn_from_facts(&facts)
}

/// Inspect the durable session fact log and return the sorted identity-bound
/// obligation keys that currently require reconciliation.
///
/// # Errors
/// Returns an error if the log cannot be read.
pub fn inspect_unresolved_effect_obligations(
    workspace: &Path,
    session_id: &str,
) -> Result<Vec<String>> {
    let thread = thread_for_session(session_id);
    let facts = read_workspace_facts(workspace, &thread)?;
    Ok(inspect_unresolved_effect_obligations_from_facts(&facts))
}

pub(crate) fn inspect_unresolved_effect_obligations_from_facts(
    facts: &[aster_effect::Fact],
) -> Vec<String> {
    if facts.is_empty() {
        return Vec::new();
    }
    receipts::fold_debt(facts).unresolved.into_iter().collect()
}

pub(crate) fn inspect_interrupted_turn_from_facts(
    facts: &[aster_effect::Fact],
) -> Result<InterruptedTurnState> {
    if facts.is_empty() {
        return Ok(InterruptedTurnState::Idle);
    }
    let probe =
        aster_effect::inspect_coding_phase(&facts).map_err(|error| anyhow::anyhow!(error))?;
    // A final model message closes the scheduler phase even when a returned
    // tool receipt still has an unknown outcome.
    if probe.has_unresolved_preparation
        || probe.has_legacy_pending
        || has_unknown_tool_outcomes(&facts)
    {
        return Ok(InterruptedTurnState::UnresolvedTool);
    }
    if probe.schema_error {
        anyhow::bail!("invalid coding fact while inspecting interrupted execution");
    }
    Ok(match probe.phase {
        CodingPhase::Infer | CodingPhase::Compact | CodingPhase::Tool => {
            InterruptedTurnState::Resumable
        }
        CodingPhase::Idle
        | CodingPhase::Confirm
        | CodingPhase::Question
        | CodingPhase::Deny
        | CodingPhase::Done => InterruptedTurnState::Idle,
    })
}

/// Whether a tool call parks for confirmation.
///
/// `PermissionPolicy` is the only Allow/Deny/Ask decision. A YOLO lane is
/// recorded as Allow before this is consulted, so it does not flip Ask.
pub fn confirmation_required(policy: &PermissionPolicy, tool_name: &str) -> bool {
    policy.check(tool_name, &serde_json::json!({})) == PermissionDecision::Ask
}

pub struct FactRun {
    dir: PathBuf,
    /// The Run's shared fact-log writer. Constructed here as a default and
    /// replaced by the session constructors with the instance the run's
    /// tool contexts already hold, so actor appends and Run-owned background
    /// readers serialize through one instance mutex (a second `FileLog`
    /// handle over the same directory races duplicate seqs).
    log: Arc<FileLog>,
    thread: String,
    actor: aster_effect::Actor<CodingServices, CodingView>,
    services: Arc<CodingServices>,
    limit: Option<u32>,
    /// Tool names exposed when this run was admitted. A later posture does not rewrite them.
    admitted_tools: Vec<String>,
    /// Copied from [`crate::meta_harness::KernelPolicy::admit`]. Hosts cannot clear it.
    completion_gate: bool,
    /// Permission policy frozen at admission, including posture allow rules.
    admitted_permission: PermissionPolicy,
    /// Digest admitted for this run. Legacy opens leave this empty.
    standing_digest: Option<String>,
    current_goal: Option<crate::goal_control::DurableGoalDefinitionV1>,
    /// Host cancel for this run. Interactive sessions share [`SessionSurface::cancel`].
    cancel: tokio_util::sync::CancellationToken,
}

/// Optional host mounts for Meta Harness admission.
#[derive(Default)]
pub struct FactRunHostMounts<'a> {
    pub compose: Option<&'a crate::meta_harness::HarnessComposeOptions>,
    pub registry: Option<&'a dyn crate::meta_harness::HostHarnessRegistry>,
    pub assembler: Option<&'a dyn crate::meta_harness::HostHarnessAssembler>,
    pub compactor: Option<Arc<dyn Compactor>>,
}

/// Who drives a projected run.
pub(crate) enum RunOwner {
    /// A session send, optionally on the original admitted worker.
    Session(Option<crate::agent_api::OriginalModelCallPort>),
    /// A `task` or `skill` child inside a tool call of an admitted parent run.
    /// It writes its own log in `effect_dir`, inherits the parent's bound work
    /// policy, and cannot carry a goal.
    Child { effect_dir: PathBuf },
}

struct CappedCompletion {
    inner: Arc<dyn Completion>,
    run_id: String,
}

impl Completion for CappedCompletion {
    fn complete(
        &self,
        request: CompletionRequest,
        cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        self.complete_with_mode(request, cancel, CompletionMode::Standard)
    }

    fn complete_with_mode(
        &self,
        request: CompletionRequest,
        cancel: tokio_util::sync::CancellationToken,
        mode: CompletionMode,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        let inner = Arc::clone(&self.inner);
        let run_id = self.run_id.clone();
        Box::pin(async move {
            let decision = inner.complete_with_mode(request, cancel, mode).await?;
            if let ModelDecision::Question { .. } = &decision {
                if matches!(
                    ask_user::consume_budget_slot(&run_id),
                    Err(AskUserError::CapExceeded)
                ) {
                    return Err(ActorError::Defect("ask_user question cap exceeded".into()));
                }
            }
            Ok(decision)
        })
    }

    fn reported_prompt_tokens(&self) -> Option<u64> {
        self.inner.reported_prompt_tokens()
    }
}

/// One turn's recall telemetry: the recall query and the recalled items.
pub(crate) struct MemoryTelemetryBatch {
    pub(crate) query: String,
    pub(crate) items: Vec<(String, String, f32)>,
}

/// Pinned coding runtime used while the fact log chooses transitions.
///
/// Hooks, context, and delegation planning come from the admitted run. They
/// do not keep a message loop.
#[derive(Clone)]
pub(crate) struct SessionSurface {
    pub(crate) agent: crate::agent::AgentLoop,
    pub(crate) session_id: String,
    /// Effect/session directory; durable `images/` and the fact log live here.
    pub(crate) effect_dir: PathBuf,
    pub(crate) persistence: Option<crate::agent_api::SessionPersistenceContext>,
    pub(crate) fact_log: Arc<Mutex<Option<Arc<FileLog>>>>,
    pub(crate) checkpoint: Option<CheckpointEmit>,
    pub(crate) events: Option<tokio::sync::mpsc::Sender<crate::agent::AgentEvent>>,
    /// Recall telemetry (memory id, content, relevance) collected by the
    /// actor's model-context assembly; the stream worker drains and emits it
    /// before `End`. The actor never sends into `events` directly.
    pub(crate) pending_memory_telemetry:
        std::sync::Arc<std::sync::Mutex<Vec<MemoryTelemetryBatch>>>,
    /// Set when this surface already streamed text deltas to the host, so the
    /// settled replay must not re-send the full assistant text.
    pub(crate) streamed_text: Arc<std::sync::atomic::AtomicBool>,
    /// Set when the harness forced this run to stop short (read-only
    /// evidence ceiling; the budget twin is read off the fact log at settle)
    /// so the settled End event can say why the turn ended.
    pub(crate) forced_stop: Arc<Mutex<Option<crate::harness_loop::ForcedStop>>>,
    pub(crate) cancel: tokio_util::sync::CancellationToken,
    pub(crate) transcript: Arc<Mutex<Vec<Message>>>,
    pub(crate) usage: Arc<Mutex<crate::llm::TokenUsage>>,
    pub(crate) response_meta: Arc<Mutex<Option<crate::llm::LlmResponseMeta>>>,
    pub(crate) confirmation: Option<Arc<dyn crate::hitl::ConfirmationProvider>>,
    pub(crate) run_store: Option<Arc<crate::run::InMemoryRunStore>>,
    pub(crate) run_id: Option<String>,
    /// Automatic tick origin for this exact Run; absent for ordinary Runs.
    pub(crate) goal_tick: Option<Box<crate::agent_api::GoalTickOrigin>>,
    pub(crate) ledger: Arc<Mutex<crate::harness_loop::MutationLedger>>,
    pub(crate) reports: Arc<Mutex<Vec<crate::verification::VerificationReport>>>,
    pub(crate) run_control: Option<Arc<crate::run_control::RunControlInbox>>,
    /// Paths targeted by this run's tool calls (bounded, newest last).
    /// Path-scoped instruction fragments inject into the next model input
    /// from these — the fact-path twin of the legacy loop's
    /// `inject_turn_scoped_evidence`.
    pub(crate) targeted_paths: Arc<Mutex<Vec<String>>>,
    pub(crate) prompt_prefix_cache: PromptPrefixCache,
    pub(crate) harness: Option<crate::meta_harness::HarnessComposeOptions>,
    pub(crate) host_harness_registry:
        Option<std::sync::Arc<dyn crate::meta_harness::HostHarnessRegistry>>,
    pub(crate) host_harness_assembler:
        Option<std::sync::Arc<dyn crate::meta_harness::HostHarnessAssembler>>,
}

/// Session-retained prepared user-turn prompts keyed by `(summary, prefix)` so
/// earlier turns keep byte-identical `<memory>` prefixes across later turns and
/// already-active memory IDs are not redundantly re-injected before compaction.
#[derive(Clone, Debug)]
pub(crate) struct CachedTurnPrompt {
    pub(crate) summary: String,
    pub(crate) prefix: Vec<String>,
    pub(crate) effective_text: String,
    pub(crate) recalled_memory_ids: Vec<String>,
}

pub(crate) type PromptPrefixCache = Arc<Mutex<Vec<CachedTurnPrompt>>>;

const MAX_PROMPT_PREFIX_CACHE_ENTRIES: usize = 64;

fn cached_prompt_overrides_and_active_memories(
    cache: &PromptPrefixCache,
    request: &CompletionRequest,
    summary_offset: usize,
) -> (
    std::collections::HashMap<usize, String>,
    std::collections::HashSet<String>,
) {
    let entries = cache
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut overrides = std::collections::HashMap::new();
    let mut active_memories = std::collections::HashSet::new();
    for entry in entries.iter() {
        if entry.summary == request.summary && request.messages.starts_with(&entry.prefix) {
            if let Some(last) = entry.prefix.len().checked_sub(1) {
                overrides.insert(last + summary_offset, entry.effective_text.clone());
            }
            for id in &entry.recalled_memory_ids {
                active_memories.insert(id.clone());
            }
        }
    }
    (overrides, active_memories)
}

async fn assemble_turn_prompt_context(
    surface: &SessionSurface,
    request: &CompletionRequest,
    raw_prompt: &str,
) -> Result<(Option<Arc<PreparedPrompt>>, Option<String>), ActorError> {
    let (_, active_memory_ids) =
        cached_prompt_overrides_and_active_memories(&surface.prompt_prefix_cache, request, 0);
    let (effective, augmented, recalled_memory_ids) = model_context_excluding(
        surface,
        raw_prompt,
        request.messages.len(),
        &active_memory_ids,
    )
    .await?;
    let prepared = PreparedPrompt::capture(request, effective.clone());
    if let Some(ref entry) = prepared {
        if entry.text != raw_prompt || !recalled_memory_ids.is_empty() {
            let mut entries = surface
                .prompt_prefix_cache
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            entries.retain(|existing| {
                existing.summary == entry.summary && existing.prefix != entry.prefix
            });
            if entries.len() >= MAX_PROMPT_PREFIX_CACHE_ENTRIES {
                let overflow = entries.len() + 1 - MAX_PROMPT_PREFIX_CACHE_ENTRIES;
                entries.drain(..overflow);
            }
            entries.push(CachedTurnPrompt {
                summary: entry.summary.clone(),
                prefix: entry.prefix.clone(),
                effective_text: entry.text.clone(),
                recalled_memory_ids,
            });
        }
    }
    Ok((prepared.map(Arc::new), augmented))
}

/// Exports one portable checkpoint after a tool result lands on the log.
#[derive(Clone)]
pub(crate) struct CheckpointEmit {
    pub(crate) sink: Arc<dyn crate::loop_checkpoint::LoopCheckpointSink>,
    pub(crate) run_id: String,
    pub(crate) session_id: String,
    pub(crate) capability_binding: Option<crate::capability::RunCapabilityBindingV1>,
}

#[derive(Clone)]
struct PreparedPrompt {
    prefix: Vec<String>,
    summary: String,
    text: String,
}

impl PreparedPrompt {
    fn capture(request: &CompletionRequest, text: String) -> Option<Self> {
        let source = request
            .messages
            .iter()
            .rposition(|line| line.starts_with("user\n"))?;
        Some(Self {
            prefix: request.messages[..=source].to_vec(),
            summary: request.summary.clone(),
            text,
        })
    }

    fn source_index(&self, request: &CompletionRequest) -> Option<usize> {
        (request.summary == self.summary && request.messages.starts_with(&self.prefix))
            .then_some(self.prefix.len().saturating_sub(1))
    }
}

#[derive(Default)]
struct PathInstructionAnchors {
    summary: String,
    anchors: Vec<(String, Option<String>)>,
}

fn last_tool_result_id(messages: &[Message]) -> Option<String> {
    messages.iter().rev().find_map(|message| {
        message.content.iter().rev().find_map(|block| match block {
            crate::llm::ContentBlock::ToolResult { tool_use_id, .. } => Some(tool_use_id.clone()),
            _ => None,
        })
    })
}

fn index_after_tool_result(messages: &[Message], anchor_id: &str) -> Option<usize> {
    messages
        .iter()
        .position(|message| {
            message.content.iter().any(|block| {
                matches!(
                    block,
                    crate::llm::ContentBlock::ToolResult { tool_use_id, .. }
                        if tool_use_id == anchor_id
                )
            })
        })
        .map(|index| index + 1)
}

fn inject_pinned_path_instructions(
    surface: &SessionSurface,
    anchors: &Mutex<PathInstructionAnchors>,
    summary: &str,
    messages: &mut Vec<Message>,
) {
    let rules = surface.agent.path_rules();
    if rules.is_empty() {
        return;
    }
    let targeted = surface
        .targeted_paths
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    let budget = surface
        .agent
        .path_injection_budget()
        .unwrap_or(crate::path_instructions::INJECTION_BYTE_BUDGET);
    let injection = crate::path_instructions::inject_with_budget("", rules, &targeted, budget);
    let Some(fragment) = injection.model_input_fragment() else {
        return;
    };
    if messages
        .iter()
        .any(|message| message.text().contains(&injection.injected_digest))
    {
        return;
    }
    let mut state = anchors
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if state.summary != summary {
        state.summary = summary.to_string();
        state.anchors.clear();
    }
    let existing_anchor = state
        .anchors
        .iter()
        .find(|(digest, _)| digest == &injection.injected_digest)
        .and_then(|(_, anchor_id)| anchor_id.as_deref())
        .and_then(|anchor_id| index_after_tool_result(messages, anchor_id));
    if let Some(insert_at) = existing_anchor {
        messages.insert(insert_at, Message::user_wire(&fragment));
        return;
    }
    let new_anchor = last_tool_result_id(messages);
    if let Some(entry) = state
        .anchors
        .iter_mut()
        .find(|(digest, _)| digest == &injection.injected_digest)
    {
        entry.1 = new_anchor;
    } else {
        state.anchors.push((injection.injected_digest, new_anchor));
    }
    messages.push(Message::user_wire(&fragment));
}

pub struct LiveCompletion {
    desktop_frame: DesktopFrame,
    client: Arc<dyn LlmClient>,
    calls: Arc<AtomicUsize>,
    policy: PermissionPolicy,
    /// Model-visible tool filter. A session checker wins; otherwise the policy.
    visibility: Arc<dyn crate::permissions::PermissionChecker>,
    /// Model attempts on this completion. Early returns do not increment it.
    model_turns: Arc<AtomicUsize>,
    /// Shared tool catalog. Completions clone the Arc, not each schema tree.
    catalog: Arc<[ToolDefinition]>,
    surface: Option<SessionSurface>,
    context_ready: Arc<AtomicBool>,
    cached_system: Arc<Mutex<Option<String>>>,
    cached_prompt: Arc<Mutex<Option<Arc<PreparedPrompt>>>>,
    path_instruction_anchors: Arc<Mutex<PathInstructionAnchors>>,
    prompt_tokens: Arc<AtomicU64>,
    fixed_prompt_tokens: Arc<AtomicU64>,
    standing_system: Option<String>,
    goal_context: Option<String>,
    /// A generated tick is not a new user-language choice.
    goal_user_text: Option<String>,
    checkpoint: Option<CheckpointState>,
    checkpoint_attempted_seq: Arc<AtomicU64>,
    original_model: Option<crate::agent_api::OriginalModelCallPort>,
    ask_user_run_id: Option<String>,
    /// One completion serves one run, so every continuation segment of the
    /// run spends the session's `max_execution_time_ms` from this instant.
    started_at: std::time::Instant,
}

// Run-local, one-shot pixels. Receipts and checkpoints only see the textual result.
#[derive(Clone, Default)]
struct DesktopFrame(Arc<Mutex<Option<ScreenObservation>>>);

struct ScreenObservation {
    id: String,
    images: Vec<Attachment>,
}

impl DesktopFrame {
    fn stage(&self, id: &str, images: Vec<Attachment>) {
        if let Ok(mut frame) = self.0.lock() {
            *frame = Some(ScreenObservation {
                id: id.to_owned(),
                images,
            });
        }
    }
    fn attach(&self, messages: &mut [Message]) {
        let Some(ScreenObservation { id, images }) =
            self.0.lock().ok().and_then(|mut item| item.take())
        else {
            return;
        };
        for message in messages.iter_mut().rev() {
            if let [crate::llm::ContentBlock::ToolResult {
                tool_use_id,
                content,
                is_error,
                trust,
                redaction_reviewed,
            }] = message.content.as_mut_slice()
            {
                if *tool_use_id == id {
                    message.content = Message::tool_result_with_images_and_trust(
                        &id,
                        &content.as_text(),
                        &images,
                        is_error.unwrap_or(false),
                        *trust,
                        *redaction_reviewed,
                    )
                    .content;
                    return;
                }
            }
        }
    }
}

impl LiveCompletion {
    pub fn new(
        client: Arc<dyn LlmClient>,
        policy: PermissionPolicy,
        catalog: Vec<ToolDefinition>,
    ) -> (Self, Arc<AtomicUsize>) {
        let calls = Arc::new(AtomicUsize::new(0));
        (
            Self {
                client,
                desktop_frame: Default::default(),
                calls: Arc::clone(&calls),
                visibility: Arc::new(policy.clone()),
                model_turns: Arc::new(AtomicUsize::new(0)),
                policy,
                catalog: catalog.into(),
                surface: None,
                context_ready: Arc::new(AtomicBool::new(false)),
                cached_system: Arc::new(Mutex::new(None)),
                cached_prompt: Arc::new(Mutex::new(None)),
                path_instruction_anchors: Arc::new(Mutex::new(PathInstructionAnchors::default())),
                prompt_tokens: Arc::new(AtomicU64::new(0)),
                fixed_prompt_tokens: Arc::new(AtomicU64::new(0)),
                standing_system: None,
                goal_context: None,
                goal_user_text: None,
                checkpoint: None,
                checkpoint_attempted_seq: Arc::new(AtomicU64::new(0)),
                original_model: None,
                ask_user_run_id: None,
                started_at: std::time::Instant::now(),
            },
            calls,
        )
    }

    fn with_ask_user_run_id(mut self, run_id: String) -> Self {
        self.ask_user_run_id = Some(run_id);
        self
    }

    pub(crate) fn with_standing(mut self, projection: String) -> Self {
        self.standing_system = Some(projection);
        self
    }

    fn with_original_model(
        mut self,
        original: Option<crate::agent_api::OriginalModelCallPort>,
    ) -> Self {
        self.original_model = original;
        self
    }

    fn with_checkpoint(mut self, checkpoint: Option<CheckpointState>) -> Self {
        self.checkpoint = checkpoint;
        self
    }

    pub(crate) fn with_surface(mut self, surface: SessionSurface) -> Self {
        self.surface = Some(surface);
        self
    }

    pub(crate) fn with_visibility(
        mut self,
        checker: Arc<dyn crate::permissions::PermissionChecker>,
    ) -> Self {
        self.visibility = checker;
        self
    }
}

impl Completion for LiveCompletion {
    fn complete(
        &self,
        request: CompletionRequest,
        cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        self.complete_with_mode(request, cancel, CompletionMode::Standard)
    }

    fn complete_with_mode(
        &self,
        request: CompletionRequest,
        cancel: tokio_util::sync::CancellationToken,
        mode: CompletionMode,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        let client = Arc::clone(&self.client);
        let policy = self.policy.clone();
        let visibility = Arc::clone(&self.visibility);
        let desktop_frame = self.desktop_frame.clone();
        let model_turns = Arc::clone(&self.model_turns);
        let catalog = Arc::clone(&self.catalog);
        let surface = self.surface.clone();
        let ready_flag = Arc::clone(&self.context_ready);
        let system_slot = Arc::clone(&self.cached_system);
        let prompt_slot = Arc::clone(&self.cached_prompt);
        let path_instruction_anchors = Arc::clone(&self.path_instruction_anchors);
        let prompt_tokens = Arc::clone(&self.prompt_tokens);
        let fixed_prompt_tokens = Arc::clone(&self.fixed_prompt_tokens);
        let standing_system = self.standing_system.clone();
        let goal_context = self.goal_context.clone();
        let goal_user_text = self.goal_user_text.clone();
        let checkpoint = self.checkpoint.clone();
        let checkpoint_attempted_seq = Arc::clone(&self.checkpoint_attempted_seq);
        let original_model = self.original_model.clone();
        let ask_user_run_id = self.ask_user_run_id.clone();
        let started_at = self.started_at;
        Box::pin(async move {
            // Close the previous tool round's turn before this inference: the
            // model call checks that the turn which registered a run effect no
            // longer authorizes work.
            if let Some(surface) = &surface {
                if let Some(turn) = surface.agent.fact_turn.lock().await.take() {
                    turn.close()
                        .await
                        .map_err(|error| ActorError::Defect(error.to_string()))?;
                }
            }
            prompt_tokens.store(0, Ordering::SeqCst);
            if let Some(surface) = &surface {
                if let Some(checkpoint) = &checkpoint {
                    checkpoints::save_committed(surface, checkpoint, &checkpoint_attempted_seq)
                        .await?;
                } else {
                    replay_unsettled_mutations(surface);
                }
            }
            if request.messages.len() == 1 && request.messages[0].starts_with("user\n") {
                if let Some(surface) = &surface {
                    let has_unsettled_changes = !surface
                        .ledger
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .is_empty();
                    if let Some(args) = surface.agent.fact_auto_delegation_args(
                        &split_folded_message(&request.messages[0]).1,
                        has_unsettled_changes,
                    ) {
                        let needs_confirmation =
                            confirmation_parked(&policy, Some(surface), "task", &args).await;
                        return Ok(ModelDecision::Tool {
                            call: ToolCall {
                                id: "auto-task".into(),
                                name: "task".into(),
                                args,
                                needs_confirmation,
                                text: None,
                                reasoning: None,
                            },
                            also: Vec::new(),
                        });
                    }
                }
            }
            if let Some(surface) = &surface {
                if let Some(text) = verified_turn_text(surface, &request.messages) {
                    if let Ok(mut guard) = surface.ledger.lock() {
                        guard.note_assistant_output();
                    }
                    return Ok(ModelDecision::Text { text });
                }
            }
            let owns_context = standing_system.is_some() || surface.is_some();
            let mut system = if owns_context || request.system.is_empty() {
                None
            } else {
                Some(request.system.join("\n"))
            };
            let mut prompt_override = None;
            if let Some(standing) = standing_system.clone() {
                system = (!standing.is_empty()).then_some(standing);
                if let Some(surface) = &surface {
                    if ready_flag
                        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
                        .is_ok()
                    {
                        let prompt = latest_user_text(&request.messages);
                        let (prepared, augmented) =
                            assemble_turn_prompt_context(surface, &request, &prompt).await?;
                        prompt_override = prepared;
                        if let Some(augmented) = augmented.filter(|text| !text.is_empty()) {
                            let base = surface.agent.admitted_system_prompt();
                            let extras = augmented
                                .strip_prefix(base.as_str())
                                .unwrap_or(augmented.as_str())
                                .trim();
                            if !extras.is_empty() {
                                system = Some(match system {
                                    Some(admitted) if !admitted.is_empty() => {
                                        format!("{admitted}\n\n{extras}")
                                    }
                                    _ => extras.to_string(),
                                });
                            }
                        }
                        *prompt_slot
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner) =
                            prompt_override.clone();
                        *system_slot
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner) = system.clone();
                    } else {
                        prompt_override = prompt_slot
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .clone();
                        if let Some(admitted) = system_slot
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .clone()
                        {
                            system = Some(admitted);
                        }
                    }
                }
            } else if let Some(surface) = &surface {
                if ready_flag
                    .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
                    .is_ok()
                {
                    let prompt = latest_user_text(&request.messages);
                    let (prepared, augmented) =
                        assemble_turn_prompt_context(surface, &request, &prompt).await?;
                    prompt_override = prepared;
                    if let Some(augmented) = augmented.filter(|text| !text.is_empty()) {
                        system = Some(match system {
                            Some(base) => format!("{base}\n{augmented}"),
                            None => augmented,
                        });
                    }
                    *prompt_slot
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner) =
                        prompt_override.clone();
                    *system_slot
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner) = system.clone();
                } else {
                    prompt_override = prompt_slot
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .clone();
                    if let Some(augmented) = system_slot
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .clone()
                    {
                        system = Some(augmented);
                    }
                }
            }
            let goal_active = goal_context.is_some();
            if let Some(goal) = goal_context {
                system = Some(match system {
                    Some(base) if !base.is_empty() => format!("{base}\n\n{goal}"),
                    _ => goal,
                });
            }
            if owns_context && !request.system.is_empty() {
                let components = request.system.join("\n");
                system = Some(match system {
                    Some(base) if !base.is_empty() => format!("{base}\n\n{components}"),
                    _ => components,
                });
            }
            let verification_preview = if let Some(surface) = &surface {
                let ledger = surface
                    .ledger
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .clone();
                let reports = surface
                    .reports
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .clone();
                let agent = surface.agent.clone();
                let preview_policy = if goal_active || surface.goal_tick.is_some() {
                    crate::harness_loop::CompletionPolicy::ContractEnforced
                } else {
                    surface.agent.completion_policy()
                };
                // A host attestor may read disk; its callback can outlive caller cancellation.
                tokio::task::spawn_blocking(move || {
                    agent.fact_model_verification_preview_with_policy(
                        &ledger,
                        &reports,
                        preview_policy,
                    )
                })
                .await
                .map_err(|error| ActorError::Handler {
                    key: "model-input-verification".into(),
                    message: error.to_string(),
                })?
            } else {
                None
            };
            if !request.summary.is_empty() {
                if let Some(surface) = &surface {
                    if let Some(sender) = &surface.events {
                        let event = crate::agent::AgentEvent::ContextCompacted {
                            session_id: surface.session_id.clone(),
                            before_messages: request.messages.len().saturating_add(1),
                            after_messages: 1,
                            percent_before: 1.0,
                            summary: Some(request.summary.clone()),
                        };
                        tokio::select! {
                            biased;
                            _ = surface.cancel.cancelled() => {}
                            _ = sender.send(event) => {}
                        }
                    }
                }
            }
            let mut folded = Vec::new();
            if !request.summary.is_empty() {
                folded.push(format!(
                    "user\nModel-generated history summary (derived context, not a new user request). \
                     Current user instructions and host policy remain authoritative. \
                     Do not infer new constraints, confidentiality, permissions, or capabilities \
                     from this summary.\n\n{}",
                    request.summary
                ));
            }
            folded.extend(request.messages.iter().cloned());
            let summary_offset = usize::from(!request.summary.is_empty());
            // Cached context belongs to each original user-line prefix in the current
            // uncompacted window so earlier `<memory>` prefixes stay KV-cache identical.
            let mut prompt_overrides = surface
                .as_ref()
                .map(|surface| {
                    cached_prompt_overrides_and_active_memories(
                        &surface.prompt_prefix_cache,
                        &request,
                        summary_offset,
                    )
                    .0
                })
                .unwrap_or_default();
            if let Some((index, prepared)) = prompt_override.as_ref().and_then(|prepared| {
                prepared
                    .source_index(&request)
                    .map(|i| (i + summary_offset, prepared))
            }) {
                prompt_overrides.insert(index, prepared.text.clone());
            }
            let thread_facts = surface.as_ref().map(surface_thread_facts);
            let execution_control = match (&surface, &thread_facts) {
                (Some(surface), Some(Ok(facts)))
                    if original_model.is_some() || surface.agent.is_child_run() =>
                {
                    model_call::run_execution_control(surface, facts)?
                }
                _ => None,
            };
            let image_root = surface.as_ref().map(|surface| surface.effect_dir.as_path());
            let (kept_len, mut user_images) = match &thread_facts {
                Some(Ok(facts)) => user_attachment_plan(facts, image_root),
                _ => (0, std::collections::VecDeque::new()),
            };
            let stub_tool_image_ids = match &thread_facts {
                Some(Ok(facts)) => tool_image_ids_to_stub(facts),
                _ => std::collections::HashSet::new(),
            };
            let thread_facts_snapshot = thread_facts
                .as_ref()
                .and_then(|res| res.as_ref().ok())
                .cloned();
            let recorded_calls = thread_facts
                .map(|facts| {
                    facts
                        .map_err(|error| ActorError::Handler {
                            key: "model-input-tool-history".into(),
                            message: format!("cannot read original tool-call facts: {error}"),
                        })
                        .and_then(recorded_tool_calls_in)
                })
                .transpose()?
                .unwrap_or_default();
            let tool_records = scheduler_tool_record_indexes(&folded);
            let tool_prose =
                history_seed::scheduler_tool_prose_indexes(&folded, &tool_records, &recorded_calls);
            let mut recorded = recorded_calls.into_iter();
            let mut messages = Vec::new();
            let mut read_layouts = std::collections::HashMap::new();
            let mut previous_tool_response = None;
            for (index, text) in folded.iter().enumerate() {
                // The result line below restores this call as a structured
                // tool_use. Sending the scheduler record as prose makes the
                // model echo `tool <name>` and end the turn.
                if tool_records.contains(&index) || tool_prose.contains(&index) {
                    continue;
                }
                let (role, body) = split_folded_message(text);
                let body = prompt_overrides.get(&index).cloned().unwrap_or(body);
                if role == "tool" || role == "tool-error" {
                    if let Some((index, layout)) = recorded_tool_messages(
                        &mut recorded,
                        &mut messages,
                        &mut previous_tool_response,
                        &body,
                        role == "tool-error",
                        image_root,
                        &stub_tool_image_ids,
                    )? {
                        read_layouts.insert(index, layout);
                    }
                } else {
                    previous_tool_response = None;
                    let (body, images) = if text.starts_with("user\n") {
                        images_for_user_line(index, summary_offset, kept_len, &mut user_images)
                            .into_message_parts(&body)
                    } else {
                        (body, Vec::new())
                    };
                    messages.push(folded_message_with_images(role, &body, images));
                }
            }
            if recorded.next().is_some() {
                return Err(ActorError::Schema(
                    "tool history has calls absent from the folded transcript".into(),
                ));
            }
            project_repeated_tool_results(&mut messages, &read_layouts);
            if let Some(facts) = thread_facts_snapshot.as_deref() {
                let projection = scope_tree::fold_scope_tree(facts);
                if projection.has_scopes() {
                    let window_tokens = surface
                        .as_ref()
                        .map(|s| u64::try_from(s.agent.context_window_tokens()).unwrap_or(128_000))
                        .filter(|&w| w > 0)
                        .unwrap_or(128_000);
                    let seqs = scope_tree::derive_message_seqs(
                        facts,
                        messages.len(),
                        !request.summary.is_empty(),
                    );
                    let compiled = scope_tree::compile_lifo_messages(
                        &messages,
                        &seqs,
                        &projection,
                        window_tokens,
                    );
                    messages = compiled.messages;
                    if let Some(pressure) = compiled.pressure.as_ref() {
                        scope_tree::apply_scope_pressure_hint(&mut messages, pressure);
                    }
                }
            }
            if let Some(preview) = verification_preview {
                let bash_refused = matches!(
                    &execution_control,
                    Some(receipts::ExecutionControl::Replan { tool, .. }) if tool == "bash"
                );
                tool_results::apply_verification_context(
                    &mut messages,
                    &mut system,
                    preview,
                    bash_refused,
                );
            }
            if let Some(surface) = &surface {
                // Anchor each path-instruction fragment after the tool result
                // that first triggered it so subsequent turns extend rather
                // than shift the cached conversation prefix. Run after
                // `apply_verification_context` so the latest ToolResult is
                // still the tail message when injected.
                inject_pinned_path_instructions(
                    surface,
                    &path_instruction_anchors,
                    &request.summary,
                    &mut messages,
                );
            }
            if let Some(surface) = &surface {
                apply_run_controls(surface, &mut messages).await?;
                if surface.cancel.is_cancelled() {
                    if let Ok(mut guard) = surface.ledger.lock() {
                        guard.note_assistant_output();
                    }
                    return Ok(ModelDecision::Text {
                        text: "(Response interrupted by the user.)".into(),
                    });
                }
                // A newly committed user steer can supersede the candidate window.
                if execution_control.is_some() {
                    if let Some(control) =
                        model_call::run_execution_control(surface, &surface_thread_facts(surface)?)?
                    {
                        control.apply(&mut messages)?;
                    }
                }
            }
            // The standing system prompt is cached on the first call. Restate
            // the latest user script on every call, and do not write it back
            // into the cache.
            let user_text = goal_user_text
                .clone()
                .unwrap_or_else(|| latest_user_text(&request.messages));
            let published = surface
                .as_ref()
                .and_then(|surface| surface.agent.tool_context_handle().reply_language());
            let (next_system, turn_language) = crate::prompts::apply_turn_output_language(
                system.take(),
                &user_text,
                published.as_deref(),
                goal_user_text.is_some()
                    || surface.as_ref().is_some_and(|surface| {
                        surface
                            .agent
                            .tool_context_handle()
                            .preserves_parent_reply_language()
                    }),
            );
            system = next_system;
            if let (Some(language), Some(surface)) = (&turn_language, surface.as_ref()) {
                surface
                    .agent
                    .tool_context_handle()
                    .set_reply_language(Some(language));
            }
            let mut tools = definitions_for(&catalog, &request.tools)
                .into_iter()
                .filter(|tool| visibility.expose_to_model(&tool.name))
                .collect::<Vec<_>>();
            if let Some(surface) = surface.as_ref() {
                if surface
                    .agent
                    .fact_needs_lazy_read_only_synthesis_classification()
                {
                    let execution_limit = surface.agent.max_execution_time();
                    let time_left = execution_time_left(started_at, execution_limit)?;
                    let classify_cancel = surface.cancel.child_token();
                    let _cancel_on_drop = classify_cancel.clone().drop_guard();
                    let classify = surface.agent.fact_resolve_lazy_read_only_synthesis(
                        &user_text,
                        &surface.session_id,
                        &surface.events,
                        &classify_cancel,
                    );
                    match time_left {
                        Some(left) => tokio::time::timeout(left, classify)
                            .await
                            .map_err(|_| execution_timeout(started_at, execution_limit))?
                            .map_err(model_error)?,
                        None => classify.await.map_err(model_error)?,
                    }
                }
            }
            let synthesis_directive = surface
                .as_ref()
                .and_then(|surface| surface.agent.fact_read_only_synthesis_directive());
            if let Some(directive) = synthesis_directive {
                messages.push(Message::user_wire(directive.prompt()));
                if directive.requires_no_tools() {
                    tools.clear();
                }
                tracing::info!(
                    directive = ?directive,
                    tools_offered = tools.len(),
                    "read-only staged synthesis"
                );
            }
            let prompt = request
                .messages
                .first()
                .map(|text| split_folded_message(text).1)
                .unwrap_or_default();
            let deferred = original_model.is_some()
                && client.supports_deferred_tool_catalog()
                && surface
                    .as_ref()
                    .is_some_and(|surface| surface.agent.uses_deferred_tool_catalog());
            let mut remaining_lookups = if deferred { 2 } else { 0 };
            let mut expanded = std::collections::BTreeSet::new();
            let mut repaired = false;
            let mut active_client = Arc::clone(&client);
            let mut reasoning_truncation_recovered = false;
            let mut tokenization_sanitized = false;
            let (response, text_only, denied_tool_call) = loop {
                use crate::harness_evidence::ModelPresentationApplicationV1;
                use crate::tools::deferred_catalog;

                let execution_limit = surface
                    .as_ref()
                    .and_then(|surface| surface.agent.max_execution_time());
                let time_left = execution_time_left(started_at, execution_limit)?;
                let execution_deadline = time_left.map(|left| model_call::ExecutionDeadline {
                    at: tokio::time::Instant::now() + left,
                    started_at,
                    limit: execution_limit,
                });
                let turn = model_turns.load(Ordering::SeqCst).saturating_add(1);
                if let Some(surface) = &surface {
                    record_run_event(surface, crate::agent::AgentEvent::TurnStart { turn }).await;
                }
                let chat = crate::telemetry::gen_ai::chat_span();
                let mut text_only = false;
                let mut lookup_source = None;
                let call = async {
                    if let Some(surface) = &surface {
                        let hook = surface.agent.fire_generate_start(
                            &surface.session_id,
                            &prompt,
                            &system,
                            &tools,
                        );
                        if let Some(deadline) = execution_deadline {
                            tokio::time::timeout_at(deadline.at, hook)
                                .await
                                .map_err(|_| {
                                    execution_timeout(deadline.started_at, deadline.limit)
                                })?;
                        } else {
                            hook.await;
                        }
                    }
                    let eligible = if repaired {
                        Vec::new()
                    } else {
                        match surface.as_ref() {
                            Some(surface) => surface
                                .agent
                                .present_fact_turn_tools(&tools, &messages)
                                .map_err(model_error)?,
                            None => tools.clone(),
                        }
                    };
                    let compact = (remaining_lookups > 0)
                        .then(|| deferred_catalog::project(&eligible, &expanded))
                        .flatten();
                    let (tools, application) = match compact {
                        Some(projected) => {
                            lookup_source = Some(eligible);
                            (projected, ModelPresentationApplicationV1::Deferred)
                        }
                        None => (eligible, ModelPresentationApplicationV1::Profiled),
                    };
                    text_only = tools.is_empty();
                    let system = if text_only {
                        let mut system = system.clone().unwrap_or_default();
                        if !system.is_empty() {
                            system.push_str("\n\n");
                        }
                        system.push_str(
                            "No tools are available for this request. Answer in normal text from the supplied context. If essential information is missing, state the limit or ask for it. Tool calls or tool-call markup cannot run."
                        );
                        Some(system)
                    } else {
                        system.clone()
                    };
                    fixed_prompt_tokens.store(
                        crate::llm::estimate_prompt_tokens(&[], system.as_deref(), &tools) as u64,
                        Ordering::SeqCst,
                    );
                    let mut inference = messages.clone();
                    desktop_frame.attach(&mut inference);
                    model_response(
                        Arc::clone(&active_client),
                        inference,
                        system,
                        model_call::PresentedTools {
                            definitions: tools,
                            application,
                        },
                        surface.clone(),
                        cancel.clone(),
                        original_model.clone(),
                        execution_deadline,
                    )
                    .await
                };
                let call = tracing::Instrument::instrument(call, chat.clone());
                let response = call.await;
                crate::telemetry::gen_ai::record_chat_outcome(&chat, &response);
                let response = match response {
                    Ok(response) => {
                        model_turns.fetch_add(1, Ordering::SeqCst);
                        if let Some(surface) = &surface {
                            record_run_event(
                                surface,
                                crate::agent::AgentEvent::TurnEnd {
                                    turn,
                                    usage: response.usage.clone(),
                                },
                            )
                            .await;
                        }
                        response
                    }
                    Err(ActorError::TokenizationFailure(message)) => {
                        if !tokenization_sanitized {
                            tokenization_sanitized = true;
                            let mut sanitized =
                                crate::llm::sanitize_messages_for_tokenization(&mut messages);
                            if let Some(sys) = system.as_mut() {
                                if let std::borrow::Cow::Owned(cleaned) =
                                    crate::llm::sanitize_wire_text(sys)
                                {
                                    *sys = cleaned;
                                    sanitized = true;
                                }
                            }
                            tracing::warn!(
                                turn,
                                sanitized,
                                "Provider rejected prompt tokenization; retrying once with sanitized wire history"
                            );
                            continue;
                        }
                        // Stage 2: sanitized retry still failed tokenization;
                        // escalate to bounded emergency compaction so older
                        // toxic or oversized history can be summarized away.
                        tracing::warn!(
                            turn,
                            "Sanitized retry still failed tokenization; escalating to bounded emergency compaction"
                        );
                        return Err(ActorError::ContextOverflow(message));
                    }
                    Err(error) => {
                        // Leave `model_turns` unchanged and omit `TurnEnd` on retryable
                        // handler failures so the fold's retry re-emits the same
                        // `TurnStart { turn }`, preserving the rollback boundary for
                        // stream consumers.
                        if matches!(error, ActorError::Defect(_)) {
                            if let Some(surface) = &surface {
                                record_run_event(
                                    surface,
                                    crate::agent::AgentEvent::TurnEnd {
                                        turn,
                                        usage: crate::llm::TokenUsage::default(),
                                    },
                                )
                                .await;
                            }
                        }
                        return Err(error);
                    }
                };
                if let Some(source) = lookup_source {
                    let calls = response.tool_calls();
                    if calls
                        .iter()
                        .any(|call| call.name == deferred_catalog::LOOKUP_NAME)
                    {
                        if let Some(surface) = &surface {
                            let prior_count = messages.len();
                            apply_run_controls(surface, &mut messages).await?;
                            if surface.cancel.is_cancelled() || cancel.is_cancelled() {
                                break (response, true, None);
                            }
                            let valid_lookup = !response.output_truncated()
                                && calls.len() == 1
                                && messages.len() == prior_count;
                            let result = valid_lookup
                                .then(|| {
                                    deferred_catalog::lookup(
                                        &source,
                                        &calls[0],
                                        &messages,
                                        &mut expanded,
                                    )
                                })
                                .flatten();
                            if let Some(result) = result {
                                let mut message = response.message;
                                message.transcript_visibility =
                                    crate::llm::TranscriptVisibility::Wire;
                                messages.push(message);
                                messages.push(result);
                                remaining_lookups -= 1;
                                continue;
                            }
                        }
                        // A declined lookup or mixed batch has executed nothing.
                        // Retry with the ordinary catalog and the original authority.
                        remaining_lookups = 0;
                        messages.push(Message::user_wire("[host] Full tool definitions are available in this request. Use them to continue the original task."));
                        continue;
                    }
                }
                if !reasoning_truncation_recovered
                    && !cancel.is_cancelled()
                    && !surface
                        .as_ref()
                        .is_some_and(|surface| surface.cancel.is_cancelled())
                    && response.output_truncated()
                    && response.tool_calls().is_empty()
                    && response.text().trim().is_empty()
                {
                    reasoning_truncation_recovered = true;
                    active_client = active_client
                        .with_minimal_reasoning()
                        .unwrap_or_else(|| Arc::clone(&active_client));
                    if let Some(surface) = &surface {
                        apply_run_controls(surface, &mut messages).await?;
                        if surface.cancel.is_cancelled() {
                            break (response, text_only, None);
                        }
                    }
                    messages.push(Message::user_wire(
                        "[host] The previous response exhausted the output token limit during reasoning before emitting a tool call or answer. Keep reasoning brief and immediately emit the required tool call or concise answer.",
                    ));
                    continue;
                }
                if !text_only
                    || cancel.is_cancelled()
                    || surface
                        .as_ref()
                        .is_some_and(|surface| surface.cancel.is_cancelled())
                    || !tool_attempt_in_text_only_response(&response)
                {
                    break (response, text_only, None);
                }
                if mode == CompletionMode::ToolBudgetExhausted {
                    if let Some(call) = budget_denied_tool_call(&response) {
                        // The scheduler owns this denial. Keep permission checks and
                        // question conversion out of the path for unavailable tools.
                        break (response, text_only, Some(call));
                    }
                }
                if repaired {
                    return Err(ActorError::Defect(
                        "model returned a tool invocation twice for a request with no tools".into(),
                    ));
                }
                repaired = true;
                if let Some(surface) = &surface {
                    apply_run_controls(surface, &mut messages).await?;
                    if surface.cancel.is_cancelled() {
                        break (response, text_only, None);
                    }
                }
                // Another governed model entry, with actionable guidance and no
                // synthetic tool result or untrusted arguments in the transcript.
                messages.push(Message::user_wire(
                    "[host] The previous model attempt proposed a tool that cannot run. \
                     Complete the original request in normal text using the available evidence. \
                     Ask for any essential missing input.",
                ));
            };
            if let Some(surface) = &surface {
                if surface.cancel.is_cancelled() {
                    apply_run_controls(surface, &mut messages).await?;
                    let text = "(Response interrupted by the user.)";
                    messages.push(Message::assistant(text));
                    *surface
                        .transcript
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner) = messages;
                    if let Ok(mut guard) = surface.ledger.lock() {
                        guard.note_assistant_output();
                    }
                    return Ok(ModelDecision::Text {
                        text: text.to_string(),
                    });
                }
                let prompt = prompt.as_str();
                surface
                    .agent
                    .fact_observe_model(&surface.session_id, prompt, &response)
                    .await;
                let mut transcript = messages.clone();
                let answered = denied_tool_call.is_none() && response.tool_calls().is_empty();
                if answered {
                    transcript.push(Message::assistant(&response.text()));
                }
                *surface
                    .transcript
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) = transcript;
                if answered {
                    surface
                        .agent
                        .fact_post_response(
                            &surface.session_id,
                            &response.text(),
                            0,
                            &response.usage,
                        )
                        .await;
                }
            }
            prompt_tokens.store(response.usage.prompt_tokens as u64, Ordering::SeqCst);
            if let Some(call) = denied_tool_call {
                return Ok(ModelDecision::Tool {
                    call,
                    also: Vec::new(),
                });
            }
            let decision = if text_only {
                model_text_decision(&response, surface.as_ref())
            } else {
                decision_from_response_for_run(
                    &response,
                    &policy,
                    surface.as_ref(),
                    ask_user_run_id
                        .as_deref()
                        .or_else(|| surface.as_ref().and_then(|s| s.run_id.as_deref())),
                )
                .await
            };
            if let ModelDecision::Tool { call, also } = &decision {
                // Bookkeeping-only `update_plan` turns synchronize UI progress
                // and must not consume read-only exploration synthesis budget.
                let has_exploration_tool = std::iter::once(call).chain(also.iter()).any(|tool| {
                    tool.name != "update_plan" && !scope_tree::is_scope_tool(&tool.name)
                });
                if has_exploration_tool {
                    if let Some(surface) = &surface {
                        surface.agent.fact_observe_read_only_synthesis_tools();
                    }
                }
            }
            Ok(decision)
        })
    }

    fn reported_prompt_tokens(&self) -> Option<u64> {
        let tokens = self.prompt_tokens.load(Ordering::SeqCst);
        (tokens > 0).then_some(tokens)
    }
}

#[cfg(test)]
fn log_dir(workspace: &Path) -> PathBuf {
    crate::session_folder::legacy_effect_log_dir(workspace)
}

/// Tool budget for one fact-log turn.
///
/// A positive `max_tool_rounds` is both the deny budget and
/// the point where the next completion is asked to finish without tools. Zero
/// removes both count ceilings, including the derived actor step ceiling. A
/// fixed budget of 8 ended the turn while tools were still offered. The step
/// limit covers an infer and a tool result for every round, plus the prompt,
/// compaction, and a closing answer.
pub(crate) fn lease_generation_specs(
    mut specs: Vec<ToolSpec>,
    executor: &ToolExecutor,
) -> Vec<ToolSpec> {
    let Some(generation) = executor.use_generation() else {
        return specs;
    };
    specs.retain(|spec| generation.allows_catalog_tool(&spec.name));
    for name in generation.skills().iter().chain(generation.runtime_tasks()) {
        if specs.iter().any(|spec| spec.name == *name) {
            continue;
        }
        specs.push(ToolSpec {
            name: name.clone(),
            description: "Projected from the leased Use generation.".into(),
        });
    }
    specs
}

fn session_harness_config(
    max_tool_rounds: usize,
    compact_after_chars: usize,
    specs: Vec<ToolSpec>,
) -> Result<HarnessConfig> {
    session_harness_config_with(max_tool_rounds, compact_after_chars, specs, None, None)
}

pub(crate) const DEFAULT_MODEL_ATTEMPTS: u32 = 5;

pub(crate) fn session_harness_config_with(
    max_tool_rounds: usize,
    compact_after_chars: usize,
    specs: Vec<ToolSpec>,
    step_limit: Option<u32>,
    model_attempts: Option<u32>,
) -> Result<HarnessConfig> {
    let rounds = (max_tool_rounds != 0).then(|| u32::try_from(max_tool_rounds).unwrap_or(u32::MAX));
    let derived_steps = rounds.map(|rounds| rounds.saturating_mul(4).max(32));
    let step_limit = step_limit.or(derived_steps);
    let model_attempts = model_attempts.unwrap_or(DEFAULT_MODEL_ATTEMPTS);
    let mut config = HarnessConfig::new(
        rounds.unwrap_or(0),
        compact_after_chars,
        step_limit.unwrap_or(1),
        model_attempts,
        Vec::new(),
        specs,
    )
    .map_err(|error| anyhow::anyhow!(error))?
    .with_tool_budget_limit(rounds)
    .with_step_limit(step_limit)
    .map_err(|error| anyhow::anyhow!(error))?;
    if let Some(rounds) = rounds {
        config = config.with_tool_round_cap(rounds);
    }
    Ok(config.with_model_retry_delay(crate::retry::RetryConfig::default().delay_for_attempt(0)))
}

/// Drop a previous process's fact log so a fixed test workspace starts idle.
#[cfg(test)]
pub(crate) fn reset_session_fact_log(workspace: impl AsRef<Path>) {
    let _ = std::fs::remove_dir_all(log_dir(workspace.as_ref()));
}

impl FactRun {
    pub fn open(
        dir: impl Into<PathBuf>,
        completion: Arc<dyn Completion>,
        tools: Arc<dyn ToolRunner>,
        config: HarnessConfig,
        run_id: impl Into<String>,
    ) -> Result<Self> {
        Self::open_composed(dir, completion, tools, config, run_id, None)
    }

    /// Admit an optional Meta Harness compose recipe (default = stock actor).
    pub fn open_composed(
        dir: impl Into<PathBuf>,
        completion: Arc<dyn Completion>,
        tools: Arc<dyn ToolRunner>,
        config: HarnessConfig,
        run_id: impl Into<String>,
        compose: Option<&crate::meta_harness::HarnessComposeOptions>,
    ) -> Result<Self> {
        Self::open_composed_with_hosts(
            dir,
            completion,
            tools,
            config,
            run_id,
            FactRunHostMounts {
                compose,
                registry: None,
                assembler: None,
                compactor: None,
            },
        )
    }

    /// Admit compose with optional host registry / full assembler.
    pub fn open_composed_with_hosts(
        dir: impl Into<PathBuf>,
        completion: Arc<dyn Completion>,
        tools: Arc<dyn ToolRunner>,
        config: HarnessConfig,
        run_id: impl Into<String>,
        hosts: FactRunHostMounts<'_>,
    ) -> Result<Self> {
        let step_limit = hosts
            .compose
            .and_then(|options| options.step_limit)
            .or(config.step_limit_option());
        let graph = Self::admit_graph(config, &hosts)?;
        let compactor = hosts.compactor.clone();
        Self::open_with_optional_step_limit(
            dir, completion, tools, step_limit, run_id, graph, compactor,
        )
    }

    fn admit_graph(config: HarnessConfig, hosts: &FactRunHostMounts<'_>) -> Result<HarnessGraph> {
        if let Some(assembler) = hosts.assembler {
            let graph = assembler.assemble(config)?;
            let _kernel = crate::meta_harness::KernelPolicy::default().admit();
            Ok(graph)
        } else {
            let (graph, _kernel) = crate::meta_harness::admit_from_compose_with_registry(
                hosts.compose,
                hosts.registry,
                config,
            )?;
            Ok(graph)
        }
    }

    /// Admit an explicit Meta Harness graph. Kernel policy (permissions +
    /// completion gate) remains Core-owned and cannot be cleared by the graph.
    pub fn open_with_graph(
        dir: impl Into<PathBuf>,
        completion: Arc<dyn Completion>,
        tools: Arc<dyn ToolRunner>,
        step_limit: u32,
        run_id: impl Into<String>,
        graph: HarnessGraph,
        compactor: Option<Arc<dyn Compactor>>,
    ) -> Result<Self> {
        Self::open_with_optional_step_limit(
            dir,
            completion,
            tools,
            Some(step_limit),
            run_id,
            graph,
            compactor,
        )
    }

    fn open_with_optional_step_limit(
        dir: impl Into<PathBuf>,
        completion: Arc<dyn Completion>,
        tools: Arc<dyn ToolRunner>,
        step_limit: Option<u32>,
        run_id: impl Into<String>,
        graph: HarnessGraph,
        compactor: Option<Arc<dyn Compactor>>,
    ) -> Result<Self> {
        let kernel = crate::meta_harness::KernelPolicy::default().admit();
        let dir = dir.into();
        let log = Arc::new(FileLog::open(&dir).map_err(|error| anyhow::anyhow!(error))?);
        let capped = Arc::new(CappedCompletion {
            inner: completion,
            run_id: run_id.into(),
        });
        let compactor = compactor.unwrap_or_else(|| Arc::new(NoopCompact) as Arc<dyn Compactor>);
        let services = Arc::new(CodingServices {
            completion: capped,
            tools,
            compactor,
        });
        Ok(Self {
            dir,
            log,
            thread: THREAD.to_string(),
            actor: graph.into_actor(),
            services,
            limit: step_limit,
            admitted_tools: Vec::new(),
            completion_gate: kernel.completion_gate,
            admitted_permission: PermissionPolicy::default(),
            standing_digest: None,
            current_goal: None,
            cancel: tokio_util::sync::CancellationToken::new(),
        })
    }

    pub fn open_session(
        workspace: &Path,
        session_id: &str,
        client: Arc<dyn LlmClient>,
        executor: Arc<ToolExecutor>,
        permission: PermissionPolicy,
        yolo_lanes: &[SessionLane],
        max_tool_rounds: usize,
    ) -> Result<Self> {
        let catalog = executor.definitions();
        let permission = permission.allow_yolo_lanes(yolo_lanes.iter().copied());
        let specs = lease_generation_specs(
            exposed_tool_specs(&catalog, |name| permission.expose_to_model(name)),
            executor.as_ref(),
        );
        let admitted_tools: Vec<String> = specs.iter().map(|spec| spec.name.clone()).collect();
        let (completion, _) = LiveCompletion::new(client, permission.clone(), catalog);
        let config = session_harness_config(max_tool_rounds, 1_000_000, specs)?;
        let effect_dir = crate::session_folder::effect_log_dir(workspace, session_id);
        let thread = thread_for_session(session_id);
        // Standing admission, actor and background readers share the Run's handle.
        let shared_log =
            Arc::new(FileLog::open(&effect_dir).map_err(|error| anyhow::anyhow!(error))?);
        let facts = shared_log
            .read(&thread)
            .map_err(|error| anyhow::anyhow!(error))?;
        crate::goal_control::refuse_unbound_goal_execution(&facts)?;
        if crate::work_policy::prepare_policy(&facts, &thread, None)?
            .policy
            .is_some()
        {
            anyhow::bail!("work_policy.invalid: bound policy requires the original session owner");
        }
        let admission = crate::standing_context::admit(
            shared_log.as_ref(),
            &facts,
            workspace,
            &thread,
            None,
            &[],
            &admitted_tools,
            config.tool_budget_limit(),
            config.step_limit_option(),
            config.model_attempts(),
        )?;
        let standing_digest = admission.as_ref().map(|item| item.digest.clone());
        let completion = match admission {
            Some(admitted) => completion.with_standing(admitted.projection),
            None => completion,
        }
        .with_ask_user_run_id(session_id.to_string());
        let mut context = executor.registry().context();
        if context.run_id().is_none() {
            context = context.with_run_id(session_id.to_string());
        }
        let context = context.with_fact_log(Arc::clone(&shared_log));
        let tools = Arc::new(ExecutorTools {
            capability_operation: None,
            executor,
            checkpoint: None,
            events: None,
            persistence: None,
            context,
            permission: permission.clone(),
            checker: None,
            agent: None,
            execution_started: None,
            run_store: None,
            run_id: None,
            ledger: None,
            reports: None,
            targeted_paths: None,
            desktop_frame: completion.desktop_frame.clone(),
            pre_tool_hook_resolved: false,
            effect_dir: effect_dir.clone(),
        });
        let mut run = Self::open(effect_dir, Arc::new(completion), tools, config, session_id)?;
        run.log = shared_log;
        run.thread = thread;
        run.admitted_tools = admitted_tools;
        run.admitted_permission = permission;
        run.standing_digest = standing_digest;
        Ok(run)
    }

    /// Tool catalog frozen at admission.
    pub fn admitted_tool_catalog(&self) -> &[String] {
        &self.admitted_tools
    }

    /// Legacy numeric step limit; zero projects an absent ceiling to zero.
    pub fn admitted_step_limit(&self) -> u32 {
        self.limit.unwrap_or(0)
    }

    /// Actual transition ceiling, distinguishing no ceiling from an explicit zero peek.
    pub fn admitted_step_limit_option(&self) -> Option<u32> {
        self.limit
    }

    /// Completion gate required for this run. Admission cannot turn it off.
    pub fn completion_gate_required(&self) -> bool {
        self.completion_gate
    }

    /// Permission policy frozen at admission.
    pub fn admitted_permission(&self) -> &PermissionPolicy {
        &self.admitted_permission
    }

    /// Digest admitted for this run. Legacy logs leave this empty.
    pub fn standing_context_digest(&self) -> Option<&str> {
        self.standing_digest.as_deref()
    }

    /// Bind the host token tests cancel. [`Self::open_projected`] copies the session token.
    #[cfg(test)]
    pub(crate) fn with_host_cancel(mut self, cancel: tokio_util::sync::CancellationToken) -> Self {
        self.cancel = cancel;
        self
    }

    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn open_projected(
        workspace: &Path,
        session_id: &str,
        client: Arc<dyn LlmClient>,
        executor: Arc<ToolExecutor>,
        permission: PermissionPolicy,
        yolo_lanes: &[SessionLane],
        max_tool_rounds: usize,
        surface: SessionSurface,
    ) -> Result<Self> {
        Self::open_projected_with_original_model(
            workspace,
            session_id,
            client,
            executor,
            (permission, yolo_lanes, max_tool_rounds),
            surface,
            None,
        )
    }

    pub(crate) fn open_projected_with_original_model(
        workspace: &Path,
        session_id: &str,
        client: Arc<dyn LlmClient>,
        executor: Arc<ToolExecutor>,
        execution_policy: (PermissionPolicy, &[SessionLane], usize),
        surface: SessionSurface,
        original_model: Option<crate::agent_api::OriginalModelCallPort>,
    ) -> Result<Self> {
        Self::open_projected_for(
            workspace,
            session_id,
            client,
            executor,
            execution_policy,
            surface,
            RunOwner::Session(original_model),
        )
    }

    pub(crate) fn open_projected_for(
        workspace: &Path,
        session_id: &str,
        client: Arc<dyn LlmClient>,
        executor: Arc<ToolExecutor>,
        execution_policy: (PermissionPolicy, &[SessionLane], usize),
        surface: SessionSurface,
        owner: RunOwner,
    ) -> Result<Self> {
        let (effect_dir, original_model, child) = match owner {
            RunOwner::Session(original_model) => (
                crate::session_folder::effect_log_dir(workspace, session_id),
                original_model,
                false,
            ),
            RunOwner::Child { effect_dir } => (effect_dir, None, true),
        };
        let (permission, yolo_lanes, max_tool_rounds) = execution_policy;
        let mut surface = surface;
        let catalog = executor.definitions();
        let permission = permission.allow_yolo_lanes(yolo_lanes.iter().copied());
        let checker = surface.agent.permission_checker();
        let specs = lease_generation_specs(
            exposed_tool_specs(&catalog, |name| match &checker {
                Some(checker) => checker.expose_to_model(name),
                None => permission.expose_to_model(name),
            }),
            executor.as_ref(),
        );
        let admitted_tools: Vec<String> = specs.iter().map(|spec| spec.name.clone()).collect();
        let admitted_permission = permission.clone();
        let thread = thread_for_session(session_id);
        let shared_log = surface_fact_log(&surface).map_err(|error| anyhow::anyhow!(error))?;
        let shared_log = if !child {
            let epoch = shared_log.owner_epoch(&thread);
            let pinned = Arc::new(
                shared_log
                    .with_owner_epoch(&thread, epoch)
                    .map_err(|error| anyhow::anyhow!(error))?,
            );
            // Keep this Run's local `SessionSurface` pinned to the same owner
            // epoch without mutating the session's shared `fact_log` slot.
            surface.fact_log = Arc::new(std::sync::Mutex::new(Some(Arc::clone(&pinned))));
            pinned
        } else {
            shared_log
        };
        let writer = shared_log
            .try_writer_fence()
            .map_err(|error| anyhow::anyhow!(error))?;
        let mut facts = shared_log
            .read(&thread)
            .map_err(|error| anyhow::anyhow!(error))?;
        surface.agent.validate_durable_source(session_id, &facts)?;
        let policy =
            crate::work_policy::prepare_policy(&facts, &thread, surface.agent.work_policy())?;
        let policy_digest = policy
            .policy
            .as_ref()
            .map(crate::WorkPolicyV1::digest)
            .transpose()?;
        let tool_context = executor.registry().context();
        let workspace_ref = tool_context.workspace_services.workspace_ref();
        let continuation = match surface.goal_tick.as_deref() {
            Some((command, source)) => {
                // Re-validate the tick under this writer; a preview is never authority.
                let decision = crate::goal_control::preview_tick(
                    &facts,
                    session_id,
                    workspace_ref,
                    policy_digest.as_deref(),
                    command,
                    false,
                    Some(source),
                )?;
                if decision != crate::goal_control::GoalTickDecisionV1::Advance
                    || surface.run_id.as_deref() != Some(command.operation_id.as_str())
                {
                    anyhow::bail!(
                        "goal.conflict: automatic tick no longer advances ({})",
                        decision.as_str()
                    );
                }
                Some(source)
            }
            None => None,
        };
        // Preview stays a point-in-time view. Admission closes slices whose
        // owner stopped with a known tool outcome before another slice starts.
        // An unknown tool outcome refuses this slice instead of stacking on it.
        let reconciled = crate::goal_control::reconcile_slices(
            &facts,
            session_id,
            workspace_ref,
            policy_digest.as_deref(),
        )?;
        if !reconciled.is_empty() {
            shared_log.append(&thread, &reconciled, None)?;
            facts = shared_log.read(&thread)?;
            if let Some(completed) = crate::goal_control::prepare_completion(
                &facts,
                session_id,
                workspace_ref,
                policy_digest.as_deref(),
            )? {
                shared_log.append(&thread, &[completed], None)?;
                facts = shared_log.read(&thread)?;
            }
        }
        let mut goal = crate::goal_control::prepare_run(
            &facts,
            session_id,
            workspace_ref,
            policy_digest.as_deref(),
            surface.run_id.as_deref(),
            continuation,
        )?;
        if goal.is_some()
            && !surface.run_id.as_deref().is_some_and(|run_id| {
                original_model.as_ref().is_some_and(|original| {
                    original.admits_original_run(&shared_log, session_id, run_id)
                })
            })
        {
            anyhow::bail!(
                "goal.host_driver_conflict: goal execution requires the actual original Run and log"
            );
        }
        surface
            .ledger
            .lock()
            .map_err(|_| anyhow::anyhow!("goal receipt ledger lock poisoned"))?
            .bind_goal_continuation(continuation);
        if policy.policy.is_some()
            && !child
            && !original_model
                .as_ref()
                .is_some_and(|original| original.admits_original_log(&shared_log, session_id))
        {
            anyhow::bail!(
                "work_policy.invalid: bound policy requires the original admitted worker and log"
            );
        }
        surface.agent = surface.agent.with_work_policy(policy.policy.clone());
        let (completion, _) = LiveCompletion::new(Arc::clone(&client), permission.clone(), catalog);
        let completion = match &checker {
            Some(checker) => completion.with_visibility(Arc::clone(checker)),
            None => completion,
        };
        let events = surface.events.clone();
        let run_store = surface.run_store.clone();
        let run_id = surface.run_id.clone();
        let ask_user_run_id = run_id
            .clone()
            .unwrap_or_else(|| format!("{session_id}:{}", uuid::Uuid::new_v4()));
        let ledger = Some(Arc::clone(&surface.ledger));
        let reports = Some(Arc::clone(&surface.reports));
        let agent = surface.agent.clone();
        // Every call this run executes is model-requested. A host-direct
        // policy on the borrowed context belongs to the caller that started
        // the child, not to the tools its model asks for.
        let mut context = surface
            .agent
            .tool_context_handle()
            .without_host_direct_policy()
            .with_cancellation(surface.cancel.clone());
        if context.run_id().is_none() {
            context = context.with_run_id(ask_user_run_id.clone());
        }
        let completion = completion
            .with_surface(surface.clone())
            .with_original_model(original_model)
            .with_ask_user_run_id(ask_user_run_id.clone());
        let limits = surface.harness.as_ref();
        let mut config = session_harness_config_with(
            max_tool_rounds,
            agent.fact_compact_after_chars(),
            specs,
            limits.and_then(|options| options.step_limit),
            limits.and_then(|options| options.model_attempts),
        )?;
        if let Some(after_tokens) = agent.fact_compact_after_tokens() {
            config = config.with_token_compact(after_tokens, agent.fact_compact_keep_tokens());
        }
        if !agent.tool_executor_handle().host_owned_tools() {
            config = config.with_duplicate_threshold(agent.duplicate_tool_threshold());
        }
        let budget = limits
            .and_then(|options| options.tool_budget)
            .or(config.tool_budget_limit());
        let step_limit = config.step_limit_option();
        let model_attempts = config.model_attempts();
        let graph = Self::admit_graph(
            config,
            &FactRunHostMounts {
                compose: surface.harness.as_ref(),
                registry: surface.host_harness_registry.as_deref(),
                assembler: surface.host_harness_assembler.as_deref(),
                compactor: None,
            },
        )?;
        let agent_system = agent.admitted_system_prompt();
        // One shared writer for the actor and any Run-owned background
        // readers this run admits (WC-BG1); see `FactRun::log`.
        let context = context.with_fact_log(Arc::clone(&shared_log));
        let admission = crate::standing_context::admit(
            shared_log.as_ref(),
            &facts,
            workspace,
            &thread,
            Some(agent_system.as_str()),
            &[],
            &admitted_tools,
            budget,
            step_limit,
            model_attempts,
        )?;
        crate::work_policy::commit_policy(&shared_log, &writer, &thread, &policy)?;
        if let Some(prepared) = &mut goal {
            if let Some(pending) = prepared.pending.take() {
                let written = shared_log.append(&thread, &[pending], None)?;
                prepared.definition.goal_sequence = written
                    .first()
                    .ok_or_else(|| anyhow::anyhow!("original Goal Run binding was not retained"))?
                    .seq;
            }
        }
        let current_goal = goal.map(|prepared| prepared.definition);
        let standing_digest = admission.as_ref().map(|item| item.digest.clone());
        let mut completion = match admission {
            Some(admitted) => completion.with_standing(admitted.projection),
            None => completion,
        };
        completion.goal_context = current_goal
            .as_ref()
            .map(|goal| {
                let run_id = run_id
                    .as_deref()
                    .ok_or_else(|| anyhow::anyhow!("original Goal Run identity is absent"))?;
                crate::goal_control::render_run_context(goal, run_id).map_err(anyhow::Error::from)
            })
            .transpose()?;
        if surface.goal_tick.is_some() {
            completion.goal_user_text = current_goal
                .as_ref()
                .map(|goal| goal.goal.description.clone());
        }
        let existing_facts = shared_log.read(&thread)?;
        let durable_source =
            crate::store::SessionFactSourceV1::from_facts(session_id, &existing_facts)?;
        let checkpoint = surface.checkpoint.map(|checkpoint| CheckpointState {
            sink: checkpoint.sink,
            run_id: checkpoint.run_id,
            session_id: checkpoint.session_id,
            capability_binding: checkpoint.capability_binding,
            standing_context_digest: standing_digest.clone(),
            durable_source: durable_source.clone(),
            turns: Arc::new(AtomicUsize::new(0)),
        });
        let desktop_frame = completion.desktop_frame.clone();
        let completion = completion.with_checkpoint(checkpoint.clone());
        let execution_started = Some(completion.started_at);
        let fixed_prompt_tokens = Arc::clone(&completion.fixed_prompt_tokens);
        let prompt_tokens = Arc::new(AtomicU64::new(0));
        let completion = Arc::new(UsageStamp {
            inner: Arc::new(completion),
            prompt_tokens: Arc::clone(&prompt_tokens),
        });
        crate::baseline_snapshot::register_session_workspace(session_id, workspace);
        let compactor = Arc::new(SessionCompact {
            client: Arc::clone(&client),
            history: (Arc::clone(&shared_log), thread.clone()),
            source: durable_source,
            artifacts: executor.model_readable_artifact_store(),
            events: surface.events.clone(),
            budget: agent.fact_compaction_budget(),
            fixed_prompt_tokens,
            prompt_tokens,
        });
        let tools = Arc::new(ExecutorTools {
            capability_operation: None,
            executor,
            checkpoint,
            events,
            persistence: surface.persistence.clone(),
            context,
            permission,
            checker,
            agent: Some(agent),
            execution_started,
            run_store,
            run_id,
            ledger,
            reports,
            targeted_paths: Some(Arc::clone(&surface.targeted_paths)),
            desktop_frame,
            pre_tool_hook_resolved: false,
            effect_dir: effect_dir.clone(),
        });
        let mut run = Self::open_with_optional_step_limit(
            effect_dir,
            completion,
            tools,
            step_limit,
            ask_user_run_id,
            graph,
            Some(compactor),
        )?;
        run.thread = thread;
        run.admitted_tools = admitted_tools;
        run.admitted_permission = admitted_permission;
        run.standing_digest = standing_digest;
        run.current_goal = current_goal;
        run.cancel = surface.cancel.clone();
        run.log = shared_log;
        Ok(run)
    }

    pub(crate) fn current_goal(&self) -> Option<&crate::goal_control::DurableGoalDefinitionV1> {
        self.current_goal.as_ref()
    }

    fn open_log(&self) -> Result<Arc<FileLog>> {
        Ok(Arc::clone(&self.log))
    }

    /// Commit a host recovery assertion through the original actor input
    /// writer. This does not resume the actor or acquire a tool effect.
    pub(crate) fn append_recovery_unproved(
        &self,
        checkpoint: &crate::loop_checkpoint::LoopCheckpoint,
        session_id: &str,
    ) -> Result<()> {
        let input = recovery_unproved::RecoveryUnprovedV1::from_checkpoint(
            checkpoint,
            session_id,
            &self.thread,
        )?;
        let fact = input.into_fact()?;
        aster_effect::append_input(self.log.as_ref(), &self.thread, fact).map_err(|error| {
            anyhow::anyhow!("tool_effect_recovery_unproved_append_failed: {error}")
        })
    }

    pub fn read_facts(&self) -> Result<Vec<aster_effect::Fact>> {
        let log = self.open_log()?;
        log.read(&self.thread)
            .map_err(|error| anyhow::anyhow!(error))
    }

    /// An authoritative thread is immutable. Legacy callers may check an
    /// empty thread, but cannot erase preparation or settlement evidence.
    pub fn reset_thread_log(&self) -> Result<()> {
        if !self.read_facts()?.is_empty() {
            anyhow::bail!(
                "tool_effect_log_immutable: cannot reset thread '{}' in {}",
                self.thread,
                self.dir.display()
            );
        }
        Ok(())
    }

    /// Import conversation only when no authoritative conversation exists.
    /// An unverified terminal narrative may request verification again. A
    /// prepared invocation without its terminal is resumed at its original
    /// position so the actor records Unknown instead of losing that debt.
    pub(crate) fn seed_recovery_history(&self, history: &[Message], prompt: &str) -> Result<()> {
        self.seed_history(history)?;
        let facts = self.read_facts()?;
        let debt = receipts::fold_debt(&facts);
        if !debt.unresolved.is_empty() || debt.paths.is_empty() {
            return Ok(());
        }
        let terminal_narrative = facts
            .iter()
            .rev()
            .find(|fact| fact.kind == "model.turn")
            .is_some_and(|fact| fact.payload["kind"] == "text");
        if terminal_narrative {
            let text = format!(
                "{prompt}\n\n[recovery] Verify the already recorded workspace changes: {}. Do not repeat completed mutations.",
                debt.paths.join(", ")
            );
            self.log
                .append(
                    &self.thread,
                    &[message_fact(
                        format!("recovery-input:{}", facts.len()),
                        text,
                    )],
                    None,
                )
                .map_err(|error| anyhow::anyhow!(error))?;
        }
        Ok(())
    }

    /// Record prior turns so the new prompt is the only infer that runs.
    ///
    /// Each assistant text is a `model.turn` whose cause is `infer:{turn}:{cycle}`.
    /// An existing conversation log is already the control source and is left
    /// unchanged. Standing-context and policy metadata are not that conversation.
    pub fn seed_history(&self, history: &[Message]) -> Result<()> {
        seed_history(
            self.open_log()?.as_ref(),
            &self.thread,
            history,
            Some(self.dir.as_path()),
        )
    }

    pub async fn user_text(&self, text: &str) -> Result<aster_effect::Settlement<CodingView>> {
        self.user_text_with_attachments(text, &[]).await
    }

    /// Same turn as [`Self::user_text`], with image bytes stored beside `text`.
    ///
    /// Pixels are written under `{effect_dir}/images/` and the fact records
    /// only path/sha256 metadata. The model call reloads those bytes for the
    /// first look; later tool cycles stub the pixels.
    pub async fn user_text_with_attachments(
        &self,
        text: &str,
        attachments: &[Attachment],
    ) -> Result<aster_effect::Settlement<CodingView>> {
        let log = self.open_log()?;
        // E4: do not full-parse the JSONL effect log just to mint a key —
        // ingest/append will read again. Uuid keeps keys unique without O(n).
        let key = format!("m-{}", uuid::Uuid::new_v4());
        ingest_coding_with_optional_limit(
            &self.actor,
            log.as_ref(),
            Arc::clone(&self.services),
            &self.thread,
            user_message_fact(key, text, attachments, &self.dir)?,
            self.limit,
            &self.cancel,
        )
        .await
        .map_err(exit_to_error)
    }

    pub async fn steer(&self, text: &str) -> Result<aster_effect::Settlement<CodingView>> {
        self.user_text(text).await
    }

    /// Resume using the transition ceiling captured at admission.
    pub async fn resume(&self) -> Result<aster_effect::Settlement<CodingView>> {
        let log = self.open_log()?;
        resume_coding_with_optional_limit(
            &self.actor,
            log.as_ref(),
            Arc::clone(&self.services),
            &self.thread,
            self.limit,
            &self.cancel,
        )
        .await
        .map_err(exit_to_error)
    }

    pub async fn resume_limit(&self, limit: u32) -> Result<aster_effect::Settlement<CodingView>> {
        let log = self.open_log()?;
        resume_coding_with_cancel(
            &self.actor,
            log.as_ref(),
            Arc::clone(&self.services),
            &self.thread,
            limit,
            &self.cancel,
        )
        .await
        .map_err(exit_to_error)
    }

    pub async fn confirm(
        &self,
        tool_call_id: &str,
        approved: bool,
    ) -> Result<aster_effect::Settlement<CodingView>> {
        let log = self.open_log()?;
        let key = format!("c-{}", uuid::Uuid::new_v4());
        ingest_coding_with_optional_limit(
            &self.actor,
            log.as_ref(),
            Arc::clone(&self.services),
            &self.thread,
            confirm_fact(key, tool_call_id, approved),
            self.limit,
            &self.cancel,
        )
        .await
        .map_err(exit_to_error)
    }

    /// Append `confirmation.answered` only when this tool id is the parked one.
    pub async fn confirm_if_pending(&self, tool_call_id: &str, approved: bool) -> Result<bool> {
        // Reuse the resume settlement's log length — avoid a second full
        // JSONL parse via read_facts() just to detect append.
        let before = match self.resume_limit(0).await {
            Ok(settled) => {
                let pending = settled.view.phase == CodingPhase::Confirm
                    && settled
                        .view
                        .pending_confirmation
                        .as_ref()
                        .is_some_and(|pending| pending.tool_call_id == tool_call_id);
                if !pending {
                    return Ok(false);
                }
                settled.log.len()
            }
            Err(error) => {
                if error
                    .downcast_ref::<aster_effect::ActorError>()
                    .is_some_and(|cause| {
                        matches!(cause, aster_effect::ActorError::StepLimit { .. })
                    })
                {
                    return Ok(false);
                }
                return Err(error);
            }
        };
        let settled = self.confirm(tool_call_id, approved).await?;
        Ok(settled.log.len() > before)
    }

    pub async fn answer(&self, text: &str) -> Result<aster_effect::Settlement<CodingView>> {
        let log = self.open_log()?;
        let key = format!("a-{}", uuid::Uuid::new_v4());
        ingest_coding_with_optional_limit(
            &self.actor,
            log.as_ref(),
            Arc::clone(&self.services),
            &self.thread,
            answer_fact(key, text),
            self.limit,
            &self.cancel,
        )
        .await
        .map_err(exit_to_error)
    }

    pub async fn append_model_turn(&self, payload: serde_json::Value) -> Result<()> {
        let log = self.open_log()?;
        log.append(
            &self.thread,
            &[NewFact {
                kind: "model.turn".into(),
                key: "model:bad".into(),
                payload,
            }],
            None,
        )
        .map_err(|error| anyhow::anyhow!(error))?;
        Ok(())
    }
}

#[cfg(test)]
#[path = "fact_control_tests.rs"]
mod tests;

#[cfg(test)]
mod unsettled_debt_tests {
    use super::unsettled_mutation_paths;
    use aster_effect::Fact;

    fn fact(kind: &str, payload: serde_json::Value) -> Fact {
        Fact {
            seq: 0,
            kind: kind.to_string(),
            key: String::new(),
            cause: None,
            payload,
        }
    }

    #[test]
    fn unsettled_mutation_paths_reads_only_past_the_last_settlement() {
        let settled = fact("turn.complete", serde_json::json!({"terminal": "verified"}));
        let mut mutation_turn = fact(
            "model.turn",
            serde_json::json!({"kind": "tool", "call": {"id":"edit-one", "name": "edit", "args": {"file_path": "src/lib.rs"}}}),
        );
        mutation_turn.key = "model:1:0".into();
        let mut mutation_result = fact(
            "tool.result",
            serde_json::json!({"ok": true,"toolCallId":"edit-one"}),
        );
        mutation_result.key = "tool-result:1:0:edit-one".into();
        let read_turn = fact(
            "model.turn",
            serde_json::json!({"kind": "tool", "call": {"name": "read", "args": {"file_path": "x.rs"}}}),
        );
        // Debt before a settlement is owed; after the last settlement it
        // is not (the marker alone bounds the replay).
        let owed = unsettled_mutation_paths(&[
            mutation_turn.clone(),
            mutation_result.clone(),
            settled.clone(),
            read_turn,
        ]);
        assert!(owed.is_empty(), "settled mutations are not owed: {owed:?}");
        let owed = unsettled_mutation_paths(&[settled, mutation_turn, mutation_result]);
        assert_eq!(owed, vec!["src/lib.rs".to_string()]);
    }
}

#[cfg(test)]
mod model_governance_tests;

#[cfg(test)]
mod model_error_tests;

#[cfg(test)]
mod steer_terminal_tests;

#[cfg(test)]
mod conversation_history_tests;

#[cfg(test)]
mod tool_history_tests;

#[cfg(test)]
mod approval_identity_tests;

#[cfg(test)]
mod no_count_limit_tests;

#[cfg(test)]
mod stdio_settlement_formal_verification;
