//! `acp::Agent` backed by aster-core fact-log sessions.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;

use agent_client_protocol as acp;
use agent_client_protocol::Client;
use aster_core::{Agent, AgentEvent, AgentSession, SessionOptions};
use tokio::sync::{watch, Mutex, OwnedMutexGuard};
use tokio::task::JoinHandle;

use crate::config::LaunchConfig;

mod attempt;
#[cfg(test)]
mod cancel_http_tests;
mod client_fs;
mod commands;
mod emit;
mod extensions;
mod follow_up;
mod goal_ext;
mod host_methods;
mod inspection_commands;
mod local_embedding;
mod memory_management;
mod model_discovery;
#[cfg(test)]
mod model_discovery_tests;
mod models;
#[cfg(test)]
mod native_send_now_tests;
mod permission_ask;
mod permission_state;
mod protocol;
mod resume;
mod sampling;
mod session_catalog;
mod session_open;
mod session_title;
mod tool_render;
mod turn;
mod unattended_turn;
mod workspace_scope;
mod worktree_methods;

use emit::{context_usage, note_child_progress};
#[cfg(test)]
use emit::{progress_duration_ms, progress_tokens_used, subagent_finished_update};
use extensions::answer_wiki_search;
#[cfg(test)]
use extensions::{parse_interject_params, recorded_session_homes, remove_recorded_session_under};
use host_methods::{session_tooling_projection, HostMethod};
use models::{effort_guideline, effort_limits, EffortLimits};
#[cfg(test)]
use models::{effort_limits_from_meta, reasoning_effort_token};
#[cfg(test)]
use permission_ask::tool_permission_request;
use permission_ask::{
    answer_from_permission_outcome, claim_question_prompt, followup_message, question_has_choices,
    question_permission_request,
};
#[cfg(test)]
use permission_ask::{
    permission_response_always, permission_response_approved, question_permission_options,
};
use permission_state::{
    ClientPermissionRules, PermissionPosture, ResearchGate, SessionPermissions,
};
#[cfg(test)]
use sampling::resolve_consent_session;
use sampling::serve_sampling_consent;
#[cfg(test)]
use session_open::union_mcp_desired;
use session_open::{acp_mcp_to_config, session_mcp_configs};
#[cfg(test)]
use tool_render::{edit_diff, preview_text};
use tool_render::{
    prepared_raw_input, preview_text_owned, streaming_bash_delta, task_to_plan_entry,
    tool_call_content, tool_kind_for, tool_publication_output, tool_raw_output, tool_title,
};
use turn::{agent_failure_error, worker_join_failure};
#[cfg(test)]
use turn::{should_emit_end_text, turn_outcome_payload};

const NO_MODEL_CONFIGURED: &str =
    "no model is configured; open /config and save ~/.aster/config.acl, then start aster again";

/// Empty launch ids are not model names. Callers surface [`NO_MODEL_CONFIGURED`]
/// instead of asking the provider parser to split a blank string.
fn configured_model_id(model_id: &str) -> Result<&str, &'static str> {
    let model_id = model_id.trim();
    if model_id.is_empty() {
        Err(NO_MODEL_CONFIGURED)
    } else {
        Ok(model_id)
    }
}

/// Prompts that may wait behind the active turn before the newest one is
/// rejected. Half the run-control inbox cap (64): each queued entry is a
/// full user turn, and a client this far ahead is malfunctioning.
const MAX_QUEUED_PROMPTS: usize = 32;
const MODEL_CONFIG_ID: &str = "model";
const HOST_SEMANTIC_READINESS_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// Build retrieval options with a bounded wait for initial local indexing so fast first turns do not race a cold CPU index.
pub(super) fn host_workspace_retrieval_options(
    provider: Arc<dyn aster_core::EmbeddingProvider>,
) -> aster_core::WorkspaceRetrievalOptions {
    aster_core::WorkspaceRetrievalOptions::new(provider)
        .with_semantic_readiness_timeout(HOST_SEMANTIC_READINESS_TIMEOUT)
}

/// A reserved spot in a [`TurnQueue`]'s waiting count. Dropping it (turn
/// granted, future cancelled, or task panicked) gives the slot back — a
/// dropped prompt future must not permanently shrink the queue.
struct WaitingSlot<'a> {
    waiting: &'a std::sync::atomic::AtomicUsize,
}

impl Drop for WaitingSlot<'_> {
    fn drop(&mut self) {
        self.waiting
            .fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
    }
}

/// Serializes turns: a prompt arriving mid-turn queues here instead of
/// failing with "already has an active operation" (the pager's send-now
/// and queue reissue both rely on the agent accepting and serializing).
/// The wait is bounded — without a cap, a client that piles prompts
/// without waiting grows queued turns (and their held prompt state)
/// without end.
#[derive(Default)]
struct TurnQueue {
    lock: Arc<tokio::sync::Mutex<()>>,
    replacement: Arc<tokio::sync::Mutex<()>>,
    waiting: std::sync::atomic::AtomicUsize,
    priority_waiting: std::sync::atomic::AtomicUsize,
    priority_done: tokio::sync::Notify,
    cancel_all_epoch: std::sync::atomic::AtomicU64,
    active_prompt: std::sync::atomic::AtomicBool,
    queued: std::sync::Mutex<Vec<(String, String)>>,
}

struct QueuedPromptGuard<'a> {
    queue: &'a TurnQueue,
    prompt_id: String,
}

impl Drop for QueuedPromptGuard<'_> {
    fn drop(&mut self) {
        let mut queued = self
            .queue
            .queued
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(pos) = queued.iter().position(|(id, _)| id == &self.prompt_id) {
            queued.remove(pos);
        }
    }
}

struct ActivePromptGuard<'a> {
    queue: &'a TurnQueue,
}

impl Drop for ActivePromptGuard<'_> {
    fn drop(&mut self) {
        self.queue
            .active_prompt
            .store(false, std::sync::atomic::Ordering::Release);
    }
}

struct PriorityWaitGuard<'a> {
    queue: &'a TurnQueue,
}

impl Drop for PriorityWaitGuard<'_> {
    fn drop(&mut self) {
        if self
            .queue
            .priority_waiting
            .fetch_sub(1, std::sync::atomic::Ordering::AcqRel)
            == 1
        {
            self.queue.priority_done.notify_waiters();
        }
    }
}

impl TurnQueue {
    fn new() -> Self {
        Self::default()
    }

    fn is_locked(&self) -> bool {
        self.lock.try_lock().is_err()
    }

