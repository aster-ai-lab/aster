//! Built-in subtask scope-tree control tools (`scope_open`, `scope_close`, `scope_next`).
//!
//! Each tool appends an immutable fact (`scope.open`, `scope.close`, `scope.next`)
//! directly to the session's durable fact log, enforcing the SMT-verified policy
//! gate (`scope_transition_allowed`) and binding kernel-observed effects on close.

use anyhow::Result;
use aster_effect::{FileLog, LogStore, NewFact};
use async_trait::async_trait;

use crate::agent::AgentEvent;
use crate::fact_control::scope_tree::{
    compute_effect_digest, fold_scope_tree, fold_scope_tree_excluding, scope_transition_allowed,
    ScopeCloseV1, ScopeNextV1, ScopeOpenV1, MAX_SCOPE_DEPTH, MODE_DEFAULT, MODE_PLAN, OP_CLOSE,
    OP_NEXT, OP_OPEN, SCOPE_CLOSE_FACT_KIND, SCOPE_CLOSE_SCHEMA, SCOPE_NEXT_FACT_KIND,
    SCOPE_NEXT_SCHEMA, SCOPE_OPEN_FACT_KIND, SCOPE_OPEN_SCHEMA,
};
use crate::fact_control::thread_for_session;
use crate::permissions::PermissionDecision;
use crate::tools::types::{Tool, ToolCapabilities, ToolContext, ToolOutput, ToolOutputKind};

const MAX_SUMMARY_CHARS: usize = 512;
const MAX_MEMORY_CHARS: usize = 4096;
const DEFAULT_PRESSURE_WINDOW_TOKENS: u64 = 128_000;

pub struct ScopeOpenTool;
pub struct ScopeCloseTool;
pub struct ScopeNextTool;

fn scope_tool_capabilities() -> ToolCapabilities {
    ToolCapabilities {
        // Scope tools only append session scope-tree metadata facts; they do not
        // mutate workspace files or spawn processes. Plan mode still denies them
        // explicitly at the permission and tool-execution boundaries.
        read_only: true,
        idempotent: true,
        resumable: false,
        cancellation_safe: true,
        supports_pagination: false,
        max_parallelism: 1,
        output_kind: ToolOutputKind::Text,
    }
}

fn current_mode(ctx: &ToolContext) -> i64 {
    if ctx.verifier_read_only() {
        return MODE_PLAN;
    }
    if let Some(checker) = ctx.run_permission_checker.as_ref() {
        if checker.check("scope_open", &serde_json::json!({})) == PermissionDecision::Deny {
            return MODE_PLAN;
        }
    }
    MODE_DEFAULT
}

fn session_log_handle(ctx: &ToolContext) -> Result<(std::sync::Arc<FileLog>, String), String> {
    let session_id = ctx
        .session_id
        .as_deref()
        .filter(|id| !id.trim().is_empty())
        .ok_or_else(|| "scope tools require an active session".to_string())?;
    let thread = thread_for_session(session_id);
    if let Some(log) = ctx.fact_log.as_ref() {
        return Ok((std::sync::Arc::clone(log), thread));
    }
    let dir = crate::session_folder::effect_log_dir(&ctx.workspace, &thread);
    let log =
        FileLog::open(dir).map_err(|error| format!("cannot open session fact log: {error}"))?;
    Ok((std::sync::Arc::new(log), thread))
}

fn emit_scope_snapshot(ctx: &ToolContext, facts: &[aster_effect::Fact]) {
    let Some(tx) = ctx.agent_event_tx.as_ref() else {
        return;
    };
    let Some(session_id) = ctx.session_id.clone() else {
        return;
    };
    let projection = fold_scope_tree(facts);
    let snapshot = projection.snapshot(DEFAULT_PRESSURE_WINDOW_TOKENS);
    let _ = tx.send(AgentEvent::ScopeTreeUpdated {
        session_id,
        snapshot,
    });
}

