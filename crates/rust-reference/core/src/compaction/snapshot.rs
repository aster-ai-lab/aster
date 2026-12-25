//! Zero-LLM deterministic `PreCompact` structured state snapshot.
//!
//! Extracts strictly mechanical, typed session facts from tool calls, tool
//! results, and retained `aster://tool-output/...` URIs — never guessing names
//! or user intent from freeform prose — and renders a priority-tiered state
//! snapshot strictly bounded by [`DeterministicSnapshotBudget`].
//!
//! Standing obligations (goal, revisions, constraints, open/completed steps)
//! continue to be sealed deterministically by [`crate::compaction_carry`], and
//! the full pre-compaction transcript remains retrievable via
//! [`super::CompactionSource`].

use crate::llm::{ContentBlock, Message};
use crate::text::truncate_utf8;
use crate::workspace::escape_control_chars_for_display;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

/// Default maximum byte budget for a deterministic structured snapshot body
/// (before sealed obligations and optional `CompactionSource` notice).
pub const DEFAULT_DETERMINISTIC_SNAPSHOT_MAX_BYTES: usize = 2_048;
/// Minimum valid byte budget for a deterministic snapshot.
pub const MIN_DETERMINISTIC_SNAPSHOT_MAX_BYTES: usize = 256;
/// Maximum valid byte budget for a deterministic snapshot.
pub const MAX_DETERMINISTIC_SNAPSHOT_MAX_BYTES: usize = 32_768;

const MAX_ITEM_DISPLAY_BYTES: usize = 160;
const MAX_FOCUS_DISPLAY_BYTES: usize = 240;
const MAX_USER_REQUEST_EXCERPT_BYTES: usize = 240;
const MAX_ITEMS_PER_TIER: usize = 32;

/// Closed set of compaction strategies supported by Aster sessions.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CompactionModeV1 {
    /// Summarize older turns using the session model (default), falling back
    /// to bounded deterministic handoff when allowed on transient errors.
    #[default]
    Llm,
    /// Zero-LLM deterministic compaction: build a priority-tiered structured
    /// state snapshot directly from typed session observations with zero model
    /// calls.
    DeterministicSnapshot,
}

impl CompactionModeV1 {
    pub fn parse(value: &str) -> Result<Self, String> {
        match value {
            "llm" => Ok(Self::Llm),
            "deterministic_snapshot" => Ok(Self::DeterministicSnapshot),
            _ => Err(format!(
                "unknown compaction mode '{value}'; expected one of [llm, deterministic_snapshot]"
            )),
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Llm => "llm",
            Self::DeterministicSnapshot => "deterministic_snapshot",
        }
    }

    pub const fn is_default(&self) -> bool {
        matches!(self, Self::Llm)
    }

    /// Validate optional per-call compaction overrides fail-closed.
    ///
    /// Rejects unknown mode names, out-of-range snapshot budgets, and
    /// contradictory combinations (`mode == "llm"` paired with
    /// `snapshot_max_bytes`).
    pub fn validate_call_overrides(
        raw_mode: Option<&str>,
        raw_snapshot_max_bytes: Option<usize>,
    ) -> Result<(Option<Self>, Option<DeterministicSnapshotBudget>), String> {
        let mode = match raw_mode {
            Some(text) => Some(Self::parse(text)?),
            None => None,
        };
        let budget = match raw_snapshot_max_bytes {
            Some(bytes) => Some(DeterministicSnapshotBudget::new(bytes)?),
            None => None,
        };
        if mode == Some(Self::Llm) && budget.is_some() {
            return Err(
                "snapshotMaxBytes cannot be specified when compaction mode is \"llm\"".to_string(),
            );
        }
        Ok((mode, budget))
    }
}

/// Resolved compaction mode and byte budget across the 4-layer precedence lattice:
/// `explicit_override > persisted_session > acl_default > builtin_default`.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub struct ResolvedCompactionSettings {
    pub mode: CompactionModeV1,
    pub snapshot_budget: DeterministicSnapshotBudget,
}

