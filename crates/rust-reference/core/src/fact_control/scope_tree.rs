//! Fact-log-driven subtask scope tree, LIFO KV-cache-safe context compiler,
//! node context pressure, and compaction lineage barrier.
//!
//! Pure fold predicates mirror the SMT-verified functions in
//! `k/packages/aster_core/policy.k` (`scope_transition_allowed`,
//! `scope_prefix_safe`, `scope_pressure_tier`).

use std::collections::{BTreeMap, BTreeSet};

use aster_effect::{Fact, ModelDecision, ToolExecutionOutcome};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::llm::{ContentBlock, Message, ToolResultContent, ToolResultContentField};

pub const SCOPE_OPEN_FACT_KIND: &str = "scope.open";
pub const SCOPE_CLOSE_FACT_KIND: &str = "scope.close";
pub const SCOPE_NEXT_FACT_KIND: &str = "scope.next";

pub const SCOPE_OPEN_SCHEMA: &str = "aster.code.scope-open.v1";
pub const SCOPE_CLOSE_SCHEMA: &str = "aster.code.scope-close.v1";
pub const SCOPE_NEXT_SCHEMA: &str = "aster.code.scope-next.v1";
pub const COMPACT_BARRIER_SCHEMA: &str = "aster.code.compact-barrier.v1";
pub const SCOPE_EFFECT_DIGEST_DOMAIN: &str = "aster.code.scope-effect.v1";

pub const MAX_SCOPE_DEPTH: u32 = 8;

/// Permission posture numeric encoding shared with `k/packages/aster_core/policy.k`.
pub const MODE_DEFAULT: i64 = 0;
pub const MODE_PLAN: i64 = 1;
pub const MODE_AUTO: i64 = 2;
pub const MODE_YOLO: i64 = 3;

/// Scope operation numeric encoding shared with `k/packages/aster_core/policy.k`.
pub const OP_OPEN: i64 = 0;
pub const OP_CLOSE: i64 = 1;
pub const OP_NEXT: i64 = 2;

/// Pure transition gate matching SMT-verified `policy::scope_transition_allowed`.
#[must_use]
pub fn scope_transition_allowed(
    mode: i64,
    depth: i64,
    op: i64,
    has_unresolved_unsafe: bool,
) -> bool {
    if !(0..=3).contains(&mode) || mode == MODE_PLAN {
        return false;
    }
    if !(0..=i64::from(MAX_SCOPE_DEPTH)).contains(&depth) {
        return false;
    }
    match op {
        OP_OPEN => depth < i64::from(MAX_SCOPE_DEPTH),
        OP_CLOSE | OP_NEXT => depth > 0 && !has_unresolved_unsafe,
        _ => false,
    }
}

/// Pure LIFO prefix-safety invariant matching SMT-verified `policy::scope_prefix_safe`.
#[must_use]
pub fn scope_prefix_safe(active_edge: i64, mutated_offset: i64) -> bool {
    active_edge >= 0 && mutated_offset >= active_edge
}

