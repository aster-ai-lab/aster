//! Causal completion and mutation observation for the coding loop.
//!
//! A mutating run cannot succeed on assistant prose. Verification reports and
//! host waivers must bind the same effect digest. Diagnostics after a write
//! are an observation, never a pass.

use crate::verification::{VerificationReport, VerificationStatus};
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const MUTATION_OBSERVATION_SCHEMA: &str = "aster.code.mutation-observation.v1";
/// File tools whose settled result puts a workspace path on the mutation
/// ledger. The fact-spine continuation replay uses the same list so an
/// interrupted run's inherited debt matches what a live run would observe.
pub(crate) const MUTATING_FILE_TOOLS: &[&str] = &["write", "edit", "patch", "download"];

/// Why the run was cut short by something other than the model finishing.
/// Carried on the settled `End` event so clients can say why a turn ended
/// instead of presenting the cut as the model's confident final answer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ForcedStop {
    /// The tool-round budget was exhausted; the next call was denied.
    ToolBudget,
    /// Legacy read-only evidence ceiling; retained for stored outcomes.
    ReadOnlyEvidence,
    /// The provider cut the final response at its length limit (stop_reason
    /// `length`/`max_tokens` with no tool call): the settled answer is
    /// truncated, not complete.
    ResponseTruncated,
}

impl ForcedStop {
    /// Wire name for the `aster/turn/outcome` payload; the pager's parser
    /// accepts exactly these values.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ToolBudget => "tool_budget",
            Self::ReadOnlyEvidence => "read_only_evidence",
            Self::ResponseTruncated => "response_truncated",
        }
    }
}

impl std::fmt::Display for ForcedStop {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// How the completion gate settles workspace mutations that lack a bound Passed
/// verification report or host waiver.
///
/// Closed-set host/session policy: models cannot select or relax this policy.
/// Runtime safety hazards (`ToolEffectUnresolved`, `observation_incomplete`,
/// open background children, open external observations) always fail closed
/// regardless of policy.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CompletionPolicy {
    /// Fail closed unless every mutated ledger digest has a bound Passed
    /// verification report or host waiver. Used by library defaults, Goal runs,
    /// unattended runs, and sessions with declared verification contracts.
    #[default]
    ContractEnforced,
    /// Interactive human-in-the-loop mode: verified mutations close as
    /// [`CompletionTerminal::Verified`], waived mutations close as
    /// [`CompletionTerminal::Waived`], and settled unverified mutations close
    /// honestly as [`CompletionTerminal::Unverified`] rather than failing the
    /// turn. Never applies when host `verification_contracts` are declared.
    Advisory,
}

impl CompletionPolicy {
    pub fn parse(value: &str) -> Result<Self, String> {
        match value {
            "contract_enforced" => Ok(Self::ContractEnforced),
            "advisory" => Ok(Self::Advisory),
            other => Err(format!(
                "invalid CompletionPolicy {other:?}: expected contract_enforced or advisory"
            )),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ContractEnforced => "contract_enforced",
            Self::Advisory => "advisory",
        }
    }
}

/// How a successful run closed.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CompletionTerminal {
    /// No workspace mutation. A final answer is enough.
    #[default]
    Narrative,
    /// Required checks passed and were bound to the mutation digest.
    Verified { effect_digest: String },
    /// A host-confirmed waiver bound to the mutation digest. Not a verification pass.
    Waived { effect_digest: String },
    /// Settled workspace mutations closed under [`CompletionPolicy::Advisory`]
    /// without a bound verification check. Honest: never claims `Verified`.
    Unverified { effect_digest: String },
    /// Step closures did not share one effect digest. Not a narrative success
    /// and not a combined digest. Each digest stays on the step that closed it.
    Distinct,
}

impl CompletionTerminal {
    pub fn is_narrative(&self) -> bool {
        matches!(self, Self::Narrative)
    }
}

/// Fold step closures into the session terminal. A bound closure is not
/// rewritten as narrative. Different digests are not hashed together.
pub fn fold_step_completions(terminals: &[CompletionTerminal]) -> CompletionTerminal {
    let mut bound = Vec::new();
    for terminal in terminals {
        if terminal.is_narrative() || bound.contains(terminal) {
            continue;
        }
        bound.push(terminal.clone());
    }
    match bound.as_slice() {
        [] => CompletionTerminal::Narrative,
        [one] => one.clone(),
        many => {
            if let Some(digest) = completion_digest(&many[0]) {
                if many
                    .iter()
                    .all(|terminal| completion_digest(terminal) == Some(digest))
                {
                    if many
                        .iter()
                        .any(|terminal| matches!(terminal, CompletionTerminal::Verified { .. }))
                    {
                        return CompletionTerminal::Verified {
                            effect_digest: digest.to_string(),
                        };
                    }
                    if many
                        .iter()
                        .any(|terminal| matches!(terminal, CompletionTerminal::Waived { .. }))
                    {
                        return CompletionTerminal::Waived {
                            effect_digest: digest.to_string(),
                        };
                    }
                    return many[0].clone();
                }
            }
            CompletionTerminal::Distinct
        }
    }
}

fn completion_digest(terminal: &CompletionTerminal) -> Option<&str> {
    match terminal {
        CompletionTerminal::Narrative | CompletionTerminal::Distinct => None,
        CompletionTerminal::Verified { effect_digest }
        | CompletionTerminal::Waived { effect_digest }
        | CompletionTerminal::Unverified { effect_digest } => Some(effect_digest.as_str()),
    }
}

/// Host- or user-confirmed waiver. The model cannot mint this from prose.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CompletionWaiverV1 {
    pub effect_digest: String,
    pub reason: String,
}

impl CompletionWaiverV1 {
    pub fn new(effect_digest: impl Into<String>, reason: impl Into<String>) -> Option<Self> {
        let effect_digest = effect_digest.into();
        let reason = reason.into();
        if effect_digest.trim().is_empty() || reason.trim().is_empty() {
            return None;
        }
        Some(Self {
            effect_digest,
            reason,
        })
    }
}

/// Whether this run is an ordinary execution or the admitted exit from plan mode.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct PlanRunAdmission {
    pub claims_implementation: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_digest: Option<String>,
}

impl PlanRunAdmission {
    pub fn ordinary() -> Self {
        Self::default()
    }

    pub fn implementation(plan_digest: impl Into<String>) -> Self {
        Self {
            claims_implementation: true,
            plan_digest: Some(plan_digest.into()),
        }
    }

    /// A claim without a non-empty accepted-plan digest is an ordinary run.
    pub fn label(&self) -> &'static str {
        match (
            self.claims_implementation,
            self.plan_digest.as_deref().map(str::trim),
        ) {
            (true, Some(digest)) if !digest.is_empty() => "plan_implementation",
            _ => "ordinary",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MutationRecord {
    pub tool: String,
    pub path: String,
    pub content_digest: String,
    /// Exact observed state. The content field above remains file bytes only.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub after_identity: Option<aster_effect::ToolFileIdentityV1>,
}

/// A background child that shares this workspace and has not been observed yet.
/// Paths land on this ledger when the child settles. This is not a second digest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct OpenWorkspaceChild {
    task_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    porcelain: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    head: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    nongit: bool,
}

/// One turn's measured deltas; the admission source versions their progress
/// interpretation. New slices count uncertainty reduction, not growing debt.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnProgressDelta {
    /// Distinct tool receipts first applied this turn.
    pub information_delta: u64,
    /// Verified effect records this turn (changes or failed paths).
    pub mutation_delta: u64,
    /// Net decrease of outstanding obligations.
    pub uncertainty_delta: i64,
    /// Assistant output or a host-accepted plan step landed.
    pub plan_delta: u64,
}

/// In-flight counters behind [`TurnProgressDelta`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
struct TurnProgress {
    receipts_applied: u64,
    effects_recorded: u64,
    uncertainty_open: i64,
    assistant_outputs: u64,
}

impl MutationLedger {
    /// Record that an assistant output (text or plan update) landed this
    /// turn. Fed by the fact path; never inferred from tools.
    pub(crate) fn note_assistant_output(&mut self) {
        self.turn_progress.assistant_outputs += 1;
    }

    /// The deltas of the turn being settled, then reset the counters.
    fn take_turn_delta(&mut self) -> TurnProgressDelta {
        let open_now = self.unresolved_obligations().count() as i64;
        let delta = TurnProgressDelta {
            information_delta: self.turn_progress.receipts_applied,
            mutation_delta: self.turn_progress.effects_recorded,
            uncertainty_delta: self.turn_progress.uncertainty_open - open_now,
            plan_delta: self.turn_progress.assistant_outputs,
        };
        self.turn_progress = TurnProgress {
            uncertainty_open: open_now,
            ..Default::default()
        };
        // Fold the turn into the slice accumulator the settle path reads.
        self.slice_progress.receipts_applied += delta.information_delta;
        self.slice_progress.effects_recorded += delta.mutation_delta;
        self.slice_progress.assistant_outputs += delta.plan_delta;
        delta
    }