    fn register_queued(
        &self,
        prompt_id: String,
        text: String,
    ) -> (QueuedPromptGuard<'_>, Vec<(String, String)>) {
        let snapshot = {
            let mut queued = self
                .queued
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            queued.push((prompt_id.clone(), text));
            queued.clone()
        };
        (
            QueuedPromptGuard {
                queue: self,
                prompt_id,
            },
            snapshot,
        )
    }

    fn queued_snapshot(&self) -> Vec<(String, String)> {
        self.queued
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    fn is_prompt_active(&self) -> bool {
        self.active_prompt
            .load(std::sync::atomic::Ordering::Acquire)
    }

    fn enter_prompt(&self) -> ActivePromptGuard<'_> {
        self.active_prompt
            .store(true, std::sync::atomic::Ordering::Release);
        ActivePromptGuard { queue: self }
    }

    fn cancel_all_epoch(&self) -> u64 {
        self.cancel_all_epoch
            .load(std::sync::atomic::Ordering::Acquire)
    }

    fn bump_cancel_all(&self) {
        self.cancel_all_epoch
            .fetch_add(1, std::sync::atomic::Ordering::AcqRel);
    }

    /// Reserve a waiting slot, rejecting the prompt once MAX_QUEUED_PROMPTS
    /// are already queued behind the active turn.
    fn reserve(&self) -> Option<WaitingSlot<'_>> {
        use std::sync::atomic::Ordering;
        let now = self.waiting.fetch_add(1, Ordering::AcqRel) + 1;
        if now > MAX_QUEUED_PROMPTS {
            self.waiting.fetch_sub(1, Ordering::AcqRel);
            return None;
        }
        Some(WaitingSlot {
            waiting: &self.waiting,
        })
    }

    /// Queue for the turn lock after reserving a slot. When `priority` is true
    /// (`sendNow`), normal queued prompts yield so the urgent prompt runs next
    /// instead of waiting behind FIFO normal prompts.
    async fn lock_reserved_with_priority(
        self: &Arc<Self>,
        slot: WaitingSlot<'_>,
        priority: bool,
    ) -> OwnedMutexGuard<()> {
        use std::sync::atomic::Ordering;
        if priority {
            self.priority_waiting.fetch_add(1, Ordering::AcqRel);
            let _priority_guard = PriorityWaitGuard { queue: self };
            let permit = Arc::clone(&self.lock).lock_owned().await;
            drop(slot);
            return permit;
        }
        loop {
            while self.priority_waiting.load(Ordering::Acquire) > 0 {
                let notified = self.priority_done.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                if self.priority_waiting.load(Ordering::Acquire) == 0 {
                    break;
                }
                notified.await;
            }
            let permit = Arc::clone(&self.lock).lock_owned().await;
            if self.priority_waiting.load(Ordering::Acquire) == 0 {
                drop(slot);
                return permit;
            }
            drop(permit);
        }
    }

    async fn lock_reserved(self: &Arc<Self>, slot: WaitingSlot<'_>) -> OwnedMutexGuard<()> {
        self.lock_reserved_with_priority(slot, false).await
    }

    /// Queue for the turn lock. The slot is held while waiting (so a
    /// cancelled future returns it) and released the moment the permit is
    /// granted — the running turn is not a waiter.
    async fn acquire_owned(self: &Arc<Self>) -> Option<OwnedMutexGuard<()>> {
        let slot = self.reserve()?;
        Some(self.lock_reserved(slot).await)
    }

    fn reserve_replacement(&self) -> acp::Result<OwnedMutexGuard<()>> {
        Arc::clone(&self.replacement)
            .try_lock_owned()
            .map_err(|_| acp::Error::invalid_params().data("session replacement is in progress"))
    }
}

/// Sessions whose `session/load` has started and not yet inserted a live
/// session. `aster/session/info` waits here. A lookup that runs first answers
/// `unknown session id` while the pager is still on "Loading session".
struct InflightSessionLoads {
    open: std::sync::Mutex<HashMap<String, watch::Sender<bool>>>,
}

impl InflightSessionLoads {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            open: std::sync::Mutex::new(HashMap::new()),
        })
    }

    /// Admit one exclusive `session/load` owner. A second concurrent begin for
    /// the same id fails closed (E5) instead of returning an empty no-op guard
    /// that still ran a parallel unguarded load.
    fn begin(self: &Arc<Self>, session_id: &str) -> Result<SessionLoadGuard, ()> {
        let mut open = self.open.lock().unwrap_or_else(|err| err.into_inner());
        if open.contains_key(session_id) {
            return Err(());
        }
        let (sender, _) = watch::channel(false);
        open.insert(session_id.to_string(), sender);
        Ok(SessionLoadGuard {
            loads: Some(Arc::clone(self)),
            id: session_id.to_string(),
        })
    }

    async fn wait(&self, session_id: &str) {
        let mut receiver = {
            let open = self.open.lock().unwrap_or_else(|err| err.into_inner());
            let Some(sender) = open.get(session_id) else {
                return;
            };
            sender.subscribe()
        };
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(20);
        loop {
            if *receiver.borrow() {
                return;
            }
            let now = tokio::time::Instant::now();
            if now >= deadline {
                return;
            }
            match tokio::time::timeout(deadline - now, receiver.changed()).await {
                Ok(Ok(())) => {}
                _ => return,
            }
        }
    }

    fn publish(&self, session_id: &str) {
        let open = self.open.lock().unwrap_or_else(|err| err.into_inner());
        if let Some(sender) = open.get(session_id) {
            sender.send_replace(true);
        }
    }

    fn remove(&self, session_id: &str) {
        self.open
            .lock()
            .unwrap_or_else(|err| err.into_inner())
            .remove(session_id);
    }
}

/// Drops the in-flight marker on every `load_session` exit, including `?`.
struct SessionLoadGuard {
    loads: Option<Arc<InflightSessionLoads>>,
    id: String,
}

impl SessionLoadGuard {
    fn ready(&self) {
        if let Some(loads) = &self.loads {
            loads.publish(&self.id);
        }
    }
}

impl Drop for SessionLoadGuard {
    fn drop(&mut self) {
        if let Some(loads) = self.loads.take() {
            loads.remove(&self.id);
        }
    }
}

