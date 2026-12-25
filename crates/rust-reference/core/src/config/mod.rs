//! Configuration module for Aster Code
//!
//! Provides configuration for:
//! - LLM providers and models (defaultModel in "provider/model" format, providers)
//! - Queue configuration (aster-lane integration)
//! - Search configuration (aster-search integration)
//! - Directories for dynamic skill and agent loading
//!
//! Configuration is loaded from ACL-compatible files or strings.
//! Existing `.acl` config filenames are still accepted for compatibility.
//! JSON support has been removed.

mod account_import;
mod acl_render;
mod editor;
mod execution_capabilities;
mod forced_layer;
mod goal_control;
mod loader;
#[cfg(test)]
mod loader_tests;
mod provider;
mod search;
#[cfg(test)]
mod tests;
mod verification_contract;
mod workspace_trust;

pub use account_import::AccountImport;
pub use editor::{rewrite_acl_sections, ConfigSection};
mod reasoning;
mod reasoning_effort;
pub(crate) use loader::parse_mcp_server_block;
pub(crate) use reasoning::{documented_at, documented_spec};
pub use reasoning::{documented_reasoning, ReasoningCapabilities, ReasoningMode};
pub use reasoning_effort::ReasoningEffort;
/// Built-in provider name for Cloud-admitted Inference route models.
pub const ASTER_INFERENCE_PROVIDER: &str = "aster-inference";

pub use forced_layer::{apply_forced_layers, load_forced_acl, ForcedLayerProvenance};
pub use loader::{
    host_authoritative_block, withhold_untrusted_host_authoritative_blocks, LayerAcl,
    HOST_AUTHORITATIVE_BLOCKS,
};
pub use provider::{
    ModelConfig, ModelCost, ModelLimit, ModelModalities, ProviderConfig, ProviderProtocol,
};
pub use search::{
    BrowserBackend, DocumentCacheConfig, DocumentParserConfig, HeadlessConfig, SearchCascadeTier,
    SearchConfig, SearchEngineConfig, SearchHealthConfig,
};
pub use verification_contract::WorkspaceVerificationContract;
pub use workspace_trust::{
    admit_untrusted_layers, code_state_dir, workspace_mcp_server_id, workspace_mcp_trust_path,
    WorkspaceLayerAdmission, WorkspaceMcpDeclaration, WorkspaceMcpTrust, WORKSPACE_MCP_TRUST_FILE,
};

use crate::memory::MemoryConfig;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

// ============================================================================
// Storage Configuration
// ============================================================================

/// Session storage backend type
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "lowercase")]
pub enum StorageBackend {
    /// In-memory storage (no persistence)
    Memory,
    /// File-based storage (JSON files)
    #[default]
    File,
    /// Custom external storage (Redis, PostgreSQL, etc.)
    ///
    /// Requires a `SessionStore` implementation registered on `AgentSession` options.
    /// Use `storage_url` in config to pass connection details.
    Custom,
}

// ============================================================================
// Main Configuration
// ============================================================================

/// Automatic subagent delegation controls.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default, rename_all = "camelCase")]
pub struct AutoDelegationConfig {
    /// Enable runtime-driven automatic child agent delegation.
    pub enabled: bool,
    /// Allow automatic delegation to launch multiple child agents in parallel.
    ///
    /// Manual `task` fan-out remains available when this is false.
    #[serde(alias = "auto_parallel")]
    pub auto_parallel: bool,
    /// Allow the model-visible `task` tool (including multi-item fan-out).
    ///
    /// Set this to false for cost control or debugging when child-agent tools
    /// should be absent from the session tool surface. This is not a security
    /// sandbox: the parent agent may still have other tools such as `bash`,
    /// MCP tools, or skills.
    #[serde(alias = "allow_manual_delegation")]
    pub allow_manual_delegation: bool,
    /// Minimum local confidence required to auto-delegate a child task.
    pub min_confidence: f32,
    /// Maximum number of automatic child tasks per user request.
    pub max_tasks: usize,
}

impl Default for AutoDelegationConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            auto_parallel: true,
            allow_manual_delegation: true,
            min_confidence: 0.72,
            max_tasks: 4,
        }
    }
}