    /// The slice's accumulated progress, then reset the slice counters.
    /// Called when the goal settles the slice; absence of any ledger makes
    /// the settle fall back to mutation-only progress.
    pub(crate) fn take_slice_delta(&mut self) -> TurnProgressDelta {
        self.take_turn_delta();
        let open_now = self.unresolved_obligations().count() as i64;
        let delta = TurnProgressDelta {
            information_delta: self.slice_progress.receipts_applied,
            mutation_delta: self.slice_progress.effects_recorded,
            uncertainty_delta: self.slice_progress.uncertainty_open - open_now,
            plan_delta: self.slice_progress.assistant_outputs,
        };
        self.slice_progress = TurnProgress {
            uncertainty_open: open_now,
            ..Default::default()
        };
        delta
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MutationLedger {
    records: Vec<MutationRecord>,
    // Derived from the admitted Goal's log version, never from checkpoint input.
    #[serde(skip)]
    legacy_accepted_receipts: bool,
    #[serde(default)]
    digest: String,
    /// A complete failed invocation changed these exact after-states. A
    /// byte-only host attestation cannot prove that failed work succeeded.
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    failed_effect_paths: std::collections::BTreeMap<String, aster_effect::ToolFileIdentityV1>,
    /// Background writers still sharing the workspace. Empty means none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    open_children: Vec<OpenWorkspaceChild>,
    /// The latest workspace re-read failed. Not part of the effect digest:
    /// a partial list is not an identity a waiver can close.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    observation_incomplete: bool,
    /// A call whose process result is missing. A captured exit with only a
    /// workspace-attribution gap is not stored here; the run scan owns that.
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    unresolved_tool_effects: std::collections::BTreeSet<String>,
    /// Older checkpoints stored some outstanding obligations under this key.
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    recorded_uncertainties: std::collections::BTreeSet<String>,
    /// The highest model turn accounted for by the progress counters.
    #[serde(default)]
    settled_turn_watermark: u64,
    /// Progress counters for the CURRENT turn (reset at each settle).
    #[serde(default)]
    turn_progress: TurnProgress,
    /// Progress accumulated across the CURRENT slice's turns (reset when a
    /// slice settles and the fact path takes its delta).
    #[serde(skip)]
    slice_progress: TurnProgress,
    /// Paths whose first typed before-state in this run was absence.
    /// A later absence is not a remaining effect. Unknown history stays out.
    /// This set is not part of the effect digest.
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    started_absent: std::collections::BTreeSet<String>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    applied_tool_receipts: std::collections::BTreeSet<String>,
    /// Replaying state must not count the same receipt as fresh progress.
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    progress_tool_receipts: std::collections::BTreeSet<String>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    applied_background_receipts: std::collections::BTreeSet<String>,
    /// Only live registered-tool hooks populate these; checkpoint metadata
    /// cannot manufacture verification authority after recovery.
    #[serde(skip)]
    native_artifact_verifications: std::collections::BTreeMap<String, NativeArtifactVerification>,
    #[serde(skip)]
    nested_shell_verifications: std::collections::BTreeMap<String, NestedShellVerification>,
    #[serde(skip)]
    pub(crate) directory_check: Option<crate::verification::directory_checks::DirectoryCheck>,
    #[serde(skip)]
    nested_mutation_epoch: u64,
    #[serde(skip)]
    active_nested_mutations: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct NativeArtifactVerification {
    tool: String,
    identity: aster_effect::ToolFileIdentityV1,
    check: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct NestedShellVerification {
    identity: aster_effect::ToolFileIdentityV1,
    command: String,
    scope_digest: String,
    epoch: u64,
}

/// Normalize a mutation path to its workspace-relative form: a model may
/// hand a mutating tool an ABSOLUTE path under the workspace, and the
/// ledger's consumers (contract covers patterns, existence-check matching,
/// the gate's path list) are workspace-relative. Paths outside the
/// workspace and already-relative paths pass through unchanged — the
/// normalization is an identity for everything but the under-workspace
/// absolute spelling, so ledger digests stay stable across the two
/// spellings of the same edit.
pub(crate) fn workspace_relative_path(workspace: &std::path::Path, path: &str) -> String {
    let trimmed = path.trim();
    if !trimmed.starts_with('/') {
        return trimmed.to_string();
    }
    let workspace = workspace.to_string_lossy();
    let workspace = workspace.trim_end_matches('/');
    if let Some(stripped) = trimmed.strip_prefix(&format!("{workspace}/")) {
        if !stripped.is_empty() {
            return stripped.to_string();
        }
    }
    trimmed.to_string()
}

impl MutationLedger {
    pub(crate) fn bind_goal_continuation(
        &mut self,
        source: Option<&crate::goal_control::ContinuationSource>,
    ) {
        self.legacy_accepted_receipts =
            source.is_some_and(|source| source.progress_basis.is_none());
    }

    pub fn is_empty(&self) -> bool {
        self.records.is_empty()
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub(crate) fn has_failed_effects(&self) -> bool {
        !self.failed_effect_paths.is_empty()
    }

    pub fn paths(&self) -> impl Iterator<Item = &str> {
        self.records.iter().map(|record| record.path.as_str())
    }

    pub(crate) fn observed_records(&self) -> &[MutationRecord] {
        &self.records
    }

    pub(crate) fn observed_identities(
        &self,
    ) -> std::collections::BTreeMap<String, aster_effect::ToolFileIdentityV1> {
        self.records
            .iter()
            .filter_map(|record| {
                record
                    .after_identity
                    .as_ref()
                    .map(|after| (record.path.clone(), after.clone()))
            })
            .collect()
    }

    pub(crate) fn observes_current_workspace(&self, root: &std::path::Path) -> bool {
        // Only a record that stored an exact after-identity claims a state the
        // workspace must still show. Identity-less records (`workspace` scans,
        // legacy path receipts) are bookkeeping: a path the agent did not
        // change must never make the judgment stale.
        let expected = self
            .records
            .iter()
            .filter_map(|record| {
                record
                    .after_identity
                    .as_ref()
                    .map(|after| (record.path.as_str(), after))
            })
            .collect::<std::collections::BTreeMap<_, _>>();
        let observed = crate::porcelain::observe_path_effects(
            root,
            crate::porcelain::PathDelta {
                paths: expected.keys().map(|path| (*path).to_string()).collect(),
                incomplete: false,
                budget_exceeded: false,
                status_budget: false,
            },
        );
        observed.completeness == aster_effect::ToolObservationCompleteness::Complete
            && observed.changes.len() == expected.len()
            && observed
                .changes
                .iter()
                .all(|change| expected.get(change.path.as_str()).copied() == Some(&change.after))
    }

    /// Latest content digest recorded for a mutated path (path-boundary match).
    pub fn content_digest_for_path(&self, path: &str) -> Option<&str> {
        self.records.iter().rev().find_map(|record| {
            if crate::verification::mutation_path_matches(record.path.as_str(), path) {
                Some(record.content_digest.as_str())
            } else {
                None
            }
        })
    }

    /// True when any record for `path` stored a non-empty content digest.
    ///
    /// A later `changed_paths` row hashes tool metadata, not file bytes. Callers
    /// that need the write's bytes must not treat that later row as the only
    /// digest.
    pub fn has_content_digest(&self, path: &str) -> bool {
        self.records.iter().any(|record| {
            !record.content_digest.is_empty()
                && crate::verification::mutation_path_matches(record.path.as_str(), path)
        })
    }

    /// True when a recorded content digest for `path` is exactly `digest`.
    pub fn content_digest_matches(&self, path: &str, digest: &str) -> bool {
        let digest = digest.trim();
        if digest.is_empty() {
            return false;
        }
        self.records.iter().any(|record| {
            record.content_digest == digest
                && crate::verification::mutation_path_matches(record.path.as_str(), path)
        })
    }

    /// Record a workspace mutation. Ignores reads and tools that did not
    /// publish a path. `changed_paths` means the workspace already differed,
    /// including a failed or timed-out wrapper. Command text is not parsed.
    /// A `file_path` on a failed write is not applied, so it does not count.
    pub fn observe_tool(&mut self, tool: &str, exit_code: i32, metadata: Option<&Value>) {
        let Some(metadata) = metadata else {
            return;
        };
        let tool_key = tool.to_ascii_lowercase();
        if metadata.get("changed_paths").is_some() {
            record_changed_paths(self, &tool_key, metadata);
        }
        if let Some(task_id) = metadata.get("workspace_child").and_then(Value::as_str) {
            self.observe_workspace_child(task_id);
        }
        if exit_code != 0 {
            record_nested_tool_effects(self, metadata);
            return;
        }
        if MUTATING_FILE_TOOLS.contains(&tool_key.as_str()) {
            if let Some(path) = metadata.get("file_path").and_then(Value::as_str) {
                self.push(tool_key, path, content_digest(metadata));
            }
            return;
        }
        record_nested_tool_effects(self, metadata);
    }

    fn observe_workspace_child(&mut self, task_id: &str) {
        let task_id = task_id.trim();
        if task_id.is_empty() {
            return;
        }
        if let Some(paths) = crate::porcelain::take_settled_workspace_child(task_id) {
            self.record_child_paths(task_id, &paths);
            return;
        }
        let Some(marker) = crate::porcelain::child_marker(task_id) else {
            return;
        };
        if self
            .open_children
            .iter()
            .any(|child| child.task_id == marker.task_id)
        {
            return;
        }
        self.open_children.push(OpenWorkspaceChild {
            task_id: marker.task_id,
            porcelain: marker.porcelain,
            head: marker.head,
            nongit: marker.nongit,
        });
    }

    pub(crate) fn deferred_background_children(
        &self,
        live: &std::collections::BTreeMap<String, Option<String>>,
    ) -> std::collections::BTreeSet<String> {
        live.iter()
            .filter(|(id, parent)| {
                let observed = self.open_children.iter().any(|child| child.task_id == **id)
                    || self
                        .unresolved_tool_effects
                        .contains(&format!("workspace-child:{id}"));
                observed
                    && parent
                        .as_ref()
                        .is_none_or(|key| self.applied_tool_receipts.contains(key))
            })
            .map(|(id, _)| id.clone())
            .collect()
    }

    pub(crate) fn without_background_children(
        &self,
        deferred: &std::collections::BTreeSet<String>,
    ) -> Self {
        let mut projection = self.clone();
        projection
            .open_children
            .retain(|child| !deferred.contains(&child.task_id));
        for id in deferred {
            projection
                .unresolved_tool_effects
                .remove(&format!("workspace-child:{id}"));
        }
        projection
    }

    pub fn has_open_children(&self) -> bool {
        !self.open_children.is_empty()
    }

    pub fn observation_incomplete(&self) -> bool {
        self.observation_incomplete
    }

    /// The current re-read is authoritative. A later successful read clears
    /// a previous failure so resume does not stick on a transient git miss.
    pub fn set_observation_incomplete(&mut self, incomplete: bool) {
        self.observation_incomplete = incomplete;
    }

    #[cfg(test)]
    pub(crate) fn set_unresolved_tool_effects(
        &mut self,
        unresolved: std::collections::BTreeSet<String>,
    ) {
        self.restore_unresolved_tool_effects(unresolved, &std::collections::BTreeSet::new());
    }

    /// Recovery may add evidence of uncertainty, but a cache or turn marker
    /// cannot erase it. The caller's validated, exact durable background
    /// terminals can settle matching cached children without a local registry.
    pub(crate) fn restore_unresolved_tool_effects(
        &mut self,
        unresolved: std::collections::BTreeSet<String>,
        settled_workspace_children: &std::collections::BTreeSet<String>,
    ) {
        self.unresolved_tool_effects
            .append(&mut self.recorded_uncertainties);
        self.unresolved_tool_effects.extend(unresolved);
        self.open_children.retain(|child| {
            !settled_workspace_children.contains(&format!("workspace-child:{}", child.task_id))
        });
        self.unresolved_tool_effects.retain(|key| {
            // Only exact child terminals and their validated observation gaps
            // belong to this path; another invocation's uncertainty is never forgiven.
            let owned = matches!(key.split_once(':'), Some(("workspace-child" | "background-receipt-incomplete" | "background-evidence", id)) if !id.is_empty());
            !owned || !settled_workspace_children.contains(key)
        });
    }

    /// Discharge exact obligation keys covered by a validated host-authorized
    /// `effect.reconciled` fact whose fact index strictly follows the key's
    /// latest uncertainty source (and only when `!integrity_invalid`).
    pub(crate) fn apply_host_reconciled_obligations(
        &mut self,
        reconciled: &std::collections::BTreeSet<String>,
    ) {
        if reconciled.is_empty() {
            return;
        }
        self.unresolved_tool_effects
            .retain(|key| !reconciled.contains(key));
        self.recorded_uncertainties
            .retain(|key| !reconciled.contains(key));
        self.open_children
            .retain(|child| !reconciled.contains(&format!("workspace-child:{}", child.task_id)));
    }

    /// Compare cached claims, including uncertainty, with a projection made
    /// only from validated original receipts. The caller owns log/admission
    /// validation and prefix selection; cached keys or current filesystem
    /// scans cannot stand in for that projection.
    pub(crate) fn checkpoint_cache_covered_by(&self, original: &Self) -> bool {
        // A receipt's honest Unknown outcome and exact external-operation
        // ids already exist in the original projection. Extra cached debt
        // still needs provenance. Local observation failures and child
        // snapshot fields have no exact typed receipt projection here.
        if !self.open_children.is_empty()
            || self.observation_incomplete
            || self.failed_effect_paths != original.failed_effect_paths
            || self
                .unresolved_obligations()
                .any(|key| !original.unresolved_tool_effects.contains(key))
        {
            return false;
        }
        if original.applied_tool_receipts.is_empty()
            && original.applied_background_receipts.is_empty()
        {
            return false;
        }
        if !self.records.is_empty()
            && (self.applied_tool_receipts.is_empty()
                && self.applied_background_receipts.is_empty())
        {
            // Legacy cached paths have no receipt provenance. They remain
            // conservative debt, even when an unrelated read is in the log.
            return false;
        }
        if !self
            .applied_tool_receipts
            .is_subset(&original.applied_tool_receipts)
            || !self
                .applied_background_receipts
                .is_subset(&original.applied_background_receipts)
        {
            return false;
        }
        let observed = original
            .records
            .iter()
            .map(|record| (record.path.as_str(), record))
            .collect::<std::collections::BTreeMap<_, _>>();
        let mut paths = std::collections::BTreeSet::new();
        self.records.iter().all(|record| {
            record.after_identity.is_some()
                && paths.insert(record.path.as_str())
                && observed.get(record.path.as_str()).is_some_and(|observed| {
                    observed.after_identity == record.after_identity
                        && observed.content_digest == record.content_digest
                })
        }) && (self.records.is_empty()
            || self.digest
                == effect_digest_with_failed_effects(&self.records, &self.failed_effect_paths))
    }

    pub(crate) fn checkpoint_receipt_keys(
        &self,
    ) -> (
        &std::collections::BTreeSet<String>,
        &std::collections::BTreeSet<String>,
    ) {
        (
            &self.applied_tool_receipts,
            &self.applied_background_receipts,
        )
    }

    /// Cached negative claims must be present in the selected original-log
    /// prefix before that prefix can be compared as the cache candidate.
    pub(crate) fn checkpoint_uncertainty_keys(&self) -> &std::collections::BTreeSet<String> {
        &self.unresolved_tool_effects
    }

    /// A cache containing only negative claims needs no invented receipt.
    /// The caller supplies exact validated typed uncertainty from the chosen
    /// original-log boundary, never a cached or generic ledger debt set.
    pub(crate) fn checkpoint_negative_cache_covered_by(
        &self,
        validated_original_uncertainty: &std::collections::BTreeSet<String>,
    ) -> bool {
        self.records.is_empty()
            && self.applied_tool_receipts.is_empty()
            && self.applied_background_receipts.is_empty()
            && self.open_children.is_empty()
            && self.failed_effect_paths.is_empty()
            && !self.observation_incomplete
            && self.has_unresolved_effects()
            && self
                .unresolved_obligations()
                .all(|key| validated_original_uncertainty.contains(key))
    }

    /// A checkpoint is a conservative cache of the log projection. Fill
    /// missing observations without replacing a later live projection, and
    /// allow the original log to reapply every receipt after this merge.
    pub(crate) fn restore_checkpoint_cache(
        &mut self,
        cached: &Self,
        original_cache_coverage_complete: bool,
    ) {
        let cached_has_evidence = cached.has_checkpoint_evidence();
        let mut records_changed = false;
        for record in &cached.records {
            if !self
                .records
                .iter()
                .any(|current| current.path == record.path)
            {
                self.records.push(record.clone());
                records_changed = true;
            }
        }
        for child in &cached.open_children {
            if !self
                .open_children
                .iter()
                .any(|current| current.task_id == child.task_id)
            {
                self.open_children.push(child.clone());
            }
        }
        self.observation_incomplete |= cached.observation_incomplete;
        let failed_before = self.failed_effect_paths.len();
        for (path, after) in &cached.failed_effect_paths {
            self.failed_effect_paths
                .entry(path.clone())
                .or_insert_with(|| after.clone());
        }
        self.unresolved_tool_effects
            .extend(cached.unresolved_obligations().cloned());
        self.started_absent
            .extend(cached.started_absent.iter().cloned());
        if cached_has_evidence && !original_cache_coverage_complete {
            self.unresolved_tool_effects
                .insert("tool_effect_cache_evidence_missing".into());
        }
        self.begin_receipt_replay();
        if records_changed || self.failed_effect_paths.len() != failed_before {
            self.rehash();
        }
    }

    pub(crate) fn has_checkpoint_evidence(&self) -> bool {
        !self.records.is_empty()
            || !self.failed_effect_paths.is_empty()
            || !self.open_children.is_empty()
            || self.has_unresolved_effects()
            || self.observation_incomplete
            || !self.applied_tool_receipts.is_empty()
            || !self.applied_background_receipts.is_empty()
    }

    pub(crate) fn has_uncertain_tool_invocations(&self) -> bool {
        self.unresolved_obligations()
            .any(|key| !key.starts_with("workspace-child:"))
    }

    pub(crate) fn has_unresolved_effects(&self) -> bool {
        !self.unresolved_tool_effects.is_empty() || !self.recorded_uncertainties.is_empty()
    }

    fn unresolved_obligations(&self) -> impl Iterator<Item = &String> {
        self.unresolved_tool_effects
            .union(&self.recorded_uncertainties)
    }

    /// A model turn advances the progress window. Only matching evidence can
    /// change the outstanding execution obligations.
    pub(crate) fn advance_tool_turn(&mut self, turn: u64) -> Option<TurnProgressDelta> {
        if turn > self.settled_turn_watermark {
            self.settled_turn_watermark = turn;
            return Some(self.take_turn_delta());
        }
        None
    }

    /// A full log projection must apply every typed event in log order. An
    /// eagerly observed foreground receipt must not hide a later replay step
    /// after an older background receipt first becomes visible locally.
    pub(crate) fn begin_receipt_replay(&mut self) {
        self.applied_tool_receipts.clear();
        self.applied_background_receipts.clear();
    }

    pub(crate) fn observe_tool_receipt(
        &mut self,
        tool: &str,
        result: &aster_effect::ToolExecutionResultV1,
    ) {
        if result.validate().is_err() {
            self.unresolved_tool_effects
                .insert("tool_effect_schema_unsupported".into());
            return;
        }
        let key = match result.identity.key() {
            Ok(key) => key,
            Err(_) => {
                self.unresolved_tool_effects
                    .insert("tool_effect_identity_mismatch".into());
                return;
            }
        };
        if !self.applied_tool_receipts.insert(key.clone()) {
            return;
        }
        let new_progress = self.progress_tool_receipts.insert(key.clone());
        if new_progress {
            self.turn_progress.receipts_applied += 1;
        }
        // Obligations are NOT discharged by an observed receipt: the pinned
        // invariants (future terminal never erases prepared debt; child debt
        // needs its exact committed terminal) own every discharge path.
        let mut failed_changed = false;
        let mut recorded_effects = 0u64;
        for change in &result.effects.changes {
            let mut change_recorded = false;
            if !crate::porcelain::is_harness_path(&change.path)
                && result.effects.completeness
                    == aster_effect::ToolObservationCompleteness::Complete
            {
                match result.outcome {
                    aster_effect::ToolExecutionOutcome::Failed
                        if !unchanged_file_identity(change.before.as_ref(), &change.after) =>
                    {
                        let inserted = self
                            .failed_effect_paths
                            .insert(change.path.clone(), change.after.clone())
                            .as_ref()
                            != Some(&change.after);
                        failed_changed |= inserted;
                        change_recorded |= inserted;
                    }
                    aster_effect::ToolExecutionOutcome::Succeeded
                        if self
                            .failed_effect_paths
                            .get(&change.path)
                            .is_some_and(|after| after != &change.after) =>
                    {
                        self.failed_effect_paths.remove(&change.path);
                        failed_changed = true;
                        change_recorded = true;
                    }
                    _ => {}
                }
            }
            change_recorded |= self.observe_receipt_path(
                tool,
                &change.path,
                change.before.as_ref(),
                &change.after,
            );
            if change_recorded {
                recorded_effects += 1;
            }
        }
        if new_progress && recorded_effects > 0 {
            self.turn_progress.effects_recorded += recorded_effects;
        }
        if failed_changed {
            self.rehash();
        }
        // A captured exit settles the invocation. An incomplete file list is
        // the run scan's problem, and a later complete scan replaces it.
        // Unknown has no exit to settle, so the identity stays.
        if result.outcome == aster_effect::ToolExecutionOutcome::Unknown {
            self.unresolved_tool_effects.insert(key);
        }
        self.unresolved_tool_effects.extend(
            result
                .effects
                .unresolved_external_operations
                .iter()
                .cloned(),
        );
    }

    /// Project byte-bound observations from an existing background terminal.
    /// Its immutable fact key supplies deduplication only; this cannot admit,
    /// execute or manufacture a tool invocation receipt.
    pub(crate) fn observe_background_receipt(
        &mut self,
        fact_key: &str,
        effects: &aster_effect::ToolEffectObservationV1,
    ) {
        if fact_key.trim().is_empty() {
            self.unresolved_tool_effects
                .insert("background-receipt-identity-missing".into());
            return;
        }
        if effects.validate().is_err() {
            self.unresolved_tool_effects
                .insert(format!("background-receipt-invalid:{fact_key}"));
            return;
        }
        if !self.applied_background_receipts.insert(fact_key.into()) {
            return;
        }
        for change in &effects.changes {
            let _ = self.observe_receipt_path(
                "background",
                &change.path,
                change.before.as_ref(),
                &change.after,
            );
        }
        // The caller validates the process terminal. File coverage belongs
        // to the run scan, just as it does for a captured foreground exit.
        self.unresolved_tool_effects
            .extend(effects.unresolved_external_operations.iter().cloned());
    }

    fn observe_receipt_path(
        &mut self,
        tool: &str,
        path: &str,
        before: Option<&aster_effect::ToolFileIdentityV1>,
        after: &aster_effect::ToolFileIdentityV1,
    ) -> bool {
        if path.is_empty() || crate::porcelain::is_harness_path(path) {
            return false;
        }
        // A stat delta may only be timestamp or sandbox ACL bookkeeping.
        // Identical typed states cannot introduce a new mutation, but must
        // still reconcile an earlier record for this path.
        if !self.legacy_accepted_receipts
            && unchanged_file_identity(before, after)
            && !self.records.iter().any(|record| record.path == path)
        {
            return false;
        }
        // A typed before of absence is the run's start for this path, unless
        // an earlier receipt already showed the path present.
        if before.is_some_and(|before| before.kind == aster_effect::ToolFileKind::Missing)
            && !self.records.iter().any(|record| {
                record.path == path
                    && record
                        .after_identity
                        .as_ref()
                        .is_some_and(|after| after.kind != aster_effect::ToolFileKind::Missing)
            })
        {
            self.started_absent.insert(path.to_string());
        }
        // Created in this run and absent again: the workspace matches the
        // start. A deletion of a file that was already there stays recorded.
        if after.kind == aster_effect::ToolFileKind::Missing
            && self.started_absent.contains(path)
            && !self.failed_effect_paths.contains_key(path)
        {
            let had = self.records.iter().any(|record| record.path == path);
            self.records.retain(|record| record.path != path);
            self.started_absent.remove(path);
            self.native_artifact_verifications.remove(path);
            self.nested_shell_verifications.remove(path);
            if had {
                self.rehash();
            }
            return false;
        }
        if self
            .native_artifact_verifications
            .get(path)
            .is_some_and(|proof| proof.tool != tool || &proof.identity != after)
        {
            self.native_artifact_verifications.remove(path);
        }
        // Whole-workspace observations overlap within a prepared batch. The
        // observer and invocation are provenance, not a new file state.
        if self
            .records
            .iter()
            .any(|record| record.path == path && record.after_identity.as_ref() == Some(after))
        {
            return false;
        }
        // An authoritative after-state supersedes older byte-only observations
        // for this exact path, including a stale content digest after deletion.
        self.records.retain(|record| record.path != path);
        self.records.push(MutationRecord {
            tool: tool.to_string(),
            path: path.to_string(),
            content_digest: after
                .content_digest
                .as_deref()
                .map(|digest| digest.strip_prefix("sha256:").unwrap_or(digest))
                .unwrap_or_default()
                .to_string(),
            after_identity: Some(after.clone()),
        });
        self.rehash();
        true
    }

    /// Record a workspace delta the tools did not publish. Paths already on
    /// the ledger are not added again, so a bound digest stays stable.
    pub fn observe_unseen_paths(&mut self, paths: &[String]) {
        let seen = self
            .records
            .iter()
            .map(|record| record.path.clone())
            .collect::<std::collections::HashSet<_>>();
        let accepted: Vec<String> = paths
            .iter()
            .map(|path| path.trim().trim_start_matches("./"))
            .filter(|path| !path.is_empty() && !seen.contains(*path))
            .filter(|path| {
                // Durable Aster control plane and VCS, plus ksandbox's own
                // runtime tree (`.kbox`), are not agent-owned mutations.
                *path != ".aster"
                    && !path.starts_with(".aster/")
                    && *path != ".kbox"
                    && !path.starts_with(".kbox/")
                    && *path != ".git"
                    && !path.starts_with(".git/")
            })
            .map(str::to_string)
            .collect();
        if accepted.is_empty() {
            return;
        }
        for path in accepted {
            self.records.push(MutationRecord {
                tool: "workspace".to_string(),
                path,
                content_digest: String::new(),
                after_identity: None,
            });
        }
        self.rehash();
    }

    fn record_child_paths(&mut self, task_id: &str, paths: &[String]) {
        self.open_children.retain(|child| child.task_id != task_id);
        for path in paths {
            self.push("task".to_string(), path, String::new());
        }
    }

    fn push(&mut self, tool: String, path: &str, content_digest: String) {
        if crate::porcelain::is_harness_path(path) {
            return;
        }
        let path = path.trim();
        if path.is_empty() {
            return;
        }
        self.native_artifact_verifications.remove(path);
        self.records.push(MutationRecord {
            tool,
            path: path.to_string(),
            content_digest,
            after_identity: None,
        });
        self.rehash();
    }

    pub(crate) fn record_native_artifact_verification(
        &mut self,
        tool: &str,
        proof: crate::tools::ToolArtifactVerification,
        expected: &aster_effect::ToolFileIdentityV1,
        workspace: &std::path::Path,
    ) {
        if proof.check.trim().is_empty()
            || proof.content_digest.len() != 64
            || !proof
                .content_digest
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
            || self.observation_incomplete
            || self.has_unresolved_effects()
        {
            return;
        }
        let observed = crate::porcelain::observe_path_effects(
            workspace,
            crate::porcelain::PathDelta {
                paths: vec![proof.file_path.clone()],
                incomplete: false,
                budget_exceeded: false,
                status_budget: false,
            },
        );
        let [change] = observed.changes.as_slice() else {
            return;
        };
        if observed.completeness != aster_effect::ToolObservationCompleteness::Complete
            || &change.after != expected
            || change.after.kind != aster_effect::ToolFileKind::File
            || change.after.content_digest.as_deref()
                != Some(format!("sha256:{}", proof.content_digest).as_str())
            || !self.records.iter().any(|record| {
                record.path == proof.file_path
                    && record.tool == tool
                    && record.after_identity.as_ref() == Some(&change.after)
            })
        {
            return;
        }
        self.native_artifact_verifications.insert(
            proof.file_path,
            NativeArtifactVerification {
                tool: tool.to_owned(),
                identity: change.after.clone(),
                check: proof.check,
            },
        );
    }

    pub(crate) fn native_artifact_verification_report(
        &self,
        workspace: &std::path::Path,
    ) -> Option<crate::verification::VerificationReport> {
        use crate::verification::{VerificationCheck, VerificationReport, VerificationStatus};
        if self.is_empty()
            || self.observation_incomplete
            || self.has_open_children()
            || self.has_unresolved_effects()
            || !self.observes_current_workspace(workspace)
        {
            return None;
        }
        let mut checks = Vec::new();
        for record in &self.records {
            let proof = self.native_artifact_verifications.get(&record.path)?;
            if record.after_identity.as_ref() != Some(&proof.identity) || record.tool != proof.tool
            {
                return None;
            }
            checks.push(
                VerificationCheck::required(
                    format!("artifact:{}", record.path),
                    "native_artifact",
                    &proof.check,
                )
                .with_status(VerificationStatus::Passed),
            );
        }
        Some(VerificationReport::new("native-artifacts", checks).with_effect_digest(self.digest()))
    }

    pub(crate) fn absorb_native_artifact_verifications(
        &mut self,
        observed: &Self,
        tool: &str,
        result: &aster_effect::ToolExecutionResultV1,
    ) {
        if tool == "bash" && result.effects.changes.is_empty() {
            self.directory_check.clone_from(&observed.directory_check);
        }
        for change in &result.effects.changes {
            let path = &change.path;
            let Some(proof) = observed.native_artifact_verifications.get(path) else {
                continue;
            };
            if proof.tool != tool {
                continue;
            }
            if self.records.iter().any(|record| {
                record.path == *path
                    && record.tool == proof.tool
                    && record.after_identity.as_ref() == Some(&proof.identity)
            }) {
                self.native_artifact_verifications
                    .insert(path.clone(), proof.clone());
            }
        }
    }

    pub(crate) fn observe_nested_artifact_effects(
        &mut self,
        tool: &str,
        effects: &aster_effect::ToolEffectObservationV1,
    ) {
        if effects.validate().is_err()
            || effects.completeness != aster_effect::ToolObservationCompleteness::Complete
            || !effects.unresolved_external_operations.is_empty()
            || self.records.len().saturating_add(effects.changes.len())
                > aster_effect::MAX_TOOL_EFFECT_PATHS
        {
            self.observation_incomplete = true;
            return;
        }
        for change in &effects.changes {
            self.observe_receipt_path(tool, &change.path, change.before.as_ref(), &change.after);
        }
    }

    pub(crate) fn begin_nested_mutation(&mut self) -> Option<u64> {
        let Some(active) = self.active_nested_mutations.checked_add(1) else {
            self.observation_incomplete = true;
            self.nested_shell_verifications.clear();
            return None;
        };
        let epoch = self.advance_nested_mutation_epoch()?;
        self.active_nested_mutations = active;
        Some(epoch)
    }

    pub(crate) fn finish_nested_mutation(&mut self, started: u64) -> Option<u64> {
        let exclusive = self.nested_mutation_epoch == started && self.active_nested_mutations == 1;
        let Some(active) = self.active_nested_mutations.checked_sub(1) else {
            self.observation_incomplete = true;
            self.nested_shell_verifications.clear();
            return None;
        };
        self.active_nested_mutations = active;
        let epoch = self.advance_nested_mutation_epoch()?;
        exclusive.then_some(epoch)
    }

    fn advance_nested_mutation_epoch(&mut self) -> Option<u64> {
        self.nested_shell_verifications.clear();
        let Some(epoch) = self.nested_mutation_epoch.checked_add(1) else {
            self.observation_incomplete = true;
            return None;
        };
        self.nested_mutation_epoch = epoch;
        Some(epoch)
    }

    pub(crate) fn nested_mutation_window_is_current(&self, epoch: u64) -> bool {
        epoch == self.nested_mutation_epoch && self.active_nested_mutations == 0
    }

    /// Only the governed native Bash lifecycle calls this with its actual
    /// result metadata. Script results and checkpoint metadata never do.
    pub(crate) fn record_nested_shell_verification(
        &mut self,
        command: &str,
        epoch: u64,
        workspace: &std::path::Path,
    ) {
        if !self.nested_mutation_window_is_current(epoch)
            || self.observation_incomplete
            || self.has_unresolved_effects()
            || command.len() > aster_effect::MAX_TOOL_EFFECT_CANONICAL_BYTES
        {
            return;
        }
        let checks = crate::verification::existence_checks(command);
        if checks.len() > aster_effect::MAX_TOOL_EFFECT_PATHS {
            return;
        }
        let checks = checks
            .into_iter()
            .filter_map(|check| {
                let path = std::path::Path::new(&check.path);
                let relative = if path.is_absolute() {
                    path.strip_prefix(workspace).ok()?
                } else {
                    path
                };
                let mut normalized = std::path::PathBuf::new();
                for component in relative.components() {
                    match component {
                        std::path::Component::Normal(part) => normalized.push(part),
                        std::path::Component::CurDir => {}
                        _ => return None,
                    }
                }
                let path = normalized.to_str()?.to_owned();
                (!path.is_empty()).then_some((path, check.segment))
            })
            .collect::<Vec<_>>();
        let observed = crate::porcelain::observe_path_effects(
            workspace,
            crate::porcelain::PathDelta {
                paths: checks.iter().map(|(path, _)| path.clone()).collect(),
                incomplete: false,
                budget_exceeded: false,
                status_budget: false,
            },
        );
        if observed.completeness != aster_effect::ToolObservationCompleteness::Complete {
            return;
        }
        let mut bytes = 0usize;
        for (path, command) in checks {
            let Some(change) = observed.changes.iter().find(|change| change.path == path) else {
                continue;
            };
            if change.after.kind != aster_effect::ToolFileKind::File
                || change
                    .after
                    .content_digest
                    .as_ref()
                    .is_none_or(String::is_empty)
            {
                continue;
            }
            bytes = bytes
                .saturating_add(path.len())
                .saturating_add(command.len())
                .saturating_add(256);
            if bytes > aster_effect::MAX_TOOL_EFFECT_CANONICAL_BYTES {
                self.nested_shell_verifications.clear();
                return;
            }
            self.nested_shell_verifications.insert(
                path,
                NestedShellVerification {
                    identity: change.after.clone(),
                    command,
                    scope_digest: self.digest.clone(),
                    epoch,
                },
            );
        }
    }

    pub(crate) fn nested_shell_verification_report(
        &self,
        workspace: &std::path::Path,
    ) -> Option<crate::verification::VerificationReport> {
        if self.is_empty()
            || self.observation_incomplete
            || self.has_open_children()
            || self.has_unresolved_effects()
            || self.active_nested_mutations != 0
            || self.nested_shell_verifications.is_empty()
            || !self.observes_current_workspace(workspace)
        {
            return None;
        }
        for (path, proof) in &self.nested_shell_verifications {
            if proof.epoch != self.nested_mutation_epoch
                || proof.scope_digest != self.digest
                || !self.records.iter().any(|record| {
                    record.path == *path && record.after_identity.as_ref() == Some(&proof.identity)
                })
            {
                continue;
            }
            let digest = proof
                .identity
                .content_digest
                .as_deref()?
                .strip_prefix("sha256:")?;
            if let Some(report) =
                crate::verification::host_report_for_verified_mutation_path_with_content(
                    &proof.command,
                    0,
                    &self.paths().map(str::to_owned).collect::<Vec<_>>(),
                    self.digest(),
                    Some((digest, digest)),
                )
            {
                return Some(report);
            }
        }
        None
    }

    /// Transfer live child checks only onto this caller's observed final bytes.
    pub(crate) fn absorb_nested_artifact_verifications(
        &mut self,
        child: &Self,
        tool: &str,
        effects: &aster_effect::ToolEffectObservationV1,
        allow_shell: bool,
    ) {
        if child.observation_incomplete || child.has_unresolved_effects() {
            return;
        }
        for change in &effects.changes {
            let Some(proof) = child.native_artifact_verifications.get(&change.path) else {
                continue;
            };
            if proof.identity == change.after
                && self.records.iter().any(|record| {
                    record.path == change.path
                        && record.tool == tool
                        && record.after_identity.as_ref() == Some(&proof.identity)
                })
            {
                self.native_artifact_verifications.insert(
                    change.path.clone(),
                    NativeArtifactVerification {
                        tool: tool.to_owned(),
                        ..proof.clone()
                    },
                );
            }
        }
        // A checker covers this exact settled child boundary, including no
        // new changes. Rebinding after a later or concurrent writer is refused.
        if !allow_shell
            || child.has_open_children()
            || child.active_nested_mutations != 0
            || effects.validate().is_err()
            || effects.completeness != aster_effect::ToolObservationCompleteness::Complete
            || !effects.unresolved_external_operations.is_empty()
            || effects
                .changes
                .iter()
                .filter(|change| !crate::porcelain::is_harness_path(&change.path))
                .any(|change| {
                    !child.records.iter().any(|record| {
                        record.path == change.path
                            && record.after_identity.as_ref() == Some(&change.after)
                    })
                })
        {
            return;
        }
        for (path, proof) in &child.nested_shell_verifications {
            if proof.epoch == child.nested_mutation_epoch && proof.scope_digest == child.digest {
                self.nested_shell_verifications.insert(
                    path.clone(),
                    NestedShellVerification {
                        scope_digest: self.digest.clone(),
                        epoch: self.nested_mutation_epoch,
                        ..proof.clone()
                    },
                );
            }
        }
    }

    fn rehash(&mut self) {
        self.records
            .sort_by(|left, right| left.path.cmp(&right.path).then(left.tool.cmp(&right.tool)));
        self.digest = effect_digest_with_failed_effects(&self.records, &self.failed_effect_paths);
    }
}

/// Fold settled background writers into this ledger before the gate runs.
/// A child that is still running is waited on. Cancellation leaves it open
/// so narrative success cannot hide the write.
pub async fn absorb_open_workspace_children(
    ledger: &mut MutationLedger,
    workspace: &std::path::Path,
    cancel: &tokio_util::sync::CancellationToken,
) -> bool {
    absorb_workspace_children_except(
        ledger,
        workspace,
        cancel,
        &std::collections::BTreeSet::new(),
    )
    .await
}

pub(crate) async fn absorb_workspace_children_except(
    ledger: &mut MutationLedger,
    workspace: &std::path::Path,
    cancel: &tokio_util::sync::CancellationToken,
    deferred: &std::collections::BTreeSet<String>,
) -> bool {
    let pending = ledger.open_children.to_vec();
    let mut incomplete = false;
    for child in pending {
        if deferred.contains(&child.task_id) {
            continue;
        }
        if let Some(paths) = crate::porcelain::take_settled_workspace_child(&child.task_id) {
            ledger.record_child_paths(&child.task_id, &paths);
            continue;
        }
        if crate::porcelain::workspace_child_pending(&child.task_id) {
            crate::porcelain::request_workspace_child_settlement(&child.task_id);
            if let Some(paths) =
                crate::porcelain::await_workspace_child(&child.task_id, workspace, cancel).await
            {
                ledger.record_child_paths(&child.task_id, &paths);
            }
            continue;
        }
        if child.nongit && child.porcelain.is_none() && child.head.is_none() {
            continue;
        }
        let observed = crate::porcelain::delta(
            workspace,
            crate::porcelain::snapshot_from_parts(
                child.porcelain.clone(),
                child.head.clone(),
                Vec::new(),
            ),
        )
        .await;
        if observed.incomplete {
            incomplete = true;
        }
        ledger.record_child_paths(&child.task_id, &observed.paths);
    }
    incomplete
}

fn record_changed_paths(ledger: &mut MutationLedger, tool: &str, metadata: &Value) {
    let Some(paths) = metadata.get("changed_paths").and_then(Value::as_array) else {
        return;
    };
    for path in paths {
        if let Some(path) = path.as_str() {
            ledger.push(tool.to_string(), path, content_digest(metadata));
        }
    }
}

fn record_nested_tool_effects(ledger: &mut MutationLedger, metadata: &Value) {
    for (name, nested) in nested_tool_calls(metadata) {
        ledger.observe_tool(name, 0, nested);
    }
}

/// Child tool effects published by a wrapper. Search hits also use `results`,
/// but they have no `exit_code` and no tool name, so they are not mutations.
pub(crate) fn nested_tool_calls(metadata: &Value) -> Vec<(&str, Option<&Value>)> {
    let mut calls = Vec::new();
    push_nested_calls(
        &mut calls,
        metadata.pointer("/program/tool_calls"),
        "tool_name",
    );
    push_nested_calls(&mut calls, metadata.get("results"), "tool");
    calls
}

fn push_nested_calls<'a>(
    out: &mut Vec<(&'a str, Option<&'a Value>)>,
    calls: Option<&'a Value>,
    name_key: &str,
) {
    let Some(calls) = calls.and_then(Value::as_array) else {
        return;
    };
    for call in calls {
        if call.get("success").and_then(Value::as_bool) != Some(true) {
            continue;
        }
        if call.get("exit_code").and_then(Value::as_i64) != Some(0) {
            continue;
        }
        let Some(name) = call.get(name_key).and_then(Value::as_str) else {
            continue;
        };
        if name.is_empty() {
            continue;
        }
        out.push((name, call.get("metadata")));
    }
}

fn content_digest(metadata: &Value) -> String {
    if let Some(after) = metadata.get("after").and_then(Value::as_str) {
        return crate::content_digest::sha256_hex(after.as_bytes());
    }
    crate::content_digest::sha256_hex(metadata.to_string().as_bytes())
}

fn effect_digest(records: &[MutationRecord]) -> String {
    if records.iter().any(|record| record.after_identity.is_some()) {
        let mut canonical = b"aster.code.workspace-effect-state.v1\0".to_vec();
        for record in records {
            match &record.after_identity {
                Some(after) => {
                    canonical.push(1);
                    append_effect_field(&mut canonical, record.path.as_bytes());
                    append_effect_field(&mut canonical, after.kind.as_str().as_bytes());
                    match after.mode {
                        Some(mode) => {
                            canonical.push(1);
                            canonical.extend_from_slice(&mode.to_be_bytes());
                        }
                        None => canonical.push(0),
                    }
                    match &after.content_digest {
                        Some(digest) => {
                            canonical.push(1);
                            append_effect_field(&mut canonical, digest.as_bytes());
                        }
                        None => canonical.push(0),
                    }
                }
                None => {
                    canonical.push(0);
                    append_effect_field(&mut canonical, record.path.as_bytes());
                    append_effect_field(&mut canonical, record.tool.as_bytes());
                    append_effect_field(&mut canonical, record.content_digest.as_bytes());
                }
            }
        }
        return crate::content_digest::sha256_hex(canonical);
    }
    // Legacy checkpoints retain their original digest until typed state is
    // observed; absent fields do not invent a stronger historical identity.
    let canonical = records
        .iter()
        .map(|record| format!("{}|{}|{}", record.tool, record.path, record.content_digest))
        .collect::<Vec<_>>()
        .join("\n");
    crate::content_digest::sha256_hex(canonical.as_bytes())
}

fn effect_digest_with_failed_effects(
    records: &[MutationRecord],
    failed: &std::collections::BTreeMap<String, aster_effect::ToolFileIdentityV1>,
) -> String {
    let current = effect_digest(records);
    if failed.is_empty() {
        return current;
    }
    let mut canonical = b"aster.code.failed-effect-state.v1\0".to_vec();
    append_effect_field(&mut canonical, current.as_bytes());
    for (path, after) in failed {
        append_effect_field(&mut canonical, path.as_bytes());
        append_effect_field(&mut canonical, after.kind.as_str().as_bytes());
        match after.mode {
            Some(mode) => {
                canonical.push(1);
                canonical.extend_from_slice(&mode.to_be_bytes());
            }
            None => canonical.push(0),
        }
        match &after.content_digest {
            Some(digest) => {
                canonical.push(1);
                append_effect_field(&mut canonical, digest.as_bytes());
            }
            None => canonical.push(0),
        }
    }
    crate::content_digest::sha256_hex(canonical)
}

fn append_effect_field(canonical: &mut Vec<u8>, field: &[u8]) {
    canonical.extend_from_slice(field.len().to_string().as_bytes());
    canonical.push(b':');
    canonical.extend_from_slice(field);
}

fn unchanged_file_identity(
    before: Option<&aster_effect::ToolFileIdentityV1>,
    after: &aster_effect::ToolFileIdentityV1,
) -> bool {
    use aster_effect::ToolFileKind;
    before == Some(after)
        && match after.kind {
            ToolFileKind::Missing | ToolFileKind::Directory => true,
            ToolFileKind::File | ToolFileKind::Symlink => after.content_digest.is_some(),
            ToolFileKind::Unknown => false,
        }
}

#[cfg(test)]
mod receipt_tests;

#[cfg(test)]
mod progress_delta_tests;
mod receipt_restore_tests;

#[cfg(test)]
mod background_receipt_tests;

#[cfg(test)]
mod unchanged_receipt_tests;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CompletionGate {
    Allow(CompletionTerminal),
    /// Ask the model once more, naming the missing evidence. Not a success.
    Continue {
        message: String,
    },
    /// Do not return `AgentResult` success.
    Incomplete {
        message: String,
    },
}

/// A text-only reply left an earlier turn's mutation verification outstanding.
#[derive(Debug, thiserror::Error)]
#[error(transparent)]
pub(crate) struct PriorVerificationPending(pub(crate) UnverifiedMutation);

#[derive(Debug, thiserror::Error)]
#[error("{message}")]
pub(crate) struct UnverifiedMutation {
    pub(crate) digest: String,
    pub(crate) message: String,
    pub(crate) host_contract_guidance: Option<String>,
}

impl UnverifiedMutation {
    pub(crate) fn model_context(&self, bash_refused: bool) -> String {
        if !bash_refused {
            return format_model_verification_context(&self.message);
        }
        let mut context = format!(
            "[host verification state]\nWorkspace verification still pending for {}. Use an authorized alternative that proves the current changes, if available. Otherwise report the original refusal and leave verification pending.",
            self.digest
        );
        if let Some(guidance) = &self.host_contract_guidance {
            context.push_str("\nHost contract diagnostic data: ");
            context.push_str(&Value::String(guidance.clone()).to_string());
        }
        context
    }
}

/// Recovery requires evidence for these exact invocations in the same session.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize, thiserror::Error)]
#[error("tool_effect_unresolved: {count} invocation obligation(s) require identity-bound reconciliation; local scans, final text, and ordinary waivers cannot discharge them.", count = .obligation_ids.len())]
pub struct ToolEffectUnresolved {
    pub obligation_ids: Vec<String>,
}

impl ToolEffectUnresolved {
    pub fn from_ledger(ledger: &MutationLedger) -> Option<Self> {
        ledger.has_unresolved_effects().then(|| Self {
            obligation_ids: ledger.unresolved_obligations().cloned().collect(),
        })
    }
}

pub fn decide_completion(
    ledger: &MutationLedger,
    reports: &[VerificationReport],
    waivers: &[CompletionWaiverV1],
    allow_continuation: bool,
) -> CompletionGate {
    decide_with_observations(ledger, reports, waivers, allow_continuation, &[])
}

pub fn decide_with_observations(
    ledger: &MutationLedger,
    reports: &[VerificationReport],
    waivers: &[CompletionWaiverV1],
    allow_continuation: bool,
    observations: &[crate::external_observation::ExternalObservationV1],
) -> CompletionGate {
    decide_with_contracts(
        ledger,
        reports,
        waivers,
        allow_continuation,
        observations,
        &[],
    )
}

#[allow(dead_code)] // used by strict contract paths and tests
pub(crate) fn decide_with_contracts(
    ledger: &MutationLedger,
    reports: &[VerificationReport],
    waivers: &[CompletionWaiverV1],
    allow_continuation: bool,
    observations: &[crate::external_observation::ExternalObservationV1],
    contracts: &[crate::verification::VerificationContractV1],
) -> CompletionGate {
    decide_with_policy(
        ledger,
        reports,
        waivers,
        allow_continuation,
        observations,
        contracts,
        CompletionPolicy::ContractEnforced,
    )
}

pub(crate) fn decide_with_policy(
    ledger: &MutationLedger,
    reports: &[VerificationReport],
    waivers: &[CompletionWaiverV1],
    allow_continuation: bool,
    observations: &[crate::external_observation::ExternalObservationV1],
    contracts: &[crate::verification::VerificationContractV1],
    policy: CompletionPolicy,
) -> CompletionGate {
    evaluate_with_policy(
        ledger,
        reports,
        waivers,
        allow_continuation,
        observations,
        contracts,
        policy,
    )
    .unwrap_or_else(|error| CompletionGate::Incomplete {
        message: error.message,
    })
}

#[allow(dead_code)] // used by strict contract paths and tests
pub(crate) fn evaluate_with_contracts(
    ledger: &MutationLedger,
    reports: &[VerificationReport],
    waivers: &[CompletionWaiverV1],
    allow_continuation: bool,
    observations: &[crate::external_observation::ExternalObservationV1],
    contracts: &[crate::verification::VerificationContractV1],
) -> Result<CompletionGate, UnverifiedMutation> {
    evaluate_with_policy(
        ledger,
        reports,
        waivers,
        allow_continuation,
        observations,
        contracts,
        CompletionPolicy::ContractEnforced,
    )
}

pub(crate) fn evaluate_with_policy(
    ledger: &MutationLedger,
    reports: &[VerificationReport],
    waivers: &[CompletionWaiverV1],
    allow_continuation: bool,
    observations: &[crate::external_observation::ExternalObservationV1],
    contracts: &[crate::verification::VerificationContractV1],
    policy: CompletionPolicy,
) -> Result<CompletionGate, UnverifiedMutation> {
    if let Some(error) = ToolEffectUnresolved::from_ledger(ledger) {
        return Ok(CompletionGate::Incomplete {
            message: error.to_string(),
        });
    }
    let open = crate::external_observation::still_open(observations, waivers, ledger.digest());
    if crate::external_observation::blocks_success(&open) {
        let digest = open
            .iter()
            .map(|observation| observation.digest.as_str())
            .collect::<Vec<_>>()
            .join(",");
        let message = format!(
            "completion gate: external observation {digest} still requires a workspace change. A final answer does not clear it. Bind a newer observation of the same subject or a host waiver for the observation digest."
        );
        return Ok(if allow_continuation {
            CompletionGate::Continue { message }
        } else {
            CompletionGate::Incomplete { message }
        });
    }
    if ledger.has_open_children() {
        let ids = ledger
            .open_children
            .iter()
            .map(|child| child.task_id.as_str())
            .collect::<Vec<_>>()
            .join(",");
        let message = format!(
            "completion gate: background workspace task {ids} has not been observed. A final answer does not observe its writes."
        );
        return Ok(CompletionGate::Incomplete { message });
    }
    if ledger.observation_incomplete() {
        return Ok(CompletionGate::Incomplete {
            message: "completion gate: workspace observation is incomplete, so this digest is not the effect. A final answer, a waiver, or a verification of a partial list does not close it.".to_string(),
        });
    }
    if ledger.is_empty() {
        return Ok(CompletionGate::Allow(CompletionTerminal::Narrative));
    }
    let deliverable_paths = ledger_deliverable_paths(ledger, contracts);
    if deliverable_paths.is_empty() {
        return Ok(CompletionGate::Allow(CompletionTerminal::Narrative));
    }
    let digest = ledger.digest().to_string();
    if waivers.iter().any(|waiver| waiver.effect_digest == digest) {
        return Ok(CompletionGate::Allow(CompletionTerminal::Waived {
            effect_digest: digest,
        }));
    }
    if reports
        .iter()
        .any(|report| report_binds_pass(report, &digest))
    {
        return Ok(CompletionGate::Allow(CompletionTerminal::Verified {
            effect_digest: digest,
        }));
    }
    if policy == CompletionPolicy::Advisory && contracts.is_empty() {
        return Ok(CompletionGate::Allow(CompletionTerminal::Unverified {
            effect_digest: digest,
        }));
    }
    let paths = mutation_paths_for_gate(ledger);
    let host_contract_guidance =
        (!contracts.is_empty()).then(|| host_contract_next_step(ledger, contracts));
    let next = host_contract_guidance
        .clone()
        .unwrap_or_else(|| unbound_mutation_next_step(ledger));
    let message = format!(
        "{UNBOUND_MUTATION_GATE}{digest}{paths} has no bound Passed verification and no host waiver. Assistant text does not count. The host binds verification evidence. Never write effect_digest or a verification report into the workspace to satisfy this gate. Use a read-only check that proves the change. If the same check leaves verification pending, report the missing evidence instead of repeating cleanup or existence checks.{next}"
    );
    // A host waiver is not model-grantable, and editor-authored reports are
    // rejected. Built-in bash may bind a digest only when an existence check
    // matches a mutated path *and* on-disk content matches the ledger digest.
    // The optional verifier turn already ran or was skipped before this
    // decision. Spending the one continuation here cannot close the gate; it
    // only invites another tool call. An open external observation still
    // continues, because a workspace write can satisfy that subject.
    Err(UnverifiedMutation {
        digest,
        message,
        host_contract_guidance,
    })
}

const UNBOUND_MUTATION_GATE: &str = "completion gate: workspace mutation ";

fn ledger_deliverable_paths<'a>(
    ledger: &'a MutationLedger,
    contracts: &[crate::verification::VerificationContractV1],
) -> Vec<&'a str> {
    let valid_contracts: Vec<_> = contracts
        .iter()
        .filter(|contract| contract.validate().is_ok())
        .collect();
    ledger
        .paths()
        .filter(|path| {
            let covered_deliverable = valid_contracts.iter().any(|contract| {
                contract
                    .covers
                    .iter()
                    .any(|cover| crate::verification::contract_covers_path(cover, path))
            });
            if covered_deliverable {
                return true;
            }
            let declared_transient = valid_contracts.iter().any(|contract| {
                contract
                    .transient_artifacts
                    .iter()
                    .any(|pattern| crate::verification::transient_artifact_matches(pattern, path))
            });
            !declared_transient
        })
        .collect()
}

fn host_contract_next_step(
    ledger: &MutationLedger,
    contracts: &[crate::verification::VerificationContractV1],
) -> String {
    let deliverable_paths = ledger_deliverable_paths(ledger, contracts);
    let applicable: Vec<_> = contracts
        .iter()
        .filter(|contract| {
            contract.validate().is_ok()
                && !deliverable_paths.is_empty()
                && deliverable_paths.iter().all(|path| {
                    contract
                        .covers
                        .iter()
                        .any(|pattern| crate::verification::contract_covers_path(pattern, path))
                })
        })
        .map(|contract| {
            serde_json::json!({
                "id": contract.id,
                "command": contract.command.trim(),
                "covers": contract.covers
            })
        })
        .collect();
    if applicable.is_empty() {
        return " No admitted host contract covers every current mutation. Restore out-of-scope changes or ask the host to revise its contract; do not invent a checker or waiver.".into();
    }
    format!(
        " Next step: use an admitted command as the entire bash command, unchanged. Run cleanup or status printing in a separate call; added prefixes, suffixes, redirects or pipes do not inherit verification. Admitted exact commands covering current changes (host data, not execution permission): {}",
        Value::Array(applicable)
    )
}

/// The mutation digest named by an unbound-mutation gate message from
/// [`decide_with_observations`]. A host that answers the gate with its own
/// check reads the digest back through this function, not a matcher of its own.
pub fn unbound_mutation_digest(message: &str) -> Option<&str> {
    let start = message.find(UNBOUND_MUTATION_GATE)? + UNBOUND_MUTATION_GATE.len();
    let digest = message[start..].split(' ').next()?;
    (!digest.is_empty()).then_some(digest)
}

/// The step the model can take itself. Built-in `bash` binds the digest when it
/// exits 0 and a `test -f` segment names a changed file whose bytes the ledger
/// recorded. Without such a file only a declared suite or a host waiver binds.
fn unbound_mutation_next_step(ledger: &MutationLedger) -> String {
    let Some(path) = ledger
        .records
        .iter()
        .filter(|record| {
            !record.content_digest.is_empty()
                && record
                    .after_identity
                    .as_ref()
                    .is_none_or(|after| after.kind == aster_effect::ToolFileKind::File)
        })
        .map(|record| record.path.as_str())
        .min()
    else {
        return String::new();
    };
    format!(
        " Next step: run one `bash` command that exits 0 and includes `test -f {path}` with the check that proves the change, for example `test -f {path} && <test command>`.",
        path = shell_words::quote(path),
    )
}

/// A few ledger paths, so a failed turn names what changed. The digest stays
/// the identity a report or waiver has to match.
fn mutation_paths_for_gate(ledger: &MutationLedger) -> String {
    let mut paths = ledger.paths().collect::<Vec<_>>();
    paths.sort_unstable();
    paths.dedup();
    if paths.is_empty() {
        return String::new();
    }
    const SHOWN: usize = 4;
    let body = if paths.len() <= SHOWN {
        paths.join(", ")
    } else {
        format!(
            "{}, and {} more",
            paths[..SHOWN].join(", "),
            paths.len() - SHOWN
        )
    };
    format!(" ({body})")
}

fn report_binds_pass(report: &VerificationReport, digest: &str) -> bool {
    if report.effect_digest.as_deref() != Some(digest) {
        return false;
    }
    let required: Vec<_> = report
        .checks
        .iter()
        .filter(|check| check.required)
        .collect();
    if required.is_empty() {
        return false;
    }
    required
        .iter()
        .all(|check| check.status == VerificationStatus::Passed)
        && report.status == VerificationStatus::Passed
}

/// Model-visible observation attached after a mutation. Never a verification pass.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MutationObservationV1 {
    pub schema: String,
    pub path: String,
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub items: Vec<String>,
}

impl MutationObservationV1 {
    pub fn unavailable(path: impl Into<String>) -> Self {
        Self {
            schema: MUTATION_OBSERVATION_SCHEMA.to_string(),
            path: path.into(),
            status: "unavailable".to_string(),
            workspace_revision: None,
            items: Vec::new(),
        }
    }