struct LiveSession {
    session: Arc<AgentSession>,
    workspace: PathBuf,
    model_id: String,
    effort: Option<EffortLimits>,
    /// Desired next-run permission state, shared with temporary admission guards.
    permissions: Arc<std::sync::Mutex<SessionPermissions>>,
    /// Same deny list `open_local_asset` reads while a turn is in flight.
    asset_denies: std::sync::Arc<std::sync::Mutex<Vec<String>>>,
    /// Standing Studio instructions admitted into the system prompt at build.
    host: crate::host_context::StudioHost,
    /// Plugin executables from `_meta.asterTools`, reapplied when the session is replaced.
    plugin_tools: Vec<serde_json::Value>,
    /// Admitted assemble list for this process. A later list starts a new session.
    components: Vec<String>,
    /// When the in-flight turn started (WC-NOTIFY1: the completion bell
    /// fires only for runs past the configured floor).
    turn_started: std::sync::Mutex<Option<std::time::Instant>>,
    /// UTC ms for the same turn start (pager `turnStartMs` / `streamStartMs`).
    turn_started_ms: std::sync::Mutex<Option<i64>>,
    /// Serializes turns: a prompt arriving mid-turn queues here instead of
    /// failing with "already has an active operation" (the pager's send-now
    /// and queue reissue both rely on the agent accepting and serializing).
    turn_queue: Arc<TurnQueue>,
    /// Session-scoped MCP servers (the `mcp_servers` this session was opened
    /// with). The agent-global manager serves the UNION of all live
    /// sessions' sets, so one session's sync can never delete another's.
    mcp_servers: Vec<aster_core::mcp::McpServerConfig>,
}

#[derive(Default)]
struct TurnGeneration {
    number: u64,
    prompt_id: Option<String>,
    follow_up: Option<follow_up::TurnFollowUp>,
    completed_prompts: std::collections::VecDeque<(String, serde_json::Value)>,
    /// Prompt IDs cancelled before they acquired `turn_permit` and bumped `number`.
    cancelled_prompt_ids: std::collections::VecDeque<String>,
}

/// Inputs shared by session creation and in-place replacement. Keeping one
/// typed value prevents model changes from dropping a workspace, host or MCP
/// contribution while rebuilding the session.
struct SessionSetup<'a> {
    workspace: PathBuf,
    model_id: &'a str,
    effort: Option<EffortLimits>,
    host: crate::host_context::StudioHost,
    components: &'a [String],
    mcp_servers: Vec<aster_core::mcp::McpServerConfig>,
}

/// Skill roots the interactive session scans. Existing directories only.
/// Configured ACL paths join the workspace when they are relative. The user
/// directory `~/.aster/skills` is included so installed user skills are visible
/// without editing `skill_dirs`.
fn session_capability_note(
    semantic: bool,
    hooks: usize,
    pending_hooks: usize,
    mcp_servers: usize,
    memory: &str,
) -> String {
    // The search tool's schema reports the currently callable modes.
    let retrieval = if semantic {
        "If the index is degraded, semantic leaves the tool definition; hybrid retains available channels."
    } else {
        "Semantic retrieval is disabled."
    };
    format!(
        "Session capabilities:\n\
         {retrieval}\n\
         code_symbols and code_navigation start LSP on first call.\n\
         memory: {memory}.\n\
         hooks: {hooks}. pending hooks: {pending_hooks}. mcp: {mcp_servers}."
    )
}

fn session_memory_dir(workspace: &std::path::Path, config: &aster_core::CodeConfig) -> PathBuf {
    config
        .memory_dir
        .clone()
        .unwrap_or_else(|| aster_core::state_root::workspace_state_dir(workspace).join("memory"))
}

fn discovered_command_hooks(
    workspace: &std::path::Path,
    home: Option<&std::path::Path>,
    trust_path: &std::path::Path,
) -> (
    Option<Arc<aster_core::hooks::CommandHookExecutor>>,
    usize,
    usize,
) {
    match aster_core::hooks::CommandHookExecutor::discover(
        workspace,
        home,
        trust_path.to_path_buf(),
    ) {
        Ok(executor) => {
            let (hooks, pending) = executor.discovered_and_pending();
            (Some(executor), hooks, pending)
        }
        Err(error) => {
            tracing::error!(%error, "command hooks were not loaded; this session has no hook executor");
            (None, 0, 0)
        }
    }
}

fn append_slot_extra(slots: &mut aster_core::SystemPromptSlots, body: &str) {
    if body.is_empty() {
        return;
    }
    slots.extra = Some(match slots.extra.take() {
        Some(existing) if !existing.is_empty() => format!("{existing}\n\n{body}"),
        _ => body.to_string(),
    });
}

fn initialize_rules_from_meta(meta: Option<&acp::Meta>) -> acp::Result<Option<String>> {
    let read = |key: &str| -> acp::Result<Option<String>> {
        match meta.and_then(|meta| meta.get(key)) {
            None => Ok(None),
            Some(serde_json::Value::String(value)) => Ok(Some(value.clone())),
            Some(_) => Err(acp::Error::invalid_params().data(format!("{key} must be a string"))),
        }
    };
    let rules = read("rules")?;
    let replacement = read("systemPromptOverride")?;
    if replacement.is_some_and(|value| !value.trim().is_empty()) {
        return Err(acp::Error::invalid_params().data(
            "systemPromptOverride is not supported: Aster preserves its core runtime and safety contracts. Use --rules / --append-system-prompt to append instructions.",
        ));
    }
    Ok(rules.filter(|value| !value.trim().is_empty()))
}

fn interactive_skill_dirs(workspace: &std::path::Path, configured: &[PathBuf]) -> Vec<PathBuf> {
    let home = process_skill_home();
    let (dirs, missing) = interactive_skill_dirs_from(workspace, configured, home.as_deref());
    for path in missing {
        tracing::error!(
            path = %path.display(),
            "configured skill directory is missing; skills from this path are not loaded"
        );
    }
    dirs
}

/// Non-empty `HOME`, otherwise non-empty `USERPROFILE`. Windows leaves
/// `HOME` unset, and an empty `HOME` must not hide the profile skills.
fn skill_home_from(
    home: Option<&std::ffi::OsStr>,
    user_profile: Option<&std::ffi::OsStr>,
) -> Option<PathBuf> {
    [home, user_profile]
        .into_iter()
        .flatten()
        .find(|value| !value.is_empty())
        .map(PathBuf::from)
}

fn process_skill_home() -> Option<PathBuf> {
    skill_home_from(
        std::env::var_os("HOME").as_deref(),
        std::env::var_os("USERPROFILE").as_deref(),
    )
}

/// Directories a session should WATCH for later installs even though they do
/// not exist yet. Workspace and home use the same roots (`skills`,
/// `.agents/skills`, `.claude/skills`, `.codex/skills`, `.kstudio/skills`,
/// `.aster/skills`). The first install creates one of these; the next catalog
/// refresh or Skill lookup then loads the package.
fn watched_skill_dirs(workspace: &std::path::Path) -> Vec<PathBuf> {
    watched_skill_dirs_under(workspace, process_skill_home().as_deref())
}