/// Pure node pressure tier matching SMT-verified `policy::scope_pressure_tier`.
///
/// Returns `0` (<25%), `1` (25%..50%), or `2` (>=50%).
#[must_use]
pub fn scope_pressure_tier(node_tokens: i64, window_tokens: i64) -> i64 {
    if node_tokens <= 0
        || window_tokens <= 0
        || node_tokens > 1_000_000_000
        || window_tokens > 1_000_000_000
    {
        return 0;
    }
    if node_tokens * 2 >= window_tokens {
        2
    } else if node_tokens * 4 >= window_tokens {
        1
    } else {
        0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScopePressureTier {
    Normal,
    Advisory,
    High,
}

impl ScopePressureTier {
    #[must_use]
    pub fn from_level(level: i64) -> Self {
        match level {
            1 => Self::Advisory,
            2 => Self::High,
            _ => Self::Normal,
        }
    }

    #[must_use]
    pub fn as_i64(self) -> i64 {
        match self {
            Self::Normal => 0,
            Self::Advisory => 1,
            Self::High => 2,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeOpenV1 {
    pub schema: String,
    pub scope_id: String,
    pub parent_id: String,
    pub depth: u32,
    pub summary: String,
    pub open_seq: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeCloseV1 {
    pub schema: String,
    pub scope_id: String,
    pub memory: String,
    #[serde(default)]
    pub effect_digest: String,
    #[serde(default)]
    pub changed_paths: Vec<String>,
    #[serde(default)]
    pub failed_receipts: Vec<String>,
    #[serde(default)]
    pub verified: bool,
    #[serde(default)]
    pub node_tokens: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeNextV1 {
    pub schema: String,
    pub closed: ScopeCloseV1,
    pub opened: ScopeOpenV1,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CompactBarrierV1 {
    pub schema: String,
    pub active_stack: Vec<ScopeOpenV1>,
    #[serde(default)]
    pub unverified_digests: Vec<String>,
    pub cut_seq: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScopeNodeStatus {
    Open,
    Closed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeNode {
    pub scope_id: String,
    pub parent_id: String,
    pub depth: u32,
    pub summary: String,
    pub status: ScopeNodeStatus,
    pub open_seq: u64,
    pub close_seq: Option<u64>,
    pub memory: Option<String>,
    pub effect_digest: String,
    pub changed_paths: Vec<String>,
    pub failed_receipts: Vec<String>,
    pub verified: bool,
    pub node_tokens: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NodeContextCost {
    pub scope_id: String,
    pub node_tokens: u64,
    pub window_tokens: u64,
    pub percent: u64,
    pub tier: ScopePressureTier,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeTreeSnapshotNode {
    pub scope_id: String,
    pub parent_id: String,
    pub depth: u32,
    pub summary: String,
    pub status: ScopeNodeStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub memory: Option<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub effect_digest: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub changed_paths: Vec<String>,
    pub verified: bool,
    pub node_tokens: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeTreeSnapshot {
    pub schema: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_scope_id: Option<String>,
    pub active_depth: u32,
    pub nodes: Vec<ScopeTreeSnapshotNode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pressure: Option<NodeContextCost>,
}

/// Deterministic projection reconstructed purely from durable session facts.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ScopeTreeProjection {
    pub nodes: Vec<ScopeNode>,
    pub active_stack: Vec<String>,
    pub next_ordinal: u64,
    pub has_unresolved_unsafe: bool,
    pub unverified_digests: Vec<String>,
    pub last_barrier_cut_seq: Option<u64>,
    node_index: BTreeMap<String, usize>,
    observed_changes: BTreeMap<String, BTreeSet<String>>,
    observed_failures: BTreeMap<String, BTreeSet<String>>,
    observed_bytes: BTreeMap<String, u64>,
}

impl ScopeTreeProjection {
    #[must_use]
    pub fn has_scopes(&self) -> bool {
        !self.nodes.is_empty()
    }

    #[must_use]
    pub fn active_depth(&self) -> u32 {
        u32::try_from(self.active_stack.len()).unwrap_or(u32::MAX)
    }

    #[must_use]
    pub fn active_scope_id(&self) -> Option<&str> {
        self.active_stack.last().map(String::as_str)
    }

    #[must_use]
    pub fn active_node(&self) -> Option<&ScopeNode> {
        let id = self.active_scope_id()?;
        self.node(id)
    }

    #[must_use]
    pub fn node(&self, scope_id: &str) -> Option<&ScopeNode> {
        self.node_index
            .get(scope_id)
            .and_then(|&idx| self.nodes.get(idx))
    }

    #[must_use]
    pub fn next_scope_id(&self) -> String {
        format!("s_{}", self.next_ordinal.max(1))
    }

    #[must_use]
    pub fn observed_changed_paths(&self, scope_id: &str) -> Vec<String> {
        self.observed_changes
            .get(scope_id)
            .map(|set| set.iter().cloned().collect())
            .unwrap_or_default()
    }

    #[must_use]
    pub fn observed_failed_receipts(&self, scope_id: &str) -> Vec<String> {
        self.observed_failures
            .get(scope_id)
            .map(|set| set.iter().cloned().collect())
            .unwrap_or_default()
    }

    #[must_use]
    pub fn estimated_node_tokens(&self, scope_id: &str) -> u64 {
        let bytes = self.observed_bytes.get(scope_id).copied().unwrap_or(0);
        bytes.div_ceil(4)
    }

    #[must_use]
    pub fn active_pressure(&self, window_tokens: u64) -> Option<NodeContextCost> {
        let scope_id = self.active_scope_id()?.to_string();
        let node_tokens = self
            .node(&scope_id)
            .map(|node| node.node_tokens)
            .unwrap_or(0)
            .max(self.estimated_node_tokens(&scope_id));
        let tier_i64 = scope_pressure_tier(
            i64::try_from(node_tokens).unwrap_or(1_000_000_000),
            i64::try_from(window_tokens).unwrap_or(1_000_000_000),
        );
        let percent = node_tokens
            .saturating_mul(100)
            .checked_div(window_tokens)
            .unwrap_or(0);
        Some(NodeContextCost {
            scope_id,
            node_tokens,
            window_tokens,
            percent,
            tier: ScopePressureTier::from_level(tier_i64),
        })
    }

    #[must_use]
    pub fn snapshot(&self, window_tokens: u64) -> ScopeTreeSnapshot {
        let nodes = self
            .nodes
            .iter()
            .map(|node| {
                let live_tokens = if node.status == ScopeNodeStatus::Open {
                    node.node_tokens
                        .max(self.estimated_node_tokens(&node.scope_id))
                } else {
                    node.node_tokens
                };
                let changed_paths = if node.status == ScopeNodeStatus::Open {
                    self.observed_changed_paths(&node.scope_id)
                } else {
                    node.changed_paths.clone()
                };
                ScopeTreeSnapshotNode {
                    scope_id: node.scope_id.clone(),
                    parent_id: node.parent_id.clone(),
                    depth: node.depth,
                    summary: node.summary.clone(),
                    status: node.status,
                    memory: node.memory.clone(),
                    effect_digest: node.effect_digest.clone(),
                    changed_paths,
                    verified: node.verified,
                    node_tokens: live_tokens,
                }
            })
            .collect();
        ScopeTreeSnapshot {
            schema: "aster.code.scope-tree-snapshot.v1".to_string(),
            active_scope_id: self.active_scope_id().map(str::to_string),
            active_depth: self.active_depth(),
            nodes,
            pressure: self.active_pressure(window_tokens),
        }
    }

    fn apply_open(&mut self, open: &ScopeOpenV1, fact_seq: u64) {
        if let Some(ordinal) = parse_scope_ordinal(&open.scope_id) {
            self.next_ordinal = self.next_ordinal.max(ordinal.saturating_add(1));
        } else {
            self.next_ordinal = self.next_ordinal.max(1).saturating_add(1);
        }
        let effective_open_seq = if open.open_seq > 0 {
            open.open_seq
        } else {
            fact_seq
        };
        if let Some(&idx) = self.node_index.get(&open.scope_id) {
            if let Some(existing) = self.nodes.get_mut(idx) {
                existing.status = ScopeNodeStatus::Open;
            }
        } else {
            let idx = self.nodes.len();
            self.nodes.push(ScopeNode {
                scope_id: open.scope_id.clone(),
                parent_id: open.parent_id.clone(),
                depth: open.depth,
                summary: open.summary.clone(),
                status: ScopeNodeStatus::Open,
                open_seq: effective_open_seq,
                close_seq: None,
                memory: None,
                effect_digest: String::new(),
                changed_paths: Vec::new(),
                failed_receipts: Vec::new(),
                verified: false,
                node_tokens: 0,
            });
            self.node_index.insert(open.scope_id.clone(), idx);
        }
        if !self.active_stack.iter().any(|id| id == &open.scope_id) {
            self.active_stack.push(open.scope_id.clone());
        }
    }

    fn apply_close(&mut self, close: &ScopeCloseV1, fact_seq: u64) {
        if let Some(&idx) = self.node_index.get(&close.scope_id) {
            if let Some(node) = self.nodes.get_mut(idx) {
                node.status = ScopeNodeStatus::Closed;
                node.close_seq = Some(fact_seq);
                node.memory = Some(close.memory.clone());
                node.effect_digest = close.effect_digest.clone();
                node.changed_paths = close.changed_paths.clone();
                node.failed_receipts = close.failed_receipts.clone();
                node.verified = close.verified;
                node.node_tokens = close.node_tokens;
            }
        }
        if let Some(pos) = self
            .active_stack
            .iter()
            .rposition(|id| id == &close.scope_id)
        {
            self.active_stack.truncate(pos);
        }
        if !close.effect_digest.is_empty()
            && !close.verified
            && !self
                .unverified_digests
                .iter()
                .any(|digest| digest == &close.effect_digest)
        {
            self.unverified_digests.push(close.effect_digest.clone());
        }
    }
}

fn parse_scope_ordinal(scope_id: &str) -> Option<u64> {
    scope_id.strip_prefix("s_")?.parse::<u64>().ok()
}

/// Deterministic kernel effect digest shared byte-for-byte with K `scope_tree.k`.
///
/// Returns an empty string when no workspace changes and no failed receipts
/// occurred inside the scope.
#[must_use]
pub fn compute_effect_digest(
    scope_id: &str,
    changed_paths: &[String],
    failed_receipts: &[String],
) -> String {
    if changed_paths.is_empty() && failed_receipts.is_empty() {
        return String::new();
    }
    let mut paths: Vec<&str> = changed_paths.iter().map(String::as_str).collect();
    paths.sort_unstable();
    paths.dedup();
    let mut failures: Vec<&str> = failed_receipts.iter().map(String::as_str).collect();
    failures.sort_unstable();
    failures.dedup();

    let mut canonical = String::new();
    canonical.push_str(SCOPE_EFFECT_DIGEST_DOMAIN);
    canonical.push('\n');
    canonical.push_str(scope_id);
    canonical.push('\n');
    for (idx, path) in paths.iter().enumerate() {
        if idx > 0 {
            canonical.push('\n');
        }
        canonical.push_str(path);
    }
    canonical.push_str("\n--\n");
    for (idx, receipt) in failures.iter().enumerate() {
        if idx > 0 {
            canonical.push('\n');
        }
        canonical.push_str(receipt);
    }
    let digest = Sha256::digest(canonical.as_bytes());
    format!("sha256:{digest:x}")
}

/// Fold the durable session fact log into a [`ScopeTreeProjection`].
#[must_use]
pub fn fold_scope_tree(facts: &[Fact]) -> ScopeTreeProjection {
    fold_scope_tree_excluding(facts, None)
}

/// Fold the durable session fact log, optionally excluding the currently
/// executing `scope_close` / `scope_next` invocation's own in-flight
/// preparation key from the unresolved-unsafe check.
#[must_use]
pub fn fold_scope_tree_excluding(
    facts: &[Fact],
    exclude_obligation_key: Option<&str>,
) -> ScopeTreeProjection {
    let mut projection = ScopeTreeProjection {
        next_ordinal: 1,
        ..ScopeTreeProjection::default()
    };

    // Unresolved non-replayable obligations or integrity errors block closing,
    // excluding the currently executing scope_close / scope_next invocation itself.
    let debt = super::receipts::fold_debt(facts);
    let has_other_unresolved = debt
        .unresolved
        .iter()
        .any(|key| exclude_obligation_key != Some(key.as_str()));
    projection.has_unresolved_unsafe = debt.integrity_invalid || has_other_unresolved;

    for fact in facts {
        match fact.kind.as_str() {
            SCOPE_OPEN_FACT_KIND => {
                if let Ok(open) = serde_json::from_value::<ScopeOpenV1>(fact.payload.clone()) {
                    if open.schema == SCOPE_OPEN_SCHEMA {
                        projection.apply_open(&open, fact.seq);
                    }
                }
            }
            SCOPE_CLOSE_FACT_KIND => {
                if let Ok(close) = serde_json::from_value::<ScopeCloseV1>(fact.payload.clone()) {
                    if close.schema == SCOPE_CLOSE_SCHEMA {
                        projection.apply_close(&close, fact.seq);
                    }
                }
            }
            SCOPE_NEXT_FACT_KIND => {
                if let Ok(next) = serde_json::from_value::<ScopeNextV1>(fact.payload.clone()) {
                    if next.schema == SCOPE_NEXT_SCHEMA {
                        projection.apply_close(&next.closed, fact.seq);
                        projection.apply_open(&next.opened, fact.seq);
                    }
                }
            }
            "compaction.done" => {
                if let Some(barrier_val) = fact.payload.get("barrier") {
                    if let Ok(barrier) =
                        serde_json::from_value::<CompactBarrierV1>(barrier_val.clone())
                    {
                        if barrier.schema == COMPACT_BARRIER_SCHEMA {
                            projection.last_barrier_cut_seq = Some(barrier.cut_seq);
                            projection.active_stack.clear();
                            for open in &barrier.active_stack {
                                projection.apply_open(open, fact.seq);
                            }
                            for digest in barrier.unverified_digests {
                                if !projection
                                    .unverified_digests
                                    .iter()
                                    .any(|existing| existing == &digest)
                                {
                                    projection.unverified_digests.push(digest);
                                }
                            }
                        }
                    }
                }
            }
            "tool.result" => {
                if let Some(active) = projection.active_scope_id().map(str::to_string) {
                    let output = super::tool_result_fact_output(&fact.payload);
                    let bytes = u64::try_from(output.len()).unwrap_or(u64::MAX);
                    *projection.observed_bytes.entry(active.clone()).or_insert(0) += bytes;
                    collect_tool_result_evidence(
                        &fact.payload,
                        output,
                        projection
                            .observed_changes
                            .entry(active.clone())
                            .or_default(),
                        projection.observed_failures.entry(active).or_default(),
                    );
                }
            }
            "user.message" | "model.turn" => {
                if let Some(active) = projection.active_scope_id().map(str::to_string) {
                    let bytes = fact.payload.to_string().len();
                    *projection.observed_bytes.entry(active).or_insert(0) +=
                        u64::try_from(bytes).unwrap_or(u64::MAX);
                }
            }
            _ => {}
        }
    }

    projection
}

fn collect_tool_result_evidence(
    payload: &serde_json::Value,
    output: &str,
    changes: &mut BTreeSet<String>,
    failures: &mut BTreeSet<String>,
) {
    // Extract paths from typed receipt effect observations when present.
    if let Some(paths) = payload
        .get("receipt")
        .and_then(|receipt| receipt.get("effects"))
        .and_then(|effects| effects.get("paths"))
        .and_then(serde_json::Value::as_array)
    {
        for entry in paths {
            if let Some(path) = entry.as_str().map(str::trim).filter(|p| !p.is_empty()) {
                changes.insert(path.to_string());
            }
        }
    }
    if let Some(paths) = payload
        .get("effects")
        .and_then(|effects| effects.get("paths"))
        .and_then(serde_json::Value::as_array)
    {
        for entry in paths {
            if let Some(path) = entry.as_str().map(str::trim).filter(|p| !p.is_empty()) {
                changes.insert(path.to_string());
            }
        }
    }
    // Extract failure receipt from typed receipt or folded envelope.
    let receipt_outcome = payload
        .get("receipt")
        .and_then(|receipt| receipt.get("outcome"))
        .and_then(serde_json::Value::as_str);
    let envelope = super::decode_fact_tool_result(output);
    let is_failed = matches!(receipt_outcome, Some("failed" | "cancelled" | "unknown"))
        || envelope.as_ref().is_some_and(|env| {
            env.is_error
                || matches!(
                    env.outcome,
                    Some(
                        ToolExecutionOutcome::Failed
                            | ToolExecutionOutcome::Cancelled
                            | ToolExecutionOutcome::Unknown
                    )
                )
        });
    if is_failed {
        let label = payload
            .get("receipt")
            .and_then(|receipt| receipt.get("tool"))
            .and_then(serde_json::Value::as_str)
            .unwrap_or("tool");
        let call_id = payload
            .get("receipt")
            .and_then(|receipt| receipt.get("call_id"))
            .and_then(serde_json::Value::as_str)
            .or_else(|| payload.get("call_id").and_then(serde_json::Value::as_str))
            .unwrap_or("unknown");
        failures.insert(format!("{label}:{call_id}"));
    }
}

/// Build a [`CompactBarrierV1`] when active scopes exist across a compaction cut.
#[must_use]
pub fn build_compact_barrier(facts: &[Fact], cut_seq: u64) -> Option<CompactBarrierV1> {
    let projection = fold_scope_tree(facts);
    if projection.active_stack.is_empty() && projection.unverified_digests.is_empty() {
        return None;
    }
    let active_stack = projection
        .active_stack
        .iter()
        .filter_map(|id| projection.node(id))
        .map(|node| ScopeOpenV1 {
            schema: SCOPE_OPEN_SCHEMA.to_string(),
            scope_id: node.scope_id.clone(),
            parent_id: node.parent_id.clone(),
            depth: node.depth,
            summary: node.summary.clone(),
            open_seq: node.open_seq,
        })
        .collect();
    Some(CompactBarrierV1 {
        schema: COMPACT_BARRIER_SCHEMA.to_string(),
        active_stack,
        unverified_digests: projection.unverified_digests,
        cut_seq,
    })
}

/// Render a readable lineage section appended to a compaction summary when active
/// scopes cross a compaction barrier.
#[must_use]
pub fn render_barrier_lineage_section(barrier: &CompactBarrierV1) -> String {
    let mut out = String::from("## Active Scope Lineage\n");
    for scope in &barrier.active_stack {
        out.push_str(&format!(
            "- {} (depth {}, parent {}): {}\n",
            scope.scope_id, scope.depth, scope.parent_id, scope.summary
        ));
    }
    if !barrier.unverified_digests.is_empty() {
        out.push_str(&format!(
            "- Unverified effect digests: {}\n",
            barrier.unverified_digests.join(", ")
        ));
    }
    out.trim_end().to_string()
}

/// Output of LIFO right-edge context compilation.
#[derive(Debug, Clone)]
pub struct CompiledContextPlan {
    pub messages: Vec<Message>,
    /// Index in `messages` marking the immutable left prefix boundary.
    pub prefix_boundary_index: usize,
    /// SHA-256 over canonical JSON of `messages[..prefix_boundary_index]`.
    pub prefix_sha256: String,
    pub active_scope_id: Option<String>,
    pub pressure: Option<NodeContextCost>,
    pub folded_scopes: Vec<String>,
}

/// Render the deterministic folded message pair for a closed scope.
///
/// Emitting an `(assistant, user)` pair preserves strict role alternation for
/// Anthropic/OpenAI/Kimi APIs without dangling `tool_use` / `tool_result` IDs.
#[must_use]
pub fn render_closed_scope_messages(node: &ScopeNode) -> [Message; 2] {
    let memory = node.memory.as_deref().unwrap_or("");
    let assistant_text = format!(
        "[Scope {} closed: {}]\n{}",
        node.scope_id, node.summary, memory
    );
    let paths = if node.changed_paths.is_empty() {
        "none".to_string()
    } else {
        node.changed_paths.join(", ")
    };
    let digest = if node.effect_digest.is_empty() {
        "none"
    } else {
        node.effect_digest.as_str()
    };
    let failures = if node.failed_receipts.is_empty() {
        "none".to_string()
    } else {
        node.failed_receipts.join(", ")
    };
    let kernel_facts = format!(
        "[Kernel Facts for scope {}] changed_paths={paths}; effect_digest={digest}; verified={}; failed_receipts={failures}",
        node.scope_id, node.verified
    );
    [
        Message::assistant(&assistant_text),
        Message::user(&kernel_facts),
    ]
}

/// Compute a deterministic SHA-256 fingerprint over a message prefix slice.
#[must_use]
pub fn messages_prefix_sha256(messages: &[Message]) -> String {
    let bytes = serde_json::to_vec(messages).unwrap_or_default();
    let digest = Sha256::digest(&bytes);
    format!("sha256:{digest:x}")
}

/// Compile a transcript using DFS LIFO right-edge scope folding.
///
/// When no scopes exist (`!projection.has_scopes()`), returns `messages`
/// unchanged so legacy sessions remain 100% identical.
#[must_use]
pub fn compile_lifo_messages(
    messages: &[Message],
    message_seqs: &[u64],
    projection: &ScopeTreeProjection,
    window_tokens: u64,
) -> CompiledContextPlan {
    if !projection.has_scopes() || messages.len() != message_seqs.len() {
        let prefix_sha256 = messages_prefix_sha256(messages);
        return CompiledContextPlan {
            messages: messages.to_vec(),
            prefix_boundary_index: messages.len(),
            prefix_sha256,
            active_scope_id: projection.active_scope_id().map(str::to_string),
            pressure: projection.active_pressure(window_tokens),
            folded_scopes: Vec::new(),
        };
    }

    // Collect top-most closed scopes (a closed scope whose parent is either
    // "root" or still open; nested closed children are absorbed when their
    // enclosing ancestor closes).
    let closed_ids: BTreeSet<&str> = projection
        .nodes
        .iter()
        .filter(|node| node.status == ScopeNodeStatus::Closed)
        .map(|node| node.scope_id.as_str())
        .collect();

    let mut top_closed: Vec<&ScopeNode> = projection
        .nodes
        .iter()
        .filter(|node| {
            node.status == ScopeNodeStatus::Closed && !closed_ids.contains(node.parent_id.as_str())
        })
        .collect();
    top_closed.sort_by_key(|node| node.open_seq);

    let mut compiled = Vec::with_capacity(messages.len());
    let mut folded_scopes = Vec::new();
    let mut cursor = 0usize;
    let mut active_edge: i64 = 0;

    let mut last_folded_close_seq: Option<u64> = None;
    for node in top_closed {
        let Some(close_seq) = node.close_seq else {
            continue;
        };
        // Find the contiguous message span for this closed scope.
        let Some(rel_start) = message_seqs[cursor..]
            .iter()
            .position(|&seq| seq >= node.open_seq)
        else {
            continue;
        };
        let mut start_idx = cursor + rel_start;
        // Snap left across any tool_result so its owning assistant tool_use
        // (e.g. the assistant turn that invoked `scope_open`) is folded cleanly
        // with it, leaving zero orphaned tool_use blocks.
        while start_idx > cursor && is_tool_result_message(&messages[start_idx]) {
            start_idx -= 1;
        }
        let mut end_idx = message_seqs[start_idx..]
            .iter()
            .rposition(|&seq| seq <= close_seq)
            .map(|rel_end| start_idx + rel_end)
            .unwrap_or(start_idx);
        // Snap right across consecutive tool_result messages belonging to the
        // closing assistant turn (e.g. the `scope_close` / `scope_next` result),
        // leaving zero orphaned tool_result blocks.
        while end_idx + 1 < messages.len() && is_tool_result_message(&messages[end_idx + 1]) {
            end_idx += 1;
        }

        // Copy immutable prefix strictly before this closed scope.
        if start_idx > cursor {
            compiled.extend_from_slice(&messages[cursor..start_idx]);
        }
        let mutated_offset = i64::try_from(compiled.len()).unwrap_or(i64::MAX);
        debug_assert!(
            scope_prefix_safe(active_edge, mutated_offset),
            "LIFO fold must never mutate left of active_edge"
        );
        let pair = render_closed_scope_messages(node);
        compiled.extend(pair);
        active_edge = i64::try_from(compiled.len()).unwrap_or(i64::MAX);
        last_folded_close_seq = Some(close_seq);
        folded_scopes.push(node.scope_id.clone());
        cursor = end_idx + 1;
    }

    // Prefix boundary is strictly before any active scope's mutable right edge.
    let prefix_boundary_index = if let Some(active) = projection.active_node() {
        if last_folded_close_seq == Some(active.open_seq) {
            let boundary = compiled.len();
            compiled.push(Message::assistant(&format!(
                "[Active scope {} opened (parent={}, depth={}): {}]",
                active.scope_id, active.parent_id, active.depth, active.summary
            )));
            compiled.push(Message::user(&format!(
                "Continue working inside active scope {}.",
                active.scope_id
            )));
            if cursor < messages.len() {
                compiled.extend_from_slice(&messages[cursor..]);
            }
            boundary
        } else {
            if cursor < messages.len() {
                compiled.extend_from_slice(&messages[cursor..]);
            }
            let tail_start = compiled
                .len()
                .saturating_sub(messages.len().saturating_sub(cursor));
            let active_rel = message_seqs[cursor..]
                .iter()
                .position(|&seq| seq >= active.open_seq);
            match active_rel {
                Some(rel) => tail_start + rel,
                None => compiled.len(),
            }
        }
    } else {
        if cursor < messages.len() {
            compiled.extend_from_slice(&messages[cursor..]);
        }
        compiled.len()
    };

    let prefix_sha256 = messages_prefix_sha256(&compiled[..prefix_boundary_index]);
    CompiledContextPlan {
        messages: compiled,
        prefix_boundary_index,
        prefix_sha256,
        active_scope_id: projection.active_scope_id().map(str::to_string),
        pressure: projection.active_pressure(window_tokens),
        folded_scopes,
    }
}

/// Derive a monotonic sequence tag per folded `Message` from post-compaction
/// facts, enabling [`compile_lifo_messages`] to align folded message spans with
/// `scope.open` / `scope.close` / `scope.next` boundaries.
#[must_use]
pub fn derive_message_seqs(facts: &[Fact], message_count: usize, has_summary: bool) -> Vec<u64> {
    if message_count == 0 {
        return Vec::new();
    }
    let start = facts
        .iter()
        .rposition(|fact| fact.kind == "compaction.done")
        .map(|idx| idx + 1)
        .unwrap_or(0);
    let mut seqs = Vec::with_capacity(message_count);
    if has_summary {
        let summary_seq = if start > 0 { facts[start - 1].seq } else { 0 };
        seqs.push(summary_seq);
    }
    for fact in facts.iter().skip(start) {
        match fact.kind.as_str() {
            "user.message" | "question.answered" => seqs.push(fact.seq),
            "model.turn" => {
                if let Ok(ModelDecision::Text { .. } | ModelDecision::Question { .. }) =
                    ModelDecision::deserialize(&fact.payload)
                {
                    seqs.push(fact.seq);
                } else {
                    // Tool-use assistant message paired with the tool.result(s) below.
                    seqs.push(fact.seq);
                }
            }
            "tool.result" => seqs.push(fact.seq),
            _ => {}
        }
    }
    if seqs.len() > message_count {
        // When parallel tool results merge or extra prose collapses, take the
        // tail/aligned slice monotonically so lengths always match.
        seqs.truncate(message_count);
    }
    let last = seqs.last().copied().unwrap_or(0);
    while seqs.len() < message_count {
        seqs.push(last);
    }
    seqs
}

/// Compile the parent session's LIFO-folded message prefix directly from its
/// durable fact log for `Task(context_mode = "prefix_fork")`.
#[must_use]
pub fn compile_parent_prefix_from_facts(facts: &[Fact], window_tokens: u64) -> CompiledContextPlan {
    let projection = fold_scope_tree(facts);
    let raw_messages = super::compaction_transcript_from_facts(facts);
    let has_summary = facts.iter().any(|fact| fact.kind == "compaction.done");
    let seqs = derive_message_seqs(facts, raw_messages.len(), has_summary);
    compile_lifo_messages(&raw_messages, &seqs, &projection, window_tokens)
}

/// Append a concise one-shot node pressure advisory ONLY to the tail of the
/// latest `ToolResult` message so the cached left prefix stays byte-identical.
pub fn apply_scope_pressure_hint(messages: &mut [Message], cost: &NodeContextCost) {
    let hint = match cost.tier {
        ScopePressureTier::Normal => return,
        ScopePressureTier::Advisory => format!(
            "\n[scope pressure: advisory] Active scope {} uses ~{} tokens (~{}% of window). Consider closing with scope_close or advancing with scope_next once this subtask settles.",
            cost.scope_id, cost.node_tokens, cost.percent
        ),
        ScopePressureTier::High => format!(
            "\n[scope pressure: high] Active scope {} uses ~{} tokens (~{}% of window). Fold this scope soon with scope_close / scope_next or offload bulk exploration via program/task.",
            cost.scope_id, cost.node_tokens, cost.percent
        ),
    };
    let Some(last_content) =
        messages
            .last_mut()
            .and_then(|message| match message.content.last_mut() {
                Some(ContentBlock::ToolResult { content, .. }) => Some(content),
                _ => None,
            })
    else {
        return;
    };
    match last_content {
        ToolResultContentField::Text(text) => {
            if !text.contains("[scope pressure:") {
                text.push_str(&hint);
            }
        }
        ToolResultContentField::Blocks(blocks) => {
            let already = blocks.iter().any(|block| {
                matches!(
                    block,
                    ToolResultContent::Text { text } if text.contains("[scope pressure:")
                )
            });
            if !already {
                blocks.push(ToolResultContent::Text { text: hint });
            }
        }
    }
}

/// Whether a tool name is one of the subtask scope-tree control tools.
#[must_use]
pub fn is_scope_tool(name: &str) -> bool {
    matches!(name, "scope_open" | "scope_close" | "scope_next")
}

fn is_tool_result_message(message: &Message) -> bool {
    message
        .content
        .iter()
        .any(|block| matches!(block, ContentBlock::ToolResult { .. }))
}

#[cfg(test)]
#[path = "scope_tree_tests.rs"]
mod tests;