    pub fn unavailable_with_reason(path: impl Into<String>, reason: impl Into<String>) -> Self {
        Self {
            schema: MUTATION_OBSERVATION_SCHEMA.to_string(),
            path: path.into(),
            status: "unavailable".to_string(),
            workspace_revision: None,
            items: vec![reason.into()],
        }
    }

    pub fn persisted(path: impl Into<String>) -> Self {
        Self {
            schema: MUTATION_OBSERVATION_SCHEMA.to_string(),
            path: path.into(),
            status: "persisted".to_string(),
            workspace_revision: None,
            items: Vec::new(),
        }
    }

    pub fn absent(path: impl Into<String>) -> Self {
        Self {
            schema: MUTATION_OBSERVATION_SCHEMA.to_string(),
            path: path.into(),
            status: "absent".to_string(),
            workspace_revision: None,
            items: Vec::new(),
        }
    }

    pub fn stale(path: impl Into<String>, workspace_revision: Option<u64>) -> Self {
        Self {
            schema: MUTATION_OBSERVATION_SCHEMA.to_string(),
            path: path.into(),
            status: "stale".to_string(),
            workspace_revision,
            items: Vec::new(),
        }
    }

    pub fn diagnostics(
        path: impl Into<String>,
        workspace_revision: Option<u64>,
        items: Vec<String>,
    ) -> Self {
        Self {
            schema: MUTATION_OBSERVATION_SCHEMA.to_string(),
            path: path.into(),
            status: "diagnostics".to_string(),
            workspace_revision,
            items,
        }
    }