fn session_skill_dirs(workspace: &std::path::Path, configured: &[PathBuf]) -> Vec<PathBuf> {
    let explicit: Vec<PathBuf> = configured
        .iter()
        .map(|dir| {
            if dir.is_absolute() {
                dir.clone()
            } else {
                workspace.join(dir)
            }
        })
        .collect();
    let legacy = workspace.join(".kstudio").join("skills");
    interactive_skill_dirs(workspace, configured)
        .into_iter()
        .filter(|dir| explicit.contains(dir) || dir != &legacy)
        .collect()
}

fn session_watched_skill_dirs(workspace: &std::path::Path) -> Vec<PathBuf> {
    let legacy = workspace.join(".kstudio").join("skills");
    watched_skill_dirs(workspace)
        .into_iter()
        .filter(|dir| dir != &legacy)
        .collect()
}

fn watched_skill_dirs_under(
    workspace: &std::path::Path,
    home: Option<&std::path::Path>,
) -> Vec<PathBuf> {
    let mut dirs = aster_core::skills::agent_skill_roots(workspace);
    if let Some(home) = home {
        dirs.extend(aster_core::skills::agent_skill_roots(home));
    }
    dirs
}

fn interactive_skill_dirs_from(
    workspace: &std::path::Path,
    configured: &[PathBuf],
    home: Option<&std::path::Path>,
) -> (Vec<PathBuf>, Vec<PathBuf>) {
    interactive_skill_dirs_under(workspace, configured, home)
}

fn interactive_skill_dirs_under(
    workspace: &std::path::Path,
    configured: &[PathBuf],
    home: Option<&std::path::Path>,
) -> (Vec<PathBuf>, Vec<PathBuf>) {
    // Trust order for the skill registry (later path wins same name): home →
    // configured → workspace/project. Alphabetical `sort()` inverted that
    // (P4) so a home path could shadow the project by name alone.
    let mut dirs = Vec::new();
    let mut missing = Vec::new();
    if let Some(home) = home {
        for personal in aster_core::skills::agent_skill_roots(home) {
            if personal.is_dir() {
                dirs.push(personal);
            }
        }
    }
    for dir in configured {
        let path = if dir.is_absolute() {
            dir.clone()
        } else {
            workspace.join(dir)
        };
        if path.is_dir() {
            dirs.push(path);
        } else {
            missing.push(path);
        }
    }
    for project in aster_core::skills::agent_skill_roots(workspace) {
        if project.is_dir() {
            dirs.push(project);
        }
    }
    dirs = dedup_paths_preserve_order(dirs);
    missing = dedup_paths_preserve_order(missing);
    (dirs, missing)
}

fn dedup_paths_preserve_order(paths: Vec<PathBuf>) -> Vec<PathBuf> {
    let mut seen = std::collections::HashSet::new();
    paths
        .into_iter()
        .filter(|path| seen.insert(path.clone()))
        .collect()
}

/// Snapshot directory for one interactive core session.
///
/// ACL `sessions_dir` wins. Otherwise the store sits beside the pager tree
/// at `<product home>/session-store`.
fn interactive_session_store_dir_from(
    configured: Option<&std::path::Path>,
    aster_home: Option<&std::ffi::OsStr>,
    os_home: Option<&std::ffi::OsStr>,
) -> PathBuf {
    if let Some(dir) = configured {
        return dir.to_path_buf();
    }
    if let Some(home) = aster_home.filter(|value| !value.is_empty()) {
        return PathBuf::from(home).join("session-store");
    }
    if let Some(home) = os_home.filter(|value| !value.is_empty()) {
        return PathBuf::from(home).join(".aster").join("session-store");
    }
    PathBuf::from(".aster").join("session-store")
}

/// WC-NOTIFY1: whether a completed run owes the configured completion
/// signal. Pure so the floor and the closed set stay pinnable without
/// a terminal.
fn completion_bell_due(
    notifications: &aster_core::config::NotificationsConfig,
    elapsed: std::time::Duration,
) -> bool {
    matches!(
        notifications.run_completion,
        aster_core::config::RunCompletionSignal::Bell
    ) && elapsed.as_secs() >= notifications.min_seconds
}

fn posture_policy(posture: &str, denies: &[String]) -> aster_core::permissions::PermissionPolicy {
    let mut policy = aster_core::permissions::policy_for_posture(posture);
    for rule in denies {
        policy = policy.deny(rule);
    }
    // Published catalog reads only. Deny rules above still win. Other tools stay
    // on the posture; this does not switch the session to yolo.
    policy
        .allow("open_local_asset")
        .allow("search_wiki")
        .allow("search_memory")
}

#[cfg(test)]
fn remember_denies(live: &mut LiveSession) {
    let denies = live
        .permissions
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .denies
        .clone();
    *live
        .asset_denies
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner) = denies;
}