/// Resolve effective compaction mode and deterministic snapshot byte budget.
///
/// Precedence (highest to lowest) applies independently per field:
/// 1. Explicit caller override (`SessionOptions` / RPC call)
/// 2. Persisted session configuration (resume)
/// 3. ACL `compaction { ... }` default (`CodeConfig.compaction`)
/// 4. Built-in default (`CompactionModeV1::Llm`, `2_048` bytes)
///
/// Fails closed if the winning byte budget is outside `[256, 32_768]`.
pub fn resolve_compaction_settings(
    explicit_mode: Option<CompactionModeV1>,
    explicit_max_bytes: Option<usize>,
    persisted_mode: Option<CompactionModeV1>,
    persisted_max_bytes: Option<usize>,
    acl_mode: Option<CompactionModeV1>,
    acl_max_bytes: Option<usize>,
) -> Result<ResolvedCompactionSettings, String> {
    let mode = explicit_mode
        .or(persisted_mode)
        .or(acl_mode)
        .unwrap_or_default();
    let snapshot_budget = match explicit_max_bytes.or(persisted_max_bytes).or(acl_max_bytes) {
        Some(bytes) => DeterministicSnapshotBudget::new(bytes)?,
        None => DeterministicSnapshotBudget::default(),
    };
    Ok(ResolvedCompactionSettings {
        mode,
        snapshot_budget,
    })
}

/// Invariant-bearing byte budget for deterministic PreCompact snapshot bodies.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Serialize, Deserialize)]
pub struct DeterministicSnapshotBudget {
    max_bytes: usize,
}

impl DeterministicSnapshotBudget {
    pub fn new(max_bytes: usize) -> Result<Self, String> {
        if !(MIN_DETERMINISTIC_SNAPSHOT_MAX_BYTES..=MAX_DETERMINISTIC_SNAPSHOT_MAX_BYTES)
            .contains(&max_bytes)
        {
            return Err(format!(
                "deterministic snapshot max_bytes must be between {MIN_DETERMINISTIC_SNAPSHOT_MAX_BYTES} and {MAX_DETERMINISTIC_SNAPSHOT_MAX_BYTES} inclusive, got {max_bytes}"
            ));
        }
        Ok(Self { max_bytes })
    }

    pub const fn max_bytes(self) -> usize {
        self.max_bytes
    }
}

impl Default for DeterministicSnapshotBudget {
    fn default() -> Self {
        Self {
            max_bytes: DEFAULT_DETERMINISTIC_SNAPSHOT_MAX_BYTES,
        }
    }
}

/// Ordered priority tiers admitted into a deterministic PreCompact snapshot.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SnapshotTier {
    Focus = 1,
    UnresolvedErrors = 2,
    ModifiedFiles = 3,
    Commands = 4,
    RetainedArtifacts = 5,
    InspectedFiles = 6,
}