/// Optional platform endpoint used by hosts for account login.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "camelCase")]
pub struct OsConfig {
    /// Base address of the configured platform instance.
    #[serde(alias = "url", alias = "baseUrl", alias = "base_url")]
    pub address: String,
}

/// Configuration for Aster Code
/// Parsed `workspace_retrieval { enabled, local_cpu {} }` block: the
/// host-facing semantic-retrieval declaration. The feature itself is
/// host-injected (`WorkspaceRetrievalOptions` needs an embedding
/// provider no ACL can construct); sessions do not silently enable it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct WorkspaceRetrievalConfig {
    pub enabled: bool,
    pub local_cpu: bool,
}

/// Parsed `notifications { run_completion, min_seconds }` block: the
/// host-facing completion-signal preference. `bell` writes a terminal
/// bell to the agent's stderr when a run completes after the minimum
/// duration; focus detection and OS-level notifications stay with the
/// terminal host (WC-NOTIFY1 boundary).
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct NotificationsConfig {
    pub run_completion: RunCompletionSignal,
    pub min_seconds: u64,
}

/// Closed set of completion signals the agent itself can emit.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RunCompletionSignal {
    /// A terminal bell (`\x07`) on stderr when a run completes after
    /// the minimum duration.
    Bell,
    /// No signal (the default posture when the block is absent).
    #[default]
    Off,
}

impl RunCompletionSignal {
    pub fn parse(value: &str) -> anyhow::Result<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "bell" => Ok(Self::Bell),
            "off" => Ok(Self::Off),
            other => anyhow::bail!(
                "notifications run_completion must be one of the closed set \
                 [bell, off]; got {other:?}"
            ),
        }
    }
}

/// Parsed `compaction { mode, deterministic_snapshot_max_bytes }` block:
/// session default compaction strategy and byte budget for deterministic
/// `PreCompact` snapshots. Explicit [`crate::SessionOptions`] and persisted
/// resumed session settings take precedence over this ACL default.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct CompactionConfig {
    /// Compaction strategy (`llm` default or `deterministic_snapshot`).
    #[serde(default)]
    pub mode: crate::compaction::CompactionModeV1,
    /// Optional byte budget for deterministic `PreCompact` snapshot bodies (`[256, 32768]`).
    #[serde(
        default,
        alias = "deterministic_snapshot_max_bytes",
        skip_serializing_if = "Option::is_none"
    )]
    pub deterministic_snapshot_max_bytes: Option<usize>,
}

impl CompactionConfig {
    /// Resolve effective compaction mode and budget across
    /// `explicit > persisted > acl > builtin_default`.
    pub fn resolve(
        acl: Option<Self>,
        persisted_mode: Option<crate::compaction::CompactionModeV1>,
        persisted_max_bytes: Option<usize>,
        explicit_mode: Option<crate::compaction::CompactionModeV1>,
        explicit_max_bytes: Option<usize>,
    ) -> std::result::Result<crate::compaction::ResolvedCompactionSettings, String> {
        crate::compaction::resolve_compaction_settings(
            explicit_mode,
            explicit_max_bytes,
            persisted_mode,
            persisted_max_bytes,
            acl.map(|config| config.mode),
            acl.and_then(|config| config.deterministic_snapshot_max_bytes),
        )
    }
}

/// Sanitize a URL for `Debug` and diagnostic messages by stripping userinfo,
/// query parameters, and fragments while keeping scheme, host, port, and path.
/// Unparseable strings fail closed as `"[REDACTED]"`.
pub(crate) fn redact_url_for_debug(raw: &str) -> String {
    match url::Url::parse(raw) {
        Ok(mut parsed) => {
            let _ = parsed.set_username("");
            let _ = parsed.set_password(None);
            parsed.set_query(None);
            parsed.set_fragment(None);
            parsed.to_string()
        }
        Err(_) => "[REDACTED]".to_string(),
    }
}