/// ACP agent that owns live [`AgentSession`] values keyed by ACP session id.
pub struct AsterCodeAgent {
    launch: LaunchConfig,
    managed_memory: Arc<aster_core::durable_memory_vec::LazyFileMemoryStore>,
    /// Set once the stdio `AgentSideConnection` is built (chicken/egg with
    /// ACP ctor). `Rc`-shared so the sampling consent consumer (spawned on
    /// the same LocalSet) reads the live connection.
    client: Rc<RefCell<Option<Rc<acp::AgentSideConnection>>>>,
    core_agent: Mutex<Option<Arc<Agent>>>,
    /// One bounded filesystem inventory at a time; the blocking worker owns
    /// the permit even if its ACP request future is dropped.
    catalog_queries: Arc<tokio::sync::Semaphore>,
    /// `Arc`-shared with the sampling consent consumer, which resolves a
    /// server's owning session before asking a question.
    sessions: Arc<Mutex<HashMap<String, Arc<LiveSession>>>>,
    /// Load markers for sessions not yet in `sessions`.
    session_loads: Arc<InflightSessionLoads>,
    model_id: Mutex<String>,
    /// Last `/effort` selection. Applied on every core session open.
    effort: Mutex<Option<EffortLimits>>,
    launch_model_override: bool,
    launch_effort_override: bool,
    detected_models: std::sync::RwLock<HashMap<String, model_discovery::DetectedModel>>,
    client_model_discovery: std::cell::Cell<bool>,
    /// Durable `/goal` objectives keyed by ACP session id.
    goals: Mutex<HashMap<String, crate::goal::DurableGoal>>,
    /// Monotonic turn generation per session. `cancel` records the generation
    /// that was in flight, so a late cancel cannot mark the next turn.
    turn_generation: Mutex<HashMap<String, TurnGeneration>>,
    /// Generation `cancel` observed for each session.
    cancelled_generation: Mutex<HashMap<String, u64>>,
    /// Wakes `stream_turn` after `cancel` records the generation.
    /// `notify_waiters` does not store a permit, so the turn also reads the map.
    turn_cancel: std::sync::Arc<tokio::sync::Notify>,
    manual_compactions: RefCell<HashMap<String, tokio_util::sync::CancellationToken>>,
    /// MCP servers loaded from the launch config, captured before a session
    /// list is applied. Session servers replace same-named entries; an empty
    /// session list leaves this baseline in place.
    config_mcp: Mutex<Option<Vec<aster_core::mcp::McpServerConfig>>>,
    opening_session_mcp: RefCell<HashMap<String, Vec<aster_core::mcp::McpServerConfig>>>,
    plugin_selection: Option<crate::PluginSelectionHost>,
    /// Present after a launcher asks in `session/new` `_meta.asterStudioDocuments`,
    /// or after the legacy `--studio-documents` process flag.
    documents: RefCell<Option<Arc<crate::document_read::DocumentBridge>>>,
    /// The consent channel the sampling factory's bridge parks asks on;
    /// built at construction, consumed by the task spawned at
    /// `set_client` (a LocalSet context, per the document-read worker
    /// precedent). Without a client the receiver is never polled and
    /// every ask times out refused — fail closed.
    consent_tx:
        RefCell<Option<tokio::sync::mpsc::Sender<crate::sampling_consent::SamplingConsentAsk>>>,
    consent_rx:
        RefCell<Option<tokio::sync::mpsc::Receiver<crate::sampling_consent::SamplingConsentAsk>>>,
    /// `--unattended` only. `None` for every interactive host.
    unattended: Option<crate::unattended::Unattended>,
    /// What the untrusted workspace layer was refused or left pending.
    workspace_admission: aster_core::config::WorkspaceLayerAdmission,
    client_reads_files: std::cell::Cell<bool>,
    client_terminal_markdown: std::cell::Cell<bool>,
    computer: RefCell<Option<Arc<crate::document_read::DocumentBridge>>>,
    computer_per_turn: std::cell::Cell<bool>,
    computer_local_approval: std::cell::Cell<bool>,
    client_english_ui: std::cell::Cell<bool>,
    /// Trusted launcher instructions from initialize, kept separate from the
    /// workspace configuration and applied whenever a session is opened.
    client_rules: RefCell<Option<String>>,
    client_permissions: RefCell<ClientPermissionRules>,
    /// This process created `~/.aster/config.acl`. The pager opens `/config`.
    first_run_config: bool,
    #[cfg(test)]
    goal_planning_idle_timeout_override: Option<std::time::Duration>,
    #[cfg(test)]
    goal_transient_recovery_delay_override: Option<std::time::Duration>,
}

fn model_picker_label(provider_name: &str, display_name: &str) -> String {
    if provider_name == "grok" {
        format!("grok · {display_name}")
    } else if provider_name == "cursor" {
        format!("cursor · {display_name}")
    } else if provider_name == "codex" {
        format!("codex · {display_name}")
    } else {
        format!("{provider_name}/{display_name}")
    }
}

fn model_picker_description(
    provider_name: &str,
    source: Option<aster_core::config::AccountImport>,
) -> String {
    use aster_core::config::AccountImport;
    match source {
        Some(AccountImport::Grok) => "Imported Legacy CLI account".to_string(),
        Some(AccountImport::Cursor) => "Logged-in Cursor account".to_string(),
        Some(AccountImport::Codex) => "Logged-in Codex account".to_string(),
        Some(AccountImport::Quark) => "Logged-in Quark browser".to_string(),
        None => format!("From Aster ACL provider {provider_name}"),
    }
}

impl AsterCodeAgent {
    pub fn new(mut launch: LaunchConfig) -> Self {
        let listed = launch.config.list_models();
        if !listed.is_empty()
            && !launch.model_id.is_empty()
            && !listed.iter().any(|(provider, model)| {
                format!("{}/{}", provider.name, model.id) == launch.model_id
            })
        {
            let first = format!("{}/{}", listed[0].0.name, listed[0].1.id);
            launch.config.default_model = Some(first.clone());
            launch.model_id = first;
        }
        let model_id = launch.model_id.clone();
        let effort = effort_limits(
            launch
                .config
                .reasoning_effort
                .map_or("default", |effort| effort.as_str()),
        );
        let managed_memory = Arc::new(aster_core::durable_memory_vec::LazyFileMemoryStore::new(
            session_memory_dir(&launch.workspace, &launch.config),
        ));
        let (consent_tx, consent_rx) = tokio::sync::mpsc::channel(16);
        Self {
            launch,
            managed_memory,
            client: Rc::new(RefCell::new(None)),
            core_agent: Mutex::new(None),
            catalog_queries: Arc::new(tokio::sync::Semaphore::new(1)),
            sessions: Arc::new(Mutex::new(HashMap::new())),
            session_loads: InflightSessionLoads::new(),
            model_id: Mutex::new(model_id),
            effort: Mutex::new(effort),
            launch_model_override: false,
            launch_effort_override: false,
            goals: Mutex::new(HashMap::new()),
            turn_generation: Mutex::new(HashMap::new()),
            cancelled_generation: Mutex::new(HashMap::new()),
            turn_cancel: std::sync::Arc::new(tokio::sync::Notify::new()),
            manual_compactions: RefCell::new(HashMap::new()),
            config_mcp: Mutex::new(None),
            opening_session_mcp: RefCell::new(HashMap::new()),
            plugin_selection: None,
            documents: RefCell::new(None),
            consent_tx: RefCell::new(Some(consent_tx)),
            consent_rx: RefCell::new(Some(consent_rx)),
            unattended: None,
            workspace_admission: Default::default(),
            client_reads_files: std::cell::Cell::new(false),
            client_terminal_markdown: std::cell::Cell::new(false),
            computer: RefCell::new(None),
            computer_per_turn: std::cell::Cell::new(false),
            computer_local_approval: std::cell::Cell::new(false),
            client_english_ui: std::cell::Cell::new(false),
            client_model_discovery: std::cell::Cell::new(false),
            detected_models: std::sync::RwLock::new(HashMap::new()),
            client_rules: RefCell::new(None),
            client_permissions: RefCell::new(ClientPermissionRules::default()),
            first_run_config: false,
            #[cfg(test)]
            goal_planning_idle_timeout_override: None,
            #[cfg(test)]
            goal_transient_recovery_delay_override: None,
        }
    }