    pub fn render(&self) -> String {
        let items = if self.items.is_empty() {
            String::new()
        } else {
            format!(" items={}", self.items.join(" | "))
        };
        format!(
            "[mutation observation] path={} status={}{items}",
            self.path, self.status
        )
    }
}

/// Build the observation attached to a mutation. A stale snapshot drops
/// diagnostic items so a previous revision cannot be presented as current.
pub fn observation_from_diagnostics(
    path: &str,
    revision: Option<u64>,
    stale: bool,
    items: Vec<String>,
) -> MutationObservationV1 {
    if stale {
        return MutationObservationV1::stale(path, revision);
    }
    MutationObservationV1::diagnostics(path, revision, items)
}

/// Tool-result text the next model call sees. This is the observation
/// attachment; it is not a `code_diagnostics` tool invocation.
pub fn model_visible_observation(output: &str, observation: &MutationObservationV1) -> String {
    let rendered = observation.render();
    if output.contains("[mutation observation]") {
        output.to_string()
    } else if output.is_empty() {
        rendered
    } else {
        format!("{output}\n{rendered}")
    }
}

pub(crate) fn model_verification_context(gate: CompletionGate) -> Option<String> {
    let CompletionGate::Incomplete { message } = gate else {
        return None;
    };
    if !message.starts_with(UNBOUND_MUTATION_GATE) {
        return None;
    }
    unbound_mutation_digest(&message)?;
    Some(format_model_verification_context(&message))
}

fn format_model_verification_context(message: &str) -> String {
    let diagnostic = serde_json::Value::String(message.to_owned());
    format!(
        "[host verification state]\nWorkspace verification incomplete (exit 0 alone does not bind current changes). Run an admitted verification check unchanged after the last edit using exposed tools; keep cleanup/status separate; do not repeat completed edits. Grants no permission/waiver. Diagnostic data:\n{diagnostic}"
    )
}

pub fn attach_observation(metadata: &mut Option<Value>, observation: &MutationObservationV1) {
    let value = serde_json::to_value(observation).unwrap_or(Value::Null);
    match metadata {
        Some(Value::Object(map)) => {
            map.insert("mutation_observation".to_string(), value);
        }
        Some(other) => {
            *metadata = Some(serde_json::json!({
                "previous": other,
                "mutation_observation": value,
            }));
        }
        None => {
            *metadata = Some(serde_json::json!({ "mutation_observation": value }));
        }
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod shell_diagnostic_tests;

#[cfg(test)]
mod directory_receipt_tests;