#[derive(Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct CodeConfig {
    /// Host-selected finite cross-Run bounds; absence disables automatic work.
    /// Workspace-discovered ACL cannot supply or override this policy.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub goal_control: Option<crate::goal_control::GoalContinuationPolicyV1>,
    /// Host-authoritative, workspace-scoped suite verification declarations.
    /// ACP resolves these against the actual workspace at session creation.
    /// Automatically discovered workspace ACL cannot supply them.
    #[serde(default)]
    pub verification_contracts: Vec<WorkspaceVerificationContract>,
    /// Default model in "provider/model" format (e.g., "anthropic/claude-sonnet-4-20250514")
    #[serde(default, alias = "default_model")]
    pub default_model: Option<String>,

    /// Initial effort for new sessions; explicit host launch options take precedence.
    #[serde(
        default,
        alias = "reasoning_effort",
        skip_serializing_if = "Option::is_none"
    )]
    pub reasoning_effort: Option<ReasoningEffort>,

    /// Provider configurations
    #[serde(default)]
    pub providers: Vec<ProviderConfig>,
    /// Local account logins the host opted into importing. Empty reads none.
    /// Workspace-discovered ACL cannot supply this list.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub import_accounts: Vec<AccountImport>,
    /// Parsed `workspace_retrieval` block, when declared.
    #[serde(default)]
    pub workspace_retrieval: Option<WorkspaceRetrievalConfig>,
    /// Host-selected model-facing tool presentation; absence keeps adaptive mode.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_presentation_profile: Option<crate::tools::ToolPresentationProfileV1>,
    /// Parsed `notifications` block, when declared; absent = off.
    #[serde(default)]
    pub notifications: Option<NotificationsConfig>,
    /// Parsed `compaction` block, when declared; absent keeps built-in LLM default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compaction: Option<CompactionConfig>,

    /// Session storage backend
    #[serde(default)]
    pub storage_backend: StorageBackend,

    /// Sessions directory (for file backend)
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sessions_dir: Option<PathBuf>,

    /// Memory directory for the default file-backed memory store.
    ///
    /// If unset, sessions use `<workspace>/.aster/memory` unless the host passes
    /// an explicit memory store or file memory directory.
    #[serde(default, alias = "memoryDir", skip_serializing_if = "Option::is_none")]
    pub memory_dir: Option<PathBuf>,

    /// Connection URL for custom storage backend (e.g., "redis://localhost:6379", "postgres://user:pass@localhost/aster")
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub storage_url: Option<String>,

    /// Directories to scan for skill files (*.md with tool definitions)
    #[serde(default, alias = "skill_dirs")]
    pub skill_dirs: Vec<PathBuf>,

    /// Directories to scan for agent files (*.yaml or *.md)
    #[serde(default, alias = "agent_dirs")]
    pub agent_dirs: Vec<PathBuf>,

    /// Directory containing personal instructions loaded before project files.
    ///
    /// When unset, instruction discovery checks `~/.aster/AGENTS.override.md`
    /// and then `~/.aster/AGENTS.md`, using the first non-empty regular file.
    #[serde(
        default,
        alias = "user_instructions_dir",
        alias = "globalInstructionsDir",
        alias = "global_instructions_dir",
        skip_serializing_if = "Option::is_none"
    )]
    pub user_instructions_dir: Option<PathBuf>,

    /// Maximum combined bytes loaded from personal and project instruction files.
    ///
    /// When unset, instruction discovery uses the Codex-compatible 32 KiB
    /// default. A value of zero disables all automatic instruction loading.
    #[serde(default, alias = "project_doc_max_bytes")]
    pub project_doc_max_bytes: Option<usize>,

    /// Ordered fallback filenames checked after `AGENTS.override.md` and
    /// `AGENTS.md` in every directory from the project root to the workspace.
    #[serde(default, alias = "project_doc_fallback_filenames")]
    pub project_doc_fallback_filenames: Vec<String>,

    /// Maximum tool execution rounds per turn (default: 50)
    #[serde(default, alias = "max_tool_rounds")]
    /// Zero removes the tool-count ceiling. Omitted inherits the host default.
    pub max_tool_rounds: Option<usize>,

    /// Maximum sibling branches/tools to run concurrently in bounded parallel fan-out paths.
    #[serde(default, alias = "max_parallel_tasks")]
    pub max_parallel_tasks: Option<usize>,

    /// Agent-wide priority and concurrency admission shared by all sessions.
    #[serde(default, alias = "task_scheduler")]
    pub task_scheduler: crate::task_scheduler::TaskSchedulerConfig,

    /// Global automatic child-agent delegation settings.
    #[serde(default, alias = "auto_delegation")]
    pub auto_delegation: AutoDelegationConfig,

    /// Convenience global kill switch for automatic parallel child-agent fan-out.
    ///
    /// When set, overrides `auto_delegation.auto_parallel`.
    #[serde(default, alias = "auto_parallel")]
    pub auto_parallel: Option<bool>,

    /// Thinking/reasoning budget in tokens
    #[serde(default, alias = "thinking_budget")]
    pub thinking_budget: Option<usize>,

    /// Per-model API HTTP timeout in milliseconds. Separate from tool execution
    /// timeouts so provider/network deadlines do not constrain local tools.
    #[serde(
        default,
        alias = "llm_api_timeout_ms",
        alias = "api_timeout_ms",
        alias = "model_api_timeout_ms"
    )]
    pub llm_api_timeout_ms: Option<u64>,

    /// Memory system configuration
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub memory: Option<MemoryConfig>,

    /// Queue configuration (aster-lane integration)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queue: Option<crate::queue::SessionQueueConfig>,

    /// Search configuration (aster-search integration)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub search: Option<SearchConfig>,

    /// Network posture of the default local sandbox (ACL `sandbox` block:
    /// `network = "deny" | "mediated"`, `network_allow = ["host[:port]", …]`).
    /// Deny is the fail-closed default; mediated requires a non-empty
    /// allowlist and is an explicit host opt-in.
    #[serde(default)]
    pub sandbox_network: crate::sandbox::SandboxNetworkMode,
    #[serde(default)]
    pub sandbox_network_allow: Vec<String>,

    /// Optional platform endpoint. When set, hosts may enable account login.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os: Option<OsConfig>,

    /// Built-in document context extraction configuration.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub document_parser: Option<DocumentParserConfig>,

    /// MCP server configurations
    #[serde(default, alias = "mcp_servers")]
    pub mcp_servers: Vec<crate::mcp::McpServerConfig>,
}