    #[cfg(test)]
    pub(crate) fn with_goal_planning_idle_timeout(mut self, timeout: std::time::Duration) -> Self {
        self.goal_planning_idle_timeout_override = Some(timeout);
        self
    }

    #[cfg(test)]
    pub(crate) fn with_goal_transient_recovery_delay(mut self, delay: std::time::Duration) -> Self {
        self.goal_transient_recovery_delay_override = Some(delay);
        self
    }

    /// Use the explicitly requested launch model when reopening a stored session.
    pub fn with_launch_model_override(mut self) -> Self {
        self.launch_model_override = true;
        self
    }

    /// Set the host's initial reasoning effort; later session model selections still win.
    pub fn with_default_reasoning_effort(mut self, token: &str) -> anyhow::Result<Self> {
        let effort = if token.eq_ignore_ascii_case("default") {
            None
        } else {
            Some(
                effort_limits(token)
                    .ok_or_else(|| anyhow::anyhow!("unsupported reasoning effort: {token}"))?,
            )
        };
        self.effort = Mutex::new(effort);
        self.launch_effort_override = true;
        self.launch.config.reasoning_effort = Some(aster_core::config::ReasoningEffort::parse(
            effort.map_or("default", |effort| effort.token),
        )?);
        Ok(self)
    }

    /// The pager should open the model config page for this launch.
    pub fn with_first_run_config(mut self) -> Self {
        self.first_run_config = true;
        self
    }

    /// Report the launch's workspace-layer admission to the client.
    pub fn with_workspace_admission(
        mut self,
        admission: aster_core::config::WorkspaceLayerAdmission,
    ) -> Self {
        self.workspace_admission = admission;
        self
    }

    fn workspace_admission_meta(&self) -> serde_json::Value {
        let admission = &self.workspace_admission;
        serde_json::json!({
            "workspaceMcp": {
                "pending": admission.pending_mcp().collect::<Vec<_>>(),
                "trusted": admission
                    .workspace_mcp
                    .iter()
                    .filter(|server| server.trusted)
                    .map(|server| server.name.as_str())
                    .collect::<Vec<_>>(),
                "trustCommand": "aster-acp --trust-workspace-mcp <id|all>",
            },
            "withheldBlocks": admission.withheld_blocks,
            "droppedDirs": admission.dropped_dirs,
        })
    }

    /// Run every prompt unattended. Only the `--unattended` launch calls this.
    pub fn with_unattended(mut self, unattended: crate::unattended::Unattended) -> Self {
        if self.launch.config.reasoning_effort.is_none() {
            self.effort = Mutex::new(effort_limits(unattended.reasoning_effort));
        }
        self.unattended = Some(unattended);
        self
    }

    pub fn with_plugin_selection(mut self, selection: crate::PluginSelectionHost) -> Self {
        self.plugin_selection = Some(selection);
        self
    }

    /// Enable reads through the launcher-owned Studio document host.
    pub fn with_studio_documents(self) -> Self {
        *self.documents.borrow_mut() = Some(crate::document_read::DocumentBridge::new());
        self
    }

    /// `_meta.asterStudioDocuments: true` opts this process into the document host.
    /// Any other value leaves the bridge unset. A later session on the same
    /// process keeps the bridge the first request created.
    fn admit_studio_documents(&self, meta: Option<&serde_json::Map<String, serde_json::Value>>) {
        let requested = meta
            .and_then(|meta| meta.get("asterStudioDocuments"))
            .and_then(|value| value.as_bool())
            == Some(true);
        if !requested || self.documents.borrow().is_some() {
            return;
        }
        let bridge = crate::document_read::DocumentBridge::new();
        if let Some(client) = self.client.borrow().as_ref().cloned() {
            bridge.connect(client);
        }
        *self.documents.borrow_mut() = Some(bridge);
    }

    fn document_bridge(&self) -> Option<Arc<crate::document_read::DocumentBridge>> {
        self.documents.borrow().clone()
    }

    /// Stop host RPCs when the owned ACP transport terminates.
    pub fn stop_document_bridge(&self) {
        if let Some(documents) = self.document_bridge() {
            documents.stop();
        }
        if let Some(bridge) = self.computer.borrow_mut().take() {
            bridge.stop();
        }
        self.client.borrow_mut().take();
    }

    /// Settle owned sessions and their durable results before the runtime exits.
    pub async fn close(&self) {
        self.stop_document_bridge();
        // Keep the closed agent installed so pending opens cannot recreate it.
        let agent = self.core_agent.lock().await;
        if let Some(agent) = agent.as_ref() {
            agent.close().await;
        }
    }

    fn validate_plugin_selection(
        &self,
        meta: Option<&serde_json::Map<String, serde_json::Value>>,
        servers: &[acp::McpServer],
    ) -> acp::Result<()> {
        let requested = meta.and_then(|meta| meta.get("asterPluginSelection"));
        match (&self.plugin_selection, requested) {
            (None, None) => Ok(()),
            (Some(host), Some(value)) => {
                let cursor: aster_use_reconcile::SelectionCursor =
                    serde::Deserialize::deserialize(value)
                        .map_err(|error| acp::Error::invalid_params().data(error.to_string()))?;
                if &cursor != host.cursor()
                    || !crate::plugin_tools::entries_from_meta(meta).is_empty()
                    || servers
                        .iter()
                        .filter_map(acp_mcp_to_config)
                        .any(|config| host.contains_mcp_server(&config.name))
                {
                    return Err(acp::Error::invalid_params()
                        .data("plugin selection mismatch or unbound Tool/MCP entries"));
                }
                Ok(())
            }
            _ => Err(acp::Error::invalid_params()
                .data("plugin selection requires a matching native launcher binding")),
        }
    }

    /// The in-flight prompt id for this notification's session.
    ///
    /// A try-lock miss leaves the update unstamped.
    fn prompt_id_for_session(&self, session_id: &acp::SessionId) -> Option<String> {
        let key = session_id.0.as_ref();
        self.turn_generation
            .try_lock()
            .ok()?
            .get(key)
            .and_then(|turn| turn.prompt_id.clone())
    }

    pub fn set_client(&self, conn: Rc<acp::AgentSideConnection>) {
        if let Some(documents) = self.document_bridge() {
            documents.connect(conn.clone());
        }
        if let Some(bridge) = self.computer.borrow().as_ref() {
            bridge.connect(conn.clone());
        }
        // The sampling consent consumer rides the same LocalSet this
        // connection setup runs on (the document-read worker
        // precedent). Once only; a second connection reuses it.
        if let Some(rx) = self.consent_rx.borrow_mut().take() {
            tokio::task::spawn_local(serve_sampling_consent(
                rx,
                Rc::clone(&self.client),
                Arc::clone(&self.sessions),
            ));
        }
        *self.client.borrow_mut() = Some(conn);
    }