fn require_non_empty_text(
    args: &serde_json::Value,
    field: &str,
    max_chars: usize,
) -> Result<String, String> {
    let raw = args
        .get(field)
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("{field} must be a non-empty string"))?;
    if raw.chars().count() > max_chars {
        return Err(format!(
            "{field} exceeds maximum length of {max_chars} characters"
        ));
    }
    Ok(raw.to_string())
}

#[async_trait]
impl Tool for ScopeOpenTool {
    fn name(&self) -> &str {
        "scope_open"
    }

    fn description(&self) -> &str {
        "Open a nested subtask scope to isolate noisy exploration or edits. Close it with scope_close or advance with scope_next so finished trial-and-error folds cleanly without disturbing the cached prompt prefix."
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "summary": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_SUMMARY_CHARS,
                    "description": "Short description of the subtask goal."
                }
            },
            "required": ["summary"]
        })
    }

    fn capabilities(&self, _args: &serde_json::Value) -> ToolCapabilities {
        scope_tool_capabilities()
    }

    async fn execute(&self, args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        let summary = match require_non_empty_text(args, "summary", MAX_SUMMARY_CHARS) {
            Ok(text) => text,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let mode = current_mode(ctx);
        if mode == MODE_PLAN {
            return Ok(ToolOutput::error(
                "scope_open is unavailable in read-only Plan mode",
            ));
        }
        let (log, thread) = match session_log_handle(ctx) {
            Ok(pair) => pair,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let facts = log
            .read(&thread)
            .map_err(|error| anyhow::anyhow!("failed reading fact log: {error}"))?;
        let projection = fold_scope_tree(&facts);
        let depth = i64::from(projection.active_depth());
        if !scope_transition_allowed(mode, depth, OP_OPEN, projection.has_unresolved_unsafe) {
            return Ok(ToolOutput::error(format!(
                "scope_open rejected: maximum scope nesting depth ({MAX_SCOPE_DEPTH}) reached"
            )));
        }
        let scope_id = projection.next_scope_id();
        let parent_id = projection.active_scope_id().unwrap_or("root").to_string();
        let new_depth = projection.active_depth().saturating_add(1);
        let open_seq = facts.last().map_or(1, |fact| fact.seq.saturating_add(1));
        let open_payload = ScopeOpenV1 {
            schema: SCOPE_OPEN_SCHEMA.to_string(),
            scope_id: scope_id.clone(),
            parent_id: parent_id.clone(),
            depth: new_depth,
            summary: summary.clone(),
            open_seq,
        };
        let payload = serde_json::to_value(&open_payload)?;
        let cause = ctx.fact_invocation.as_ref().and_then(|id| id.key().ok());
        log.append(
            &thread,
            &[NewFact {
                kind: SCOPE_OPEN_FACT_KIND.to_string(),
                key: format!("scope-open:{scope_id}"),
                payload,
            }],
            cause.as_deref(),
        )
        .map_err(|error| anyhow::anyhow!("failed appending scope.open fact: {error}"))?;

        if let Ok(updated) = log.read(&thread) {
            emit_scope_snapshot(ctx, &updated);
        }
        Ok(ToolOutput::success(format!(
            "Scope {scope_id} opened (parent={parent_id}, depth={new_depth}): {summary}"
        ))
        .with_metadata(serde_json::json!({
            "scope_id": scope_id,
            "parent_id": parent_id,
            "depth": new_depth,
        })))
    }
}

#[async_trait]
impl Tool for ScopeCloseTool {
    fn name(&self) -> &str {
        "scope_close"
    }

    fn description(&self) -> &str {
        "Close the active subtask scope and fold its intermediate turns into a compact verified summary. Automatically attaches kernel-observed file changes, effect digest, and failed receipts."
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "memory": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_MEMORY_CHARS,
                    "description": "Concise verified takeaway to retain after folding this scope."
                }
            },
            "required": ["memory"]
        })
    }

    fn capabilities(&self, _args: &serde_json::Value) -> ToolCapabilities {
        scope_tool_capabilities()
    }

    async fn execute(&self, args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        let memory = match require_non_empty_text(args, "memory", MAX_MEMORY_CHARS) {
            Ok(text) => text,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let mode = current_mode(ctx);
        if mode == MODE_PLAN {
            return Ok(ToolOutput::error(
                "scope_close is unavailable in read-only Plan mode",
            ));
        }
        let (log, thread) = match session_log_handle(ctx) {
            Ok(pair) => pair,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let facts = log
            .read(&thread)
            .map_err(|error| anyhow::anyhow!("failed reading fact log: {error}"))?;
        let self_key = ctx.fact_invocation.as_ref().and_then(|id| id.key().ok());
        let projection = fold_scope_tree_excluding(&facts, self_key.as_deref());
        let depth = i64::from(projection.active_depth());
        if depth == 0 {
            return Ok(ToolOutput::error(
                "scope_close rejected: no active subtask scope to close",
            ));
        }
        if projection.has_unresolved_unsafe {
            return Ok(ToolOutput::error(
                "scope_close refused: active scope has unresolved non-replayable tool obligations; reconcile or verify them before folding this scope",
            ));
        }
        if !scope_transition_allowed(mode, depth, OP_CLOSE, projection.has_unresolved_unsafe) {
            return Ok(ToolOutput::error(
                "scope_close refused by active scope policy",
            ));
        }
        let scope_id = projection.active_scope_id().unwrap_or_default().to_string();
        let changed_paths = projection.observed_changed_paths(&scope_id);
        let failed_receipts = projection.observed_failed_receipts(&scope_id);
        let effect_digest = compute_effect_digest(&scope_id, &changed_paths, &failed_receipts);
        let verified = failed_receipts.is_empty() && !projection.has_unresolved_unsafe;
        let node_tokens = projection.estimated_node_tokens(&scope_id);
        let close_payload = ScopeCloseV1 {
            schema: SCOPE_CLOSE_SCHEMA.to_string(),
            scope_id: scope_id.clone(),
            memory: memory.clone(),
            effect_digest: effect_digest.clone(),
            changed_paths: changed_paths.clone(),
            failed_receipts: failed_receipts.clone(),
            verified,
            node_tokens,
        };
        let payload = serde_json::to_value(&close_payload)?;
        let cause = ctx.fact_invocation.as_ref().and_then(|id| id.key().ok());
        log.append(
            &thread,
            &[NewFact {
                kind: SCOPE_CLOSE_FACT_KIND.to_string(),
                key: format!("scope-close:{scope_id}"),
                payload,
            }],
            cause.as_deref(),
        )
        .map_err(|error| anyhow::anyhow!("failed appending scope.close fact: {error}"))?;

        if let Ok(updated) = log.read(&thread) {
            emit_scope_snapshot(ctx, &updated);
        }
        Ok(ToolOutput::success(format!(
            "Scope {scope_id} closed and folded (changed_paths={}, effect_digest={}, verified={verified})",
            changed_paths.len(),
            if effect_digest.is_empty() { "none" } else { &effect_digest }
        ))
        .with_metadata(serde_json::json!({
            "scope_id": scope_id,
            "effect_digest": effect_digest,
            "changed_paths": changed_paths,
            "failed_receipts": failed_receipts,
            "verified": verified,
            "node_tokens": node_tokens,
        })))
    }
}

#[async_trait]
impl Tool for ScopeNextTool {
    fn name(&self) -> &str {
        "scope_next"
    }

    fn description(&self) -> &str {
        "Atomically close the active subtask scope (folding it with kernel facts) and open a sibling scope at the same depth."
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "memory": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_MEMORY_CHARS,
                    "description": "Concise verified takeaway for the closing scope."
                },
                "summary": {
                    "type": "string",
                    "minLength": 1,
                    "maxLength": MAX_SUMMARY_CHARS,
                    "description": "Short goal for the new sibling scope."
                }
            },
            "required": ["memory", "summary"]
        })
    }

    fn capabilities(&self, _args: &serde_json::Value) -> ToolCapabilities {
        scope_tool_capabilities()
    }

    async fn execute(&self, args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        let memory = match require_non_empty_text(args, "memory", MAX_MEMORY_CHARS) {
            Ok(text) => text,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let summary = match require_non_empty_text(args, "summary", MAX_SUMMARY_CHARS) {
            Ok(text) => text,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let mode = current_mode(ctx);
        if mode == MODE_PLAN {
            return Ok(ToolOutput::error(
                "scope_next is unavailable in read-only Plan mode",
            ));
        }
        let (log, thread) = match session_log_handle(ctx) {
            Ok(pair) => pair,
            Err(message) => return Ok(ToolOutput::error(message)),
        };
        let facts = log
            .read(&thread)
            .map_err(|error| anyhow::anyhow!("failed reading fact log: {error}"))?;
        let self_key = ctx.fact_invocation.as_ref().and_then(|id| id.key().ok());
        let projection = fold_scope_tree_excluding(&facts, self_key.as_deref());
        let depth = i64::from(projection.active_depth());
        if depth == 0 {
            return Ok(ToolOutput::error(
                "scope_next rejected: no active subtask scope to advance",
            ));
        }
        if projection.has_unresolved_unsafe {
            return Ok(ToolOutput::error(
                "scope_next refused: active scope has unresolved non-replayable tool obligations; reconcile or verify them before advancing",
            ));
        }
        if !scope_transition_allowed(mode, depth, OP_NEXT, projection.has_unresolved_unsafe) {
            return Ok(ToolOutput::error(
                "scope_next refused by active scope policy",
            ));
        }
        let active_node = projection
            .active_node()
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("active scope missing from projection"))?;
        let old_id = active_node.scope_id.clone();
        let new_id = projection.next_scope_id();
        let changed_paths = projection.observed_changed_paths(&old_id);
        let failed_receipts = projection.observed_failed_receipts(&old_id);
        let effect_digest = compute_effect_digest(&old_id, &changed_paths, &failed_receipts);
        let verified = failed_receipts.is_empty() && !projection.has_unresolved_unsafe;
        let node_tokens = projection.estimated_node_tokens(&old_id);
        let open_seq = facts.last().map_or(1, |fact| fact.seq.saturating_add(1));

        let next_payload = ScopeNextV1 {
            schema: SCOPE_NEXT_SCHEMA.to_string(),
            closed: ScopeCloseV1 {
                schema: SCOPE_CLOSE_SCHEMA.to_string(),
                scope_id: old_id.clone(),
                memory,
                effect_digest: effect_digest.clone(),
                changed_paths: changed_paths.clone(),
                failed_receipts: failed_receipts.clone(),
                verified,
                node_tokens,
            },
            opened: ScopeOpenV1 {
                schema: SCOPE_OPEN_SCHEMA.to_string(),
                scope_id: new_id.clone(),
                parent_id: active_node.parent_id.clone(),
                depth: active_node.depth,
                summary: summary.clone(),
                open_seq,
            },
        };
        let payload = serde_json::to_value(&next_payload)?;
        let cause = ctx.fact_invocation.as_ref().and_then(|id| id.key().ok());
        log.append(
            &thread,
            &[NewFact {
                kind: SCOPE_NEXT_FACT_KIND.to_string(),
                key: format!("scope-next:{old_id}->{new_id}"),
                payload,
            }],
            cause.as_deref(),
        )
        .map_err(|error| anyhow::anyhow!("failed appending scope.next fact: {error}"))?;

        if let Ok(updated) = log.read(&thread) {
            emit_scope_snapshot(ctx, &updated);
        }
        Ok(ToolOutput::success(format!(
            "Scope {old_id} closed and advanced to sibling {new_id} (parent={}, depth={}): {summary}",
            active_node.parent_id, active_node.depth
        ))
        .with_metadata(serde_json::json!({
            "closed_scope_id": old_id,
            "opened_scope_id": new_id,
            "parent_id": active_node.parent_id,
            "depth": active_node.depth,
            "effect_digest": effect_digest,
            "changed_paths": changed_paths,
            "verified": verified,
        })))
    }
}