impl std::fmt::Debug for CodeConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CodeConfig")
            .field("goal_control", &self.goal_control)
            .field("verification_contracts", &self.verification_contracts)
            .field("default_model", &self.default_model)
            .field("reasoning_effort", &self.reasoning_effort)
            .field("providers", &self.providers)
            .field("import_accounts", &self.import_accounts)
            .field("workspace_retrieval", &self.workspace_retrieval)
            .field("tool_presentation_profile", &self.tool_presentation_profile)
            .field("notifications", &self.notifications)
            .field("compaction", &self.compaction)
            .field("storage_backend", &self.storage_backend)
            .field("sessions_dir", &self.sessions_dir)
            .field("memory_dir", &self.memory_dir)
            .field(
                "storage_url",
                &self.storage_url.as_deref().map(redact_url_for_debug),
            )
            .field("skill_dirs", &self.skill_dirs)
            .field("agent_dirs", &self.agent_dirs)
            .field("user_instructions_dir", &self.user_instructions_dir)
            .field("project_doc_max_bytes", &self.project_doc_max_bytes)
            .field(
                "project_doc_fallback_filenames",
                &self.project_doc_fallback_filenames,
            )
            .field("max_tool_rounds", &self.max_tool_rounds)
            .field("max_parallel_tasks", &self.max_parallel_tasks)
            .field("task_scheduler", &self.task_scheduler)
            .field("auto_delegation", &self.auto_delegation)
            .field("auto_parallel", &self.auto_parallel)
            .field("thinking_budget", &self.thinking_budget)
            .field("llm_api_timeout_ms", &self.llm_api_timeout_ms)
            .field("memory", &self.memory)
            .field("queue", &self.queue)
            .field("search", &self.search)
            .field("sandbox_network", &self.sandbox_network)
            .field("sandbox_network_allow", &self.sandbox_network_allow)
            .field("os", &self.os)
            .field("document_parser", &self.document_parser)
            .field("mcp_servers", &self.mcp_servers)
            .finish()
    }
}