    #[allow(clippy::too_many_arguments)]
    fn host_session_options_with_hook_roots(
        options: SessionOptions,
        slots: &mut aster_core::SystemPromptSlots,
        setup: &SessionSetup<'_>,
        config: &aster_core::CodeConfig,
        session_store_dir: &std::path::Path,
        hook_home: Option<&std::path::Path>,
        trust_path: Option<&std::path::Path>,
        embedding: Option<Arc<dyn aster_core::EmbeddingProvider>>,
    ) -> acp::Result<SessionOptions> {
        let max_tool_rounds = config.max_tool_rounds.unwrap_or(0);
        let count_guideline = if max_tool_rounds == 0 {
            "Tool calls have no count limit.".to_owned()
        } else {
            format!("Tool execution count limit: tool_rounds={max_tool_rounds}.")
        };
        let guidelines = slots.guidelines.get_or_insert_with(String::new);
        if !guidelines.is_empty() {
            guidelines.push('\n');
        }
        guidelines.push_str(&count_guideline);
        let (hook_executor, hook_count, pending_hooks) = match trust_path
            .filter(|_| !setup.host.source_review && setup.host.knowledge_compile.is_none())
        {
            Some(path) => discovered_command_hooks(&setup.workspace, hook_home, path),
            None => (None, 0, 0),
        };
        append_slot_extra(
            slots,
            &session_capability_note(
                embedding.is_some(),
                hook_count,
                pending_hooks,
                setup.mcp_servers.len(),
                "durable collections",
            ),
        );
        let contracts = config
            .verification_contracts_for_workspace(&setup.workspace)
            .map_err(|error| acp::Error::invalid_params().data(error.to_string()))?;
        let completion_policy = if !contracts.is_empty() {
            aster_core::harness_loop::CompletionPolicy::ContractEnforced
        } else {
            setup
                .host
                .completion_policy
                .unwrap_or(aster_core::harness_loop::CompletionPolicy::Advisory)
        };
        let guardrail = aster_core::permissions::InteractiveToolGuardrail::default()
            .with_workspace(&setup.workspace);
        let mut options = options
            .with_max_tool_rounds(max_tool_rounds)
            .with_read_only_synthesis_rounds(2)
            .with_prompt_slots(slots.clone())
            .with_verification_contracts(contracts)
            .with_completion_policy(completion_policy)
            .with_permission_checker(Arc::new(guardrail))
            .with_confirmation_policy(
                aster_core::hitl::ConfirmationPolicy::enabled().with_timeout(
                    u64::try_from(permission_ask::ask_deadline().as_millis()).unwrap_or(u64::MAX),
                    aster_core::hitl::TimeoutAction::Reject,
                ),
            )
            .with_sandbox_network_mode(config.sandbox_network)
            .with_sandbox_network_allow(config.sandbox_network_allow.clone())
            .with_code_intelligence();
        if let Some(policy) = &setup.host.work_policy {
            options = options.with_work_policy(policy.clone());
        }
        if let Some(profile) = &config.tool_presentation_profile {
            options = options.with_tool_presentation_profile(profile.clone());
        }
        let skill_dirs = session_skill_dirs(&setup.workspace, &config.skill_dirs);
        if !skill_dirs.is_empty() {
            options = options.with_skill_dirs(skill_dirs);
        }
        options = options.with_watch_skill_dirs(session_watched_skill_dirs(&setup.workspace));
        if let Some(executor) = hook_executor {
            options = options.with_hook_executor(executor);
        }
        options = options.with_memory(Arc::new(
            aster_core::durable_memory_vec::LazyFileMemoryStore::new(session_memory_dir(
                &setup.workspace,
                config,
            )),
        ));
        if let Some(provider) = embedding {
            options = options.with_workspace_retrieval(host_workspace_retrieval_options(provider));
        }
        Ok(options.with_file_session_store(session_store_dir))
    }

    /// Fact counts and the latest reported model input for one live session.
    async fn snapshot_session_info(
        &self,
        session_id: &str,
    ) -> acp::Result<Option<(String, String, String, u64, Option<u64>, u64)>> {
        let (session, cwd, model_id, posture) = {
            let sessions = self.sessions.lock().await;
            let Some(live) = sessions.get(session_id) else {
                return Ok(None);
            };
            let posture = live
                .permissions
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .posture
                .as_str()
                .to_string();
            (
                Arc::clone(&live.session),
                live.workspace.display().to_string(),
                live.model_id.clone(),
                posture,
            )
        };
        // The fact scheduler increments its turn only on `user.message`.
        // Tool rounds and assistant tool lines are other fact kinds, and
        // the folded transcript stores those lines with role=user.
        let session_for_count = Arc::clone(&session);
        let turns = tokio::task::spawn_blocking(move || session_for_count.user_prompt_count())
            .await
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?
            .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        let mut used = None;
        'reported: for run in session.runs().await.into_iter().rev() {
            if run.session_id != session.id() {
                continue;
            }
            for record in session.run_events(&run.id).await.into_iter().rev() {
                if let AgentEvent::ModelUsageBound { snapshot } = record.event {
                    used = Some(snapshot.reported_prompt_tokens as u64);
                    break 'reported;
                }
            }
        }
        let total = session.context_window_tokens() as u64;
        Ok(Some((cwd, model_id, posture, turns, used, total)))
    }
}

fn usage_percent(used: u64, total: u64) -> u8 {
    if total == 0 {
        return 0;
    }
    ((used as f64) / (total as f64) * 100.0)
        .round()
        .clamp(0.0, 100.0) as u8
}

enum ToolRowPaint {
    Open,
    Update,
}

/// The first announcement of an id opens one pager row. Confirmation and
/// execution both announce that id; the later one updates the same row.
fn note_tool_row(painted: &mut HashSet<String>, id: &str) -> ToolRowPaint {
    if painted.insert(id.to_string()) {
        ToolRowPaint::Open
    } else {
        ToolRowPaint::Update
    }
}