impl SnapshotTier {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Focus => "focus",
            Self::UnresolvedErrors => "unresolved_errors",
            Self::ModifiedFiles => "modified_files",
            Self::Commands => "commands",
            Self::RetainedArtifacts => "retained_artifacts",
            Self::InspectedFiles => "inspected_files",
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ToolFailureRecord {
    pub tool_name: String,
    pub target_key: Option<String>,
    pub summary: String,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FileMutationRecord {
    pub path: String,
    pub operation: String,
    pub succeeded: bool,
    pub count: usize,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct CommandExecutionRecord {
    pub tool_name: String,
    pub command: String,
    pub succeeded: bool,
    pub count: usize,
}

/// Mechanical, typed observations extracted from a session transcript.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct DeterministicSessionEvents {
    pub user_requests: Vec<String>,
    pub unresolved_errors: Vec<ToolFailureRecord>,
    pub mutated_files: Vec<FileMutationRecord>,
    pub commands: Vec<CommandExecutionRecord>,
    pub artifacts: Vec<String>,
    pub read_files: Vec<String>,
    pub total_tool_calls: usize,
    pub resolved_error_count: usize,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct DeterministicSnapshotReport {
    pub bytes_used: usize,
    pub max_bytes: usize,
    pub tiers_included: Vec<SnapshotTier>,
    pub tiers_truncated: Vec<SnapshotTier>,
    pub omitted_items: usize,
    pub unresolved_errors: usize,
    pub resolved_errors: usize,
    pub mutated_files: usize,
    pub commands_recorded: usize,
    pub artifacts_recorded: usize,
    pub inspected_files: usize,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct DeterministicSnapshot {
    pub body: String,
    pub report: DeterministicSnapshotReport,
}

#[derive(Clone, Debug)]
struct PendingToolCall {
    tool_name: String,
    target_key: Option<String>,
}

/// Extract typed, mechanical observations from native conversation messages.
pub fn extract_session_events_from_messages(messages: &[Message]) -> DeterministicSessionEvents {
    let mut events = DeterministicSessionEvents::default();
    let mut first_user_request: Option<String> = None;
    let mut latest_user_request: Option<String> = None;
    let mut pending_calls: HashMap<String, PendingToolCall> = HashMap::new();
    let mut unresolved_by_key: HashMap<(String, Option<String>), usize> = HashMap::new();
    let mut unresolved_order: Vec<Option<ToolFailureRecord>> = Vec::new();
    let mut mutations_by_path: HashMap<String, usize> = HashMap::new();
    let mut commands_by_key: HashMap<(String, String), usize> = HashMap::new();
    let mut seen_artifacts: HashSet<String> = HashSet::new();
    let mut seen_reads: HashSet<String> = HashSet::new();

    for message in messages {
        if message.role == "user"
            && !message
                .content
                .iter()
                .any(|block| matches!(block, ContentBlock::ToolResult { .. }))
        {
            let mut user_text = String::new();
            for block in &message.content {
                if let ContentBlock::Text { text } = block {
                    if !text.trim().is_empty() {
                        if !user_text.is_empty() {
                            user_text.push(' ');
                        }
                        user_text.push_str(text);
                    }
                }
            }
            record_user_request(
                &mut first_user_request,
                &mut latest_user_request,
                &user_text,
            );
        }
        for block in &message.content {
            match block {
                ContentBlock::ToolUse { id, name, input } => {
                    events.total_tool_calls = events.total_tool_calls.saturating_add(1);
                    let target_key = extract_typed_target_key(name, input);
                    pending_calls.insert(
                        id.clone(),
                        PendingToolCall {
                            tool_name: name.clone(),
                            target_key: target_key.clone(),
                        },
                    );
                    if name == "read" {
                        if let Some(path) = target_key {
                            if !crate::tools::artifact_view::is_tool_output_uri(&path)
                                && seen_reads.insert(path.clone())
                                && events.read_files.len() < MAX_ITEMS_PER_TIER
                            {
                                events.read_files.push(path);
                            }
                        }
                    }
                }
                ContentBlock::ToolResult {
                    tool_use_id,
                    content,
                    is_error,
                    ..
                } => {
                    let result_text = content.as_text();
                    let failed = is_error.unwrap_or(false);
                    for uri in extract_valid_artifact_uris(&result_text) {
                        if seen_artifacts.insert(uri.clone())
                            && events.artifacts.len() < MAX_ITEMS_PER_TIER
                        {
                            events.artifacts.push(uri);
                        }
                    }

                    let pending = pending_calls.get(tool_use_id).cloned();
                    let (tool_name, target_key) = match pending {
                        Some(call) => (call.tool_name, call.target_key),
                        None => ("tool".to_string(), None),
                    };

                    // Mechanical error resolution state machine:
                    // same (tool_name, target_key) succeeding clears prior error.
                    let err_key = (tool_name.clone(), target_key.clone());
                    if failed {
                        let summary = concise_error_summary(&result_text);
                        let record = ToolFailureRecord {
                            tool_name: tool_name.clone(),
                            target_key: target_key.clone(),
                            summary,
                        };
                        if let Some(&slot) = unresolved_by_key.get(&err_key) {
                            if let Some(entry) = unresolved_order.get_mut(slot) {
                                *entry = Some(record);
                            }
                        } else {
                            let slot = unresolved_order.len();
                            unresolved_order.push(Some(record));
                            unresolved_by_key.insert(err_key, slot);
                        }
                    } else if let Some(slot) = unresolved_by_key.remove(&err_key) {
                        if let Some(entry) = unresolved_order.get_mut(slot) {
                            if entry.take().is_some() {
                                events.resolved_error_count =
                                    events.resolved_error_count.saturating_add(1);
                            }
                        }
                    }

                    record_tool_effect(
                        &mut events,
                        &mut mutations_by_path,
                        &mut commands_by_key,
                        &tool_name,
                        target_key.as_deref(),
                        !failed,
                    );
                }
                ContentBlock::Text { text } => {
                    for uri in extract_valid_artifact_uris(text) {
                        if seen_artifacts.insert(uri.clone())
                            && events.artifacts.len() < MAX_ITEMS_PER_TIER
                        {
                            events.artifacts.push(uri);
                        }
                    }
                }
                ContentBlock::Image { .. } | ContentBlock::GeminiState { .. } => {}
            }
        }
    }

    events.user_requests = finalize_user_requests(first_user_request, latest_user_request);
    events.unresolved_errors = unresolved_order
        .into_iter()
        .flatten()
        .take(MAX_ITEMS_PER_TIER)
        .collect();
    events
}

/// Extract mechanical observations from folded fact-log lines (`<role>\n<body>`).
pub(crate) fn extract_session_events_from_folded(lines: &[String]) -> DeterministicSessionEvents {
    let mut events = DeterministicSessionEvents::default();
    let mut first_user_request: Option<String> = None;
    let mut latest_user_request: Option<String> = None;
    let mut seen_artifacts: HashSet<String> = HashSet::new();
    let mut seen_errors: HashSet<String> = HashSet::new();

    for line in lines {
        for uri in extract_valid_artifact_uris(line) {
            if seen_artifacts.insert(uri.clone()) && events.artifacts.len() < MAX_ITEMS_PER_TIER {
                events.artifacts.push(uri);
            }
        }
        let Some((role, body)) = line.split_once('\n') else {
            continue;
        };
        if role == "user" {
            record_user_request(&mut first_user_request, &mut latest_user_request, body);
        } else if role == "tool-error" {
            let summary = concise_error_summary(body);
            if !summary.is_empty()
                && seen_errors.insert(summary.clone())
                && events.unresolved_errors.len() < MAX_ITEMS_PER_TIER
            {
                events.unresolved_errors.push(ToolFailureRecord {
                    tool_name: "tool".to_string(),
                    target_key: None,
                    summary,
                });
            }
        } else if role == "tool" {
            events.total_tool_calls = events.total_tool_calls.saturating_add(1);
        }
    }
    events.user_requests = finalize_user_requests(first_user_request, latest_user_request);
    events
}

fn record_tool_effect(
    events: &mut DeterministicSessionEvents,
    mutations_by_path: &mut HashMap<String, usize>,
    commands_by_key: &mut HashMap<(String, String), usize>,
    tool_name: &str,
    target_key: Option<&str>,
    succeeded: bool,
) {
    match tool_name {
        "write" | "edit" | "patch" => {
            if let Some(path) = target_key.filter(|p| !p.is_empty()) {
                if let Some(&idx) = mutations_by_path.get(path) {
                    if let Some(existing) = events.mutated_files.get_mut(idx) {
                        existing.operation = tool_name.to_string();
                        existing.succeeded = succeeded;
                        existing.count = existing.count.saturating_add(1);
                    }
                } else if events.mutated_files.len() < MAX_ITEMS_PER_TIER {
                    let idx = events.mutated_files.len();
                    mutations_by_path.insert(path.to_string(), idx);
                    events.mutated_files.push(FileMutationRecord {
                        path: path.to_string(),
                        operation: tool_name.to_string(),
                        succeeded,
                        count: 1,
                    });
                }
            }
        }
        "bash" | "git" => {
            if let Some(command) = target_key.filter(|c| !c.is_empty()) {
                let key = (tool_name.to_string(), command.to_string());
                if let Some(&idx) = commands_by_key.get(&key) {
                    if let Some(existing) = events.commands.get_mut(idx) {
                        existing.succeeded = succeeded;
                        existing.count = existing.count.saturating_add(1);
                    }
                } else if events.commands.len() < MAX_ITEMS_PER_TIER {
                    let idx = events.commands.len();
                    commands_by_key.insert(key, idx);
                    events.commands.push(CommandExecutionRecord {
                        tool_name: tool_name.to_string(),
                        command: command.to_string(),
                        succeeded,
                        count: 1,
                    });
                }
            }
        }
        _ => {}
    }
}

fn extract_typed_target_key(tool_name: &str, input: &serde_json::Value) -> Option<String> {
    let raw = match tool_name {
        "write" | "edit" | "patch" | "read" => input
            .get("file_path")
            .or_else(|| input.get("path"))
            .and_then(serde_json::Value::as_str),
        "bash" => input.get("command").and_then(serde_json::Value::as_str),
        "git" => input
            .get("command")
            .or_else(|| input.get("subcommand"))
            .or_else(|| input.get("operation"))
            .and_then(serde_json::Value::as_str),
        "web_fetch" => input.get("url").and_then(serde_json::Value::as_str),
        _ => None,
    }?;
    let single_line = raw.lines().next().unwrap_or(raw).trim();
    if single_line.is_empty() {
        return None;
    }
    let escaped = escape_control_chars_for_display(single_line);
    Some(truncate_utf8(&escaped, MAX_ITEM_DISPLAY_BYTES).to_string())
}

fn record_user_request(first: &mut Option<String>, latest: &mut Option<String>, raw: &str) {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.starts_with(crate::prompts::CONTEXT_SUMMARY_PREFIX.trim())
        || trimmed.starts_with("Tool result:")
        || trimmed.starts_with("Tool error:")
    {
        return;
    }
    let collapsed = trimmed.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return;
    }
    let escaped = escape_control_chars_for_display(&collapsed);
    let excerpt = truncate_utf8(&escaped, MAX_USER_REQUEST_EXCERPT_BYTES).to_string();
    if first.is_none() {
        *first = Some(excerpt.clone());
    }
    *latest = Some(excerpt);
}

fn finalize_user_requests(first: Option<String>, latest: Option<String>) -> Vec<String> {
    match (first, latest) {
        (Some(f), Some(l)) if f != l => vec![f, l],
        (Some(f), _) => vec![f],
        (None, Some(l)) => vec![l],
        (None, None) => Vec::new(),
    }
}

fn is_aster_tool_envelope_line(line: &str) -> bool {
    line.starts_with("Tool exit code:")
        || (line.starts_with("Captured stdout (") && line.ends_with("):"))
        || (line.starts_with("Captured stderr (") && line.ends_with("):"))
        || line.contains(crate::tools::artifact_view::TOOL_OUTPUT_URI_PREFIX)
}

fn concise_error_summary(text: &str) -> String {
    let lines: Vec<&str> = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    if lines.is_empty() {
        return "(no error output)".to_string();
    }
    let exit_prefix = lines
        .iter()
        .find_map(|line| line.strip_prefix("Tool exit code:"))
        .map(|code| format!("(exit {}) ", code.trim()))
        .unwrap_or_default();
    let payload: Vec<&str> = lines
        .iter()
        .copied()
        .filter(|line| !is_aster_tool_envelope_line(line))
        .collect();
    let effective = if payload.is_empty() { &lines } else { &payload };
    let first = effective[0];
    let last = *effective.last().unwrap_or(&first);
    let prefix = if payload.is_empty() {
        String::new()
    } else {
        exit_prefix
    };
    let first_escaped = escape_control_chars_for_display(first);
    let avail = MAX_ITEM_DISPLAY_BYTES.saturating_sub(prefix.len());
    if first == last {
        return format!("{prefix}{}", truncate_utf8(&first_escaped, avail));
    }
    let last_escaped = escape_control_chars_for_display(last);
    let head_budget = avail.saturating_sub(5) / 2;
    let tail_budget = avail.saturating_sub(5).saturating_sub(head_budget);
    let head = truncate_utf8(&first_escaped, head_budget);
    let tail = truncate_utf8(&last_escaped, tail_budget);
    format!("{prefix}{head} ... {tail}")
}

/// Extract exact, validated `aster://tool-output/<tool>/<64-hex-sha256>` URIs
/// already stamped in tool outputs.
pub(crate) fn extract_valid_artifact_uris(text: &str) -> Vec<String> {
    let prefix = crate::tools::artifact_view::TOOL_OUTPUT_URI_PREFIX;
    let mut uris = Vec::new();
    let mut cursor = 0usize;
    while let Some(rel) = text[cursor..].find(prefix) {
        let start = cursor + rel;
        let candidate = text[start..]
            .split(|ch: char| {
                ch.is_whitespace() || matches!(ch, ']' | ')' | '>' | '"' | '\'' | '`' | ',' | ';')
            })
            .next()
            .unwrap_or("");
        if matches!(
            crate::tools::artifact_view::parse_artifact_target(candidate),
            Ok(crate::tools::artifact_view::ArtifactTarget::Single { .. })
        ) {
            uris.push(candidate.to_string());
        }
        cursor = start + prefix.len();
    }
    uris
}

/// Render a priority-tiered, strictly byte-bounded structured snapshot body.
///
/// Monotonic tier admission invariant:
/// Tiers are admitted strictly in order `Focus -> UnresolvedErrors ->
/// ModifiedFiles -> Commands -> RetainedArtifacts -> InspectedFiles`. Once a
/// higher-priority tier exhausts the byte budget and omits an item, no
/// lower-priority tier is admitted. Total `body.len()` is always `<= max_bytes`.
pub fn render_deterministic_snapshot(
    events: &DeterministicSessionEvents,
    focus: Option<&str>,
    budget: DeterministicSnapshotBudget,
) -> DeterministicSnapshot {
    render_deterministic_snapshot_with_limit(events, focus, budget.max_bytes())
}

pub(crate) fn render_deterministic_snapshot_with_limit(
    events: &DeterministicSessionEvents,
    focus: Option<&str>,
    max_bytes: usize,
) -> DeterministicSnapshot {
    let mut body = String::new();
    let mut tiers_included = Vec::new();
    let mut tiers_truncated = Vec::new();
    let mut omitted_items = 0usize;
    let mut budget_exhausted = false;

    let mut admit_tier = |tier: SnapshotTier, heading: &str, items: Vec<String>| {
        if items.is_empty() {
            return;
        }
        if budget_exhausted {
            tiers_truncated.push(tier);
            omitted_items = omitted_items.saturating_add(items.len());
            return;
        }
        let prefix = if body.is_empty() {
            format!("{heading}\n")
        } else {
            format!("\n\n{heading}\n")
        };
        if body.len().saturating_add(prefix.len()) >= max_bytes {
            budget_exhausted = true;
            tiers_truncated.push(tier);
            omitted_items = omitted_items.saturating_add(items.len());
            return;
        }

        let mut admitted_in_tier = 0usize;
        let mut section = String::new();
        for (idx, item) in items.iter().enumerate() {
            let line = if idx == 0 {
                format!("- {item}")
            } else {
                format!("\n- {item}")
            };
            let projected = body
                .len()
                .saturating_add(prefix.len())
                .saturating_add(section.len())
                .saturating_add(line.len());
            if projected <= max_bytes {
                section.push_str(&line);
                admitted_in_tier += 1;
            } else {
                if admitted_in_tier == 0 {
                    // Try to fit a bounded single-item prefix if at least 24 bytes remain.
                    let remaining = max_bytes
                        .saturating_sub(body.len())
                        .saturating_sub(prefix.len());
                    if remaining >= 24 {
                        let clipped = truncate_utf8(&line, remaining.saturating_sub(3));
                        if !clipped.is_empty() {
                            section.push_str(clipped);
                            section.push_str("...");
                            admitted_in_tier = 1;
                        }
                    }
                }
                budget_exhausted = true;
                tiers_truncated.push(tier);
                omitted_items = omitted_items.saturating_add(items.len() - admitted_in_tier);
                break;
            }
        }

        if admitted_in_tier > 0 {
            body.push_str(&prefix);
            body.push_str(&section);
            tiers_included.push(tier);
        }
    };

    // Tier 1: Host focus & bounded mechanical user-request excerpts (first + latest)
    let mut focus_items = Vec::new();
    if let Some(focus) = focus.map(str::trim).filter(|text| !text.is_empty()) {
        let escaped = escape_control_chars_for_display(focus);
        focus_items.push(truncate_utf8(&escaped, MAX_FOCUS_DISPLAY_BYTES).to_string());
    }
    match events.user_requests.as_slice() {
        [single] => focus_items.push(format!("[user request] {single}")),
        [initial, latest, ..] => {
            focus_items.push(format!("[initial user request] {initial}"));
            focus_items.push(format!("[latest user request] {latest}"));
        }
        [] => {}
    }
    admit_tier(SnapshotTier::Focus, "## Focus", focus_items);

    // Tier 2: Unresolved tool errors
    let error_items: Vec<String> = events
        .unresolved_errors
        .iter()
        .map(|err| match &err.target_key {
            Some(target) => format!("[{}] `{target}`: {}", err.tool_name, err.summary),
            None => format!("[{}] {}", err.tool_name, err.summary),
        })
        .collect();
    admit_tier(
        SnapshotTier::UnresolvedErrors,
        "## Unresolved errors",
        error_items,
    );

    // Tier 3: Modified files
    let file_items: Vec<String> = events
        .mutated_files
        .iter()
        .map(|file| {
            let status = if file.succeeded { "ok" } else { "failed" };
            if file.count > 1 {
                format!(
                    "`{}` ({}, {}, {}x)",
                    file.path, file.operation, status, file.count
                )
            } else {
                format!("`{}` ({}, {})", file.path, file.operation, status)
            }
        })
        .collect();
    admit_tier(SnapshotTier::ModifiedFiles, "## Modified files", file_items);

    // Tier 4: Executed commands & git operations
    let cmd_items: Vec<String> = events
        .commands
        .iter()
        .map(|cmd| {
            let status = if cmd.succeeded { "ok" } else { "failed" };
            if cmd.count > 1 {
                format!(
                    "[{}] `{}` ({}, {}x)",
                    cmd.tool_name, cmd.command, status, cmd.count
                )
            } else {
                format!("[{}] `{}` ({})", cmd.tool_name, cmd.command, status)
            }
        })
        .collect();
    admit_tier(SnapshotTier::Commands, "## Commands", cmd_items);

    // Tier 5: Retained tool-output artifacts
    let artifact_items: Vec<String> = events.artifacts.clone();
    admit_tier(
        SnapshotTier::RetainedArtifacts,
        "## Retained artifacts",
        artifact_items,
    );

    // Tier 6: Inspected files
    let read_items: Vec<String> = events
        .read_files
        .iter()
        .map(|path| format!("`{path}`"))
        .collect();
    admit_tier(
        SnapshotTier::InspectedFiles,
        "## Inspected files",
        read_items,
    );

    if body.len() > max_bytes {
        body = truncate_utf8(&body, max_bytes).to_string();
    }

    let report = DeterministicSnapshotReport {
        bytes_used: body.len(),
        max_bytes,
        tiers_included,
        tiers_truncated,
        omitted_items,
        unresolved_errors: events.unresolved_errors.len(),
        resolved_errors: events.resolved_error_count,
        mutated_files: events.mutated_files.len(),
        commands_recorded: events.commands.len(),
        artifacts_recorded: events.artifacts.len(),
        inspected_files: events.read_files.len(),
    };
    DeterministicSnapshot { body, report }
}

#[cfg(test)]
#[path = "snapshot_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "snapshot_formal_verification.rs"]
mod formal_verification;