#[derive(Default)]
struct TurnState {
    observer: Option<crate::run_observation::Observer>,
    turn_failure: Option<String>,
    run_close_blocked: bool,
    prior_verification_pending: bool,
    reconciliation: Option<aster_core::harness_loop::ToolEffectUnresolved>,
    fact_store_unavailable: Option<String>,
    saw_text: bool,
    delta_text: String,
    active_turn: Option<usize>,
    turn_retry_attempt: u32,
    turn_delta_start: usize,
    turn_saw_text_start: bool,
    end_text: Option<String>,
    /// The completion-gate terminal from the run's End event, forwarded to
    /// the client as an `aster/turn/outcome` notification just before the
    /// prompt response resolves (so it precedes the terminal marker).
    end_outcome: Option<serde_json::Value>,
    stop_reason: Option<acp::StopReason>,
    achieved_goal: Option<(String, usize, i64)>,
    subagent_started_ms: HashMap<String, u64>,
    child_progress: HashMap<String, ChildProgress>,
    prompted_questions: HashSet<String>,
    /// Tool calls already given a pager row. A later start for the same id
    /// updates that row instead of opening another Run card.
    painted_tools: HashSet<String>,
    pending_tools: HashSet<String>,
    denied_tools: Vec<String>,
    /// In-flight `task` / `background` toolCallId — Studio binds board rows via toolUseId.
    open_spawn_tool_id: Option<String>,
    /// `subagent_id` → parent toolCallId for progress/finish wire fields.
    subagent_parent_tool: HashMap<String, String>,
    /// Last model invocation's usage, paired with End's response metadata for measured TPS.
    last_turn_usage: Option<aster_core::llm::TokenUsage>,
    end_usage: Option<aster_core::llm::TokenUsage>,
    model_calls: u64,
    cached_user_tokens: Option<usize>,
    verifying_active: bool,
    /// Deduplicates back-to-back identical `SessionUpdate::Plan` payloads
    /// (for example `PlanningEnd` immediately followed by `TaskUpdated` with
    /// the same `plan.steps`).
    last_emitted_plan: Option<Vec<acp::PlanEntry>>,
}

#[derive(Clone, Default)]
struct ChildProgress {
    turn_count: u32,
    tool_call_count: u32,
    tools_used: Vec<String>,
    error_count: u32,
    tokens_used: u64,
    command: Option<String>,
    disposition: Option<String>,
    exit_code: Option<i64>,
}

/// Always-on turn boundary. The skill command is an example, not a matcher.
const SESSION_OUTCOME_BOUNDARY: &str = "\
Finish the user's outcome in this turn. Inspect product internals for explanation, diagnosis, \
review, or modification. Run operations directly. Give known host commands for usage questions. \
For execution requests, perform authorized actions and report observed results. Explain competing \
requirements and ask which takes priority. Stop when the user's outcome is done.";

const HOST_PARALLEL_TASKS: usize = 8;
const HOST_CONTINUATION_TURNS: u32 = 8;

const TERMINAL_MARKDOWN_PRESENTATION: &str = "\
Client renders terminal Markdown, not browser HTML. For HTML visuals, write a \
standalone UTF-8 .html artifact at the requested path (or workspace path), \
read it back, link `[Open HTML preview](rel.html)` (opens in OS app, not inline), \
and include title + short Markdown summary. Avoid scripts/remote assets unless needed, \
don't dump raw HTML/CSS/SVG in prose unless asked, and preserve exact source/content/path.";

/// Meta key marking a `request_permission` as an agent question riding the
/// permission channel, not a permission ask; the payload carries
/// `{"allowFreeText": bool, "hasChoices": bool}`. Twin of `QUESTION_META_KEY` in
/// `vendor/aster-ui/crates/codegen/aster-workspace/src/permission/types.rs`
/// (this crate does not depend on the vendored workspace crate; keep them in sync).
const QUESTION_META_KEY: &str = "question";

#[cfg(test)]
#[path = "agent_tests.rs"]
mod tests;

#[cfg(test)]
mod reasoning_transport_tests;

#[cfg(test)]
#[path = "agent/turn_terminal_tests.rs"]
mod turn_terminal_tests;

#[cfg(test)]
#[path = "agent/attempt_tests.rs"]
mod attempt_tests;

#[cfg(test)]
#[path = "agent/structured_output_tests.rs"]
mod structured_output_tests;

#[cfg(test)]
#[path = "agent/question_cancel_tests.rs"]
mod question_cancel_tests;

#[cfg(test)]
pub(crate) use tests::test_launch;

#[cfg(test)]
mod session_catalog_tests;

#[cfg(test)]
mod goal_tests;

#[cfg(test)]
mod resume_tests;

#[cfg(test)]
mod session_setup_tests;

#[cfg(test)]
mod memory_sessions_tests;

#[cfg(test)]
mod retrieval_seam_tests;

#[cfg(test)]
mod registration_cleanup_tests;

#[cfg(test)]
mod engineering_tests;

#[cfg(test)]
#[path = "agent/prompt_boundary_tests.rs"]
mod prompt_boundary_tests;

#[cfg(test)]
mod review_tests;

#[cfg(test)]
#[path = "agent_plugin_process_tests.rs"]
mod plugin_process_tests;

#[cfg(test)]
#[path = "document_read_agent_tests.rs"]
mod document_read_agent_tests;

#[cfg(test)]
#[path = "run_observation_agent_tests.rs"]
mod run_observation_agent_tests;

#[cfg(test)]
#[path = "agent/permission_state_tests.rs"]
mod permission_state_tests;

#[cfg(test)]
#[path = "agent/client_permission_tests.rs"]
mod client_permission_tests;

#[cfg(test)]
#[path = "agent/turn_input_tests.rs"]
mod turn_input_tests;

#[cfg(test)]
#[path = "agent/lifecycle_tests.rs"]
mod lifecycle_tests;

#[cfg(test)]
mod inflight_session_load_tests {
    use super::InflightSessionLoads;

    #[tokio::test]
    async fn late_session_info_observes_publication_before_replay_finishes() {
        let loads = InflightSessionLoads::new();
        let loading = loads.begin("sess-a").expect("load owns the slot");
        loading.ready();

        tokio::time::timeout(std::time::Duration::ZERO, loads.wait("sess-a"))
            .await
            .expect("published session must be visible while the load guard remains active");
        assert!(loads.begin("sess-a").is_err());
    }

    #[test]
    fn concurrent_begin_for_same_session_fails_closed() {
        let loads = InflightSessionLoads::new();
        let first = loads.begin("sess-a").expect("first load owns the slot");
        assert!(
            loads.begin("sess-a").is_err(),
            "second concurrent load must not get an empty no-op guard"
        );
        assert!(loads.begin("sess-b").is_ok());
        drop(first);
        assert!(
            loads.begin("sess-a").is_ok(),
            "slot must free after the owner drops"
        );
    }
}
