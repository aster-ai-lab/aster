//! Turn, steer, run-control, and checkpoint facts appended to the session log.

use super::*;

/// The fact appended when a run's completion gate Allows. Mutating tool
/// results after the last marker belong to runs that never settled
/// accountable — an interrupted or gate-refused run — and the next send's
/// gate inherits them (see the internal `replay_unsettled_mutations` fold).
pub const TURN_COMPLETE_FACT_KIND: &str = "turn.complete";

/// This run's thread, read through the run's own log handle.
pub(super) fn surface_thread_facts(
    surface: &SessionSurface,
) -> Result<Vec<aster_effect::Fact>, ActorError> {
    surface_fact_log(surface)?.read(&thread_for_session(&surface.session_id))
}

pub(super) fn surface_fact_log(surface: &SessionSurface) -> Result<Arc<FileLog>, ActorError> {
    let mut shared = surface
        .fact_log
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some(log) = shared.as_ref() {
        return Ok(Arc::clone(log));
    }
    let workspace = &surface.agent.tool_context_handle().workspace;
    let log = Arc::new(FileLog::open(crate::session_folder::effect_log_dir(
        workspace,
        &surface.session_id,
    ))?);
    *shared = Some(Arc::clone(&log));
    Ok(log)
}

/// Mark exactly which committed receipts an accountable settlement covers.
/// Failure to retain this boundary refuses success rather than inventing it.
pub(crate) fn append_turn_complete_fact(
    surface: &SessionSurface,
    terminal: &crate::harness_loop::CompletionTerminal,
    forced_stop: Option<crate::harness_loop::ForcedStop>,
) -> Result<(), ActorError> {
    retain_turn_completion(surface, terminal, forced_stop, false)
}

/// The original child can close its effect ledger after a controlled error
/// when completed observations show no effects. Its task result remains failed.
pub(crate) fn retain_failed_child_effect_closure(
    surface: &SessionSurface,
) -> Result<(), ActorError> {
    let ledger = surface
        .ledger
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if !matches!(
        surface.agent.evaluate_fact_completion_gate(&ledger, &[]),
        Ok(crate::harness_loop::CompletionGate::Allow(
            crate::harness_loop::CompletionTerminal::Narrative
        ))
    ) {
        return Ok(());
    }
    drop(ledger);
    retain_turn_completion(
        surface,
        &crate::harness_loop::CompletionTerminal::Narrative,
        None,
        true,
    )
}

fn retain_turn_completion(
    surface: &SessionSurface,
    terminal: &crate::harness_loop::CompletionTerminal,
    forced_stop: Option<crate::harness_loop::ForcedStop>,
    failed_child: bool,
) -> Result<(), ActorError> {
    let log = surface_fact_log(surface)?;
    let thread = thread_for_session(&surface.session_id);
    let (facts, freeze) = log.read_freeze(&thread)?;
    let debt = receipts::fold_debt(&facts);
    if failed_child
        && (!facts.iter().any(|fact| fact.kind == "user.message")
            || debt.integrity_invalid
            || !debt.paths.is_empty()
            || !debt.unresolved.is_empty()
            || debt
                .results
                .iter()
                .map(|(_, result)| &result.effects)
                .chain(debt.background_results.iter().map(|(_, effects)| effects))
                .any(|effects| {
                    effects.completeness != aster_effect::ToolObservationCompleteness::Complete
                        || !effects.changes.is_empty()
                        || !effects.unresolved_external_operations.is_empty()
                }))
    {
        return Ok(());
    }
    if !debt.unresolved.is_empty() {
        return Err(ActorError::Schema(
            "tool_effect_unresolved: settlement cannot cover unknown invocations".into(),
        ));
    }
    let receipt_keys = debt
        .results
        .iter()
        .map(|(_, result)| result.identity.key())
        .collect::<Result<Vec<_>, _>>()?;
    let (label, digest) = match terminal {
        crate::harness_loop::CompletionTerminal::Narrative => ("narrative", None),
        crate::harness_loop::CompletionTerminal::Waived { effect_digest } => {
            ("waived", Some(effect_digest.clone()))
        }
        crate::harness_loop::CompletionTerminal::Verified { effect_digest } => {
            ("verified", Some(effect_digest.clone()))
        }
        crate::harness_loop::CompletionTerminal::Unverified { effect_digest } => {
            ("unverified", Some(effect_digest.clone()))
        }
        // Step closures did not share one effect digest; the run still
        // closed with every step bound, so the bookkeeping is settled.
        crate::harness_loop::CompletionTerminal::Distinct => ("distinct", None),
    };
    let mut payload = serde_json::json!({
        "terminal": label,
        "effect_digest": digest,
        "forced_stop": forced_stop.map(crate::harness_loop::ForcedStop::as_str),
        "receipt_keys": receipt_keys,
        "background_receipt_keys": facts.iter().filter(|fact| (fact.kind == "background.output" && fact.payload["event"] == "exited") || fact.kind == "subagent.settled")
            .map(|fact| fact.key.clone()).collect::<Vec<_>>(),
        // log_cut keeps TranscriptSourceCut shape; byte_len is the freeze oracle.
        "log_cut": { "seq": freeze.cut.seq, "digest": freeze.cut.digest },
        "log_byte_len": freeze.byte_len,
    });
    if failed_child {
        payload["child_execution_failed"] = true.into();
    }
    log.append(
        &thread,
        &[NewFact {
            kind: TURN_COMPLETE_FACT_KIND.into(),
            key: format!("turn-complete:{}:{}", freeze.cut.seq, freeze.cut.digest),
            payload,
        }],
        None,
    )?;
    Ok(())
}

/// A parent answer can yield while exact Session-owned children remain unsettled.
/// This marker covers no receipts and grants no Goal or mutation settlement.
pub(crate) fn append_turn_yielded_fact(
    surface: &SessionSurface,
    deferred: &std::collections::BTreeSet<String>,
) -> Result<(), ActorError> {
    let log = surface_fact_log(surface)?;
    let thread = thread_for_session(&surface.session_id);
    let _writer = log.try_writer_fence()?;
    let (facts, freeze) = log.read_freeze(&thread)?;
    let debt = receipts::fold_debt(&facts);
    if debt.unresolved.iter().any(|key| {
        !deferred
            .iter()
            .any(|id| key == &format!("workspace-child:{id}"))
    }) {
        return Err(ActorError::Schema(
            "tool_effect_unresolved: parent answer cannot cover other unknown invocations".into(),
        ));
    }
    log.append(
        &thread,
        &[NewFact {
            kind: "turn.yielded".into(),
            key: format!("turn-yielded:{}", freeze.cut.seq),
            payload: serde_json::json!({
                "pending_children": deferred,
                "run_id": surface.run_id,
                "log_cut": { "seq": freeze.cut.seq, "digest": freeze.cut.digest },
                "log_byte_len": freeze.byte_len,
            }),
        }],
        None,
    )?;
    Ok(())
}

/// Restore workspace changes and uncertain invocations from the actor log.
/// Explicit receipt identities bound verified changes; a marker or checkpoint
/// cannot forgive missing terminals, incomplete observation or external debt.
/// Legacy unsettled evidence remains unknown rather than gaining invented
/// byte identities from the current filesystem.
pub(crate) fn unsettled_mutation_paths(facts: &[aster_effect::Fact]) -> Vec<String> {
    receipts::fold_debt(facts).paths
}

pub(crate) fn has_unsettled_effects(facts: &[aster_effect::Fact]) -> bool {
    let debt = receipts::fold_debt(facts);
    !debt.paths.is_empty() || !debt.unresolved.is_empty()
}

/// True when the fact log still has unknown or unsettled tool execution
/// outcomes (missing terminal receipts, `Unknown` outcomes, open workspace
/// children, unproved recovery provenance, or receipt integrity violations).
///
/// Known settled workspace mutations whose turn has not yet reached
/// `turn.complete` remain unsettled mutation debt (`has_unsettled_effects`),
/// but do not make a slice's execution outcome unknown.
pub(crate) fn has_unknown_tool_outcomes(facts: &[aster_effect::Fact]) -> bool {
    let debt = receipts::fold_debt(facts);
    debt.integrity_invalid || !debt.unresolved.is_empty()
}

/// Aggregate causal workspace effects directly from a delegated child run's
/// durable fact log so external edits during child LLM waits are never
/// misattributed to a read-only specialty subagent.
pub(crate) fn collect_child_effects_from_log(
    workspace: &Path,
    child_session_id: &str,
) -> aster_effect::ToolEffectObservationV1 {
    let effect_dir = match crate::session_folder::child_effect_log_dir(workspace, child_session_id)
    {
        Ok(dir) => dir,
        Err(_) => {
            return aster_effect::ToolEffectObservationV1::incomplete(
                "tool_effect_observation_incomplete: invalid child effect log directory",
            );
        }
    };
    let log = match aster_effect::FileLog::open(&effect_dir) {
        Ok(log) => log,
        Err(_) => {
            return aster_effect::ToolEffectObservationV1::incomplete(
                "tool_effect_observation_incomplete: unable to open child effect log",
            );
        }
    };
    let thread = thread_for_session(child_session_id);
    let facts = match log.read(&thread) {
        Ok(facts) => facts,
        Err(_) => {
            return aster_effect::ToolEffectObservationV1::incomplete(
                "tool_effect_observation_incomplete: unable to read child effect log",
            );
        }
    };
    let debt = receipts::fold_cache_evidence(&facts);
    let mut per_path = std::collections::BTreeMap::<String, aster_effect::ToolPathChangeV1>::new();
    let mut incomplete = debt.integrity_invalid;
    let mut budget_exceeded = false;
    let mut unresolved: Vec<String> = debt.unresolved.into_iter().collect();

    let mut absorb = |effects: &aster_effect::ToolEffectObservationV1| {
        if effects.completeness != aster_effect::ToolObservationCompleteness::Complete {
            if effects.budget_exceeded {
                budget_exceeded = true;
            } else {
                incomplete = true;
            }
        }
        for op in &effects.unresolved_external_operations {
            if debt.settled_workspace_children.contains(op)
                || debt.reconciled_obligations.contains(op)
            {
                continue;
            }
            if !unresolved.contains(op) {
                unresolved.push(op.clone());
            }
        }
        for change in &effects.changes {
            if crate::porcelain::is_harness_path(&change.path) {
                continue;
            }
            per_path
                .entry(change.path.clone())
                .and_modify(|existing| {
                    existing.after = change.after.clone();
                })
                .or_insert_with(|| change.clone());
        }
    };

    for projection in &debt.projection_order {
        match *projection {
            receipts::ReceiptProjection::Tool(index) => {
                if let Some((_, result)) = debt.results.get(index) {
                    absorb(&result.effects);
                }
            }
            receipts::ReceiptProjection::Background(index) => {
                if let Some((_, effects)) = debt.background_results.get(index) {
                    absorb(effects);
                }
            }
        }
    }

    finalize_child_effect_observation(per_path, incomplete, budget_exceeded, unresolved)
}

/// Merge causal effect observations across branches of a parallel fan-out.
pub(crate) fn merge_child_effect_observations(
    observations: Vec<aster_effect::ToolEffectObservationV1>,
) -> aster_effect::ToolEffectObservationV1 {
    let mut per_path = std::collections::BTreeMap::<String, aster_effect::ToolPathChangeV1>::new();
    let mut incomplete = false;
    let mut budget_exceeded = false;
    let mut unresolved = Vec::new();
    for effects in observations {
        if effects.completeness != aster_effect::ToolObservationCompleteness::Complete {
            if effects.budget_exceeded {
                budget_exceeded = true;
            } else {
                incomplete = true;
            }
        }
        for op in effects.unresolved_external_operations {
            if !unresolved.contains(&op) {
                unresolved.push(op);
            }
        }
        for change in effects.changes {
            if crate::porcelain::is_harness_path(&change.path) {
                continue;
            }
            per_path
                .entry(change.path.clone())
                .and_modify(|existing| {
                    existing.after = change.after.clone();
                })
                .or_insert(change);
        }
    }
    finalize_child_effect_observation(per_path, incomplete, budget_exceeded, unresolved)
}

fn finalize_child_effect_observation(
    per_path: std::collections::BTreeMap<String, aster_effect::ToolPathChangeV1>,
    incomplete: bool,
    budget_exceeded: bool,
    unresolved: Vec<String>,
) -> aster_effect::ToolEffectObservationV1 {
    let changes: Vec<aster_effect::ToolPathChangeV1> = per_path.into_values().collect();
    if incomplete || !unresolved.is_empty() {
        let mut effects = aster_effect::ToolEffectObservationV1::incomplete(
            "tool_effect_observation_incomplete: delegated child had incomplete or unresolved effects",
        );
        effects.changes = changes;
        effects.unresolved_external_operations = unresolved;
        if effects.exceeds_canonical_bound() || effects.validate().is_err() {
            let mut fallback = aster_effect::ToolEffectObservationV1::incomplete(
                "tool_effect_observation_incomplete: delegated child effect bound exceeded",
            );
            fallback.unresolved_external_operations = effects.unresolved_external_operations;
            return if fallback.validate().is_ok() {
                fallback
            } else {
                aster_effect::ToolEffectObservationV1::incomplete(
                    "tool_effect_observation_incomplete: delegated child effect bound exceeded",
                )
            };
        }
        return effects;
    }
    if budget_exceeded {
        return aster_effect::ToolEffectObservationV1::budget_exceeded();
    }
    let effects = aster_effect::ToolEffectObservationV1::complete(changes);
    if effects.exceeds_canonical_bound() {
        return aster_effect::ToolEffectObservationV1::budget_exceeded();
    }
    if effects.validate().is_err() {
        return aster_effect::ToolEffectObservationV1::incomplete(
            "tool_effect_observation_incomplete: delegated child effect observation invalid",
        );
    }
    effects
}

/// The exact obligation keys the fold still cannot discharge.
#[cfg(test)]
pub(crate) fn unresolved_obligations(
    facts: &[aster_effect::Fact],
) -> std::collections::BTreeSet<String> {
    receipts::fold_debt(facts).unresolved
}

/// A portable checkpoint only contributes conservative state unless its
/// positive evidence is covered by one coherent, validated original prefix.
/// Coverage and recovery use this one read; this does not append facts or
/// grant any tool execution authority.
/// The returned verdict must be committed through the original actor input
/// path by recovery orchestration before any resumed model/tool dispatch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum CheckpointMutationCacheCoverage {
    Covered,
    Unproved,
}

pub(crate) fn restore_checkpoint_mutation_cache(
    surface: &SessionSurface,
    checkpoint: &crate::loop_checkpoint::LoopCheckpoint,
) -> CheckpointMutationCacheCoverage {
    let thread = thread_for_session(&surface.session_id);
    let facts = surface_thread_facts(surface);
    let covered = facts.as_ref().is_ok_and(|facts| {
        checkpoint_mutation_cache_covered(facts, checkpoint, &thread, &surface.session_id)
    });
    let needs_negative_input = facts.is_err()
        || (!covered
            && (checkpoint.convergence.mutations.has_checkpoint_evidence()
                || !checkpoint.verification_reports.is_empty()));
    {
        let mut ledger = surface
            .ledger
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        ledger.restore_checkpoint_cache(&checkpoint.convergence.mutations, covered);
        if !covered && !checkpoint.verification_reports.is_empty() {
            // A reports-only cache must not manufacture positive evidence
            // when its original receipt projection is absent either.
            ledger.restore_unresolved_tool_effects(
                std::collections::BTreeSet::from(
                    ["tool_effect_cache_evidence_missing".to_string()],
                ),
                &std::collections::BTreeSet::new(),
            );
        }
    }
    match facts {
        Ok(facts) => replay_unsettled_mutations_from_facts(surface, &facts),
        Err(error) => {
            surface
                .ledger
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .restore_unresolved_tool_effects(
                    std::collections::BTreeSet::from([format!(
                        "tool_effect_log_unreadable:{error}"
                    )]),
                    &std::collections::BTreeSet::new(),
                );
        }
    }
    if needs_negative_input {
        CheckpointMutationCacheCoverage::Unproved
    } else {
        CheckpointMutationCacheCoverage::Covered
    }
}

pub(super) fn checkpoint_mutation_cache_covered(
    facts: &[aster_effect::Fact],
    checkpoint: &crate::loop_checkpoint::LoopCheckpoint,
    thread: &str,
    session_id: &str,
) -> bool {
    if checkpoint.session_id != session_id {
        return false;
    }
    let expected_binding = match checkpoint.capability_binding.as_ref() {
        Some(binding) => {
            if binding.validate().is_err() {
                return false;
            }
            match crate::content_digest::digest_json(
                "aster.code.tool-admission-binding.v1",
                binding,
            ) {
                Ok(digest) => Some(digest),
                Err(_) => return false,
            }
        }
        None => None,
    };
    // Reuse preparation/terminal/background validation, including receipts
    // covered by old markers. A partial log cannot supply a missing pair.
    let debt = receipts::fold_cache_evidence(facts);
    if debt.integrity_invalid {
        return false;
    }
    let mut frozen_bindings = std::collections::BTreeMap::new();
    for (_, result) in &debt.results {
        let Some(admission) = result.identity.admission.as_ref() else {
            return false;
        };
        if admission.thread_id != thread
            || (admission.run_id == checkpoint.run_id
                && expected_binding.as_deref()
                    != Some(admission.capability_binding_digest.as_str()))
        {
            return false;
        }
        if frozen_bindings
            .insert(
                admission.run_id.as_str(),
                admission.capability_binding_digest.as_str(),
            )
            .is_some_and(|earlier| earlier != admission.capability_binding_digest.as_str())
        {
            return false;
        }
    }
    let mut mutations = checkpoint.convergence.mutations.clone();
    mutations.restore_unresolved_tool_effects(Default::default(), &Default::default());
    let (tool_keys, background_keys) = mutations.checkpoint_receipt_keys();
    let tool_keys = tool_keys.clone();
    let mut background_keys = background_keys.clone();
    let mut settled = std::collections::BTreeSet::new();
    for (key, (fact, child)) in &debt.settled_observation_gaps {
        if mutations.checkpoint_uncertainty_keys().contains(key) {
            background_keys.insert(fact.clone());
            settled.extend([key.clone(), child.clone()]);
        }
    }
    // Schema, session and admission bindings were validated above. Legacy
    // gaps still require their exact terminal at the chosen cache boundary.
    mutations.restore_unresolved_tool_effects(Default::default(), &settled);
    let mut missing_tools = tool_keys.clone();
    let mut missing_background = background_keys.clone();
    let mut missing_reports = checkpoint
        .verification_reports
        .iter()
        .filter(|report| report.status == crate::verification::VerificationStatus::Passed)
        .collect::<Vec<_>>();
    if tool_keys.is_empty() && background_keys.is_empty() && !missing_reports.is_empty() {
        return false;
    }
    // The cached projection may precede a later known write. Project the
    // validated original events once in fact order. The first boundary that
    // covers every claimed key and positive report is the cache candidate;
    // compare its indexed states once, rather than folding every prefix or
    // repeatedly scanning a growing ledger.
    let mut original = crate::harness_loop::MutationLedger::default();
    let mut proof =
        debt.cache_proof_cursor(mutations.checkpoint_uncertainty_keys(), &background_keys);
    for projection in &debt.projection_order {
        let proof_ready = proof.advance_to(projection);
        match projection {
            receipts::ReceiptProjection::Tool(index) => {
                if let Some((tool, result)) = debt.results.get(*index) {
                    original.observe_tool_receipt(tool, result);
                    if let Ok(key) = result.identity.key() {
                        missing_tools.remove(&key);
                    }
                    if let Some(envelope) = result.output.as_str().and_then(decode_fact_tool_result)
                    {
                        let mut recorded = Vec::new();
                        crate::agent::AgentLoop::collect_verification_report(
                            &mut recorded,
                            &envelope.metadata,
                        );
                        recorded.retain(|report| {
                            report.effect_digest.as_deref() == Some(mutations.digest())
                        });
                        missing_reports.retain(|cached| !recorded.contains(cached));
                    }
                }
            }
            receipts::ReceiptProjection::Background(index) => {
                if let Some((key, effects)) = debt.background_results.get(*index) {
                    original.observe_background_receipt(key, effects);
                    missing_background.remove(key);
                }
            }
        }
        if missing_tools.is_empty()
            && missing_background.is_empty()
            && missing_reports.is_empty()
            && proof_ready
        {
            let uncertainty = proof.into_proven_uncertainty();
            let negative_cache_covered =
                mutations.checkpoint_negative_cache_covered_by(&uncertainty);
            original
                .restore_unresolved_tool_effects(uncertainty, &std::collections::BTreeSet::new());
            return negative_cache_covered || mutations.checkpoint_cache_covered_by(&original);
        }
    }
    // A final preparation or negative input may follow the last receipt.
    // Only this actual end-of-log boundary may include those later claims.
    if missing_tools.is_empty()
        && missing_background.is_empty()
        && missing_reports.is_empty()
        && proof.finish()
    {
        let uncertainty = proof.into_proven_uncertainty();
        let negative_cache_covered = mutations.checkpoint_negative_cache_covered_by(&uncertainty);
        original.restore_unresolved_tool_effects(uncertainty, &std::collections::BTreeSet::new());
        negative_cache_covered || mutations.checkpoint_cache_covered_by(&original)
    } else {
        false
    }
}

pub(crate) fn replay_unsettled_mutations(surface: &SessionSurface) {
    let facts = match surface_thread_facts(surface) {
        Ok(facts) => facts,
        Err(error) => {
            let mut unresolved = std::collections::BTreeSet::new();
            unresolved.insert(format!("tool_effect_log_unreadable:{error}"));
            surface
                .ledger
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .restore_unresolved_tool_effects(unresolved, &std::collections::BTreeSet::new());
            return;
        }
    };
    replay_unsettled_mutations_from_facts(surface, &facts);
}

pub(super) fn replay_unsettled_mutations_from_facts(
    surface: &SessionSurface,
    facts: &[aster_effect::Fact],
) {
    let workspace = surface.agent.tool_context_handle().workspace.clone();
    let debt = receipts::fold_debt(facts);
    resolve_read_only_synthesis_from_receipts(surface, &debt);
    let receipt_paths = debt
        .results
        .iter()
        .flat_map(|(_, result)| result.effects.changes.iter())
        .chain(
            debt.background_results
                .iter()
                .flat_map(|(_, effects)| effects.changes.iter()),
        )
        .map(|change| change.path.as_str())
        .collect::<std::collections::BTreeSet<_>>();
    let paths = debt
        .paths
        .iter()
        .filter(|path| !receipt_paths.contains(path.as_str()))
        .map(|path| crate::harness_loop::workspace_relative_path(&workspace, path))
        .collect::<Vec<_>>();
    let mut ledger = surface
        .ledger
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    // Re-project committed facts in order even if a later live foreground
    // callback arrived before an earlier background terminal was observed.
    ledger.begin_receipt_replay();
    ledger.observe_unseen_paths(&paths);
    for projection in debt.projection_order {
        match projection {
            receipts::ReceiptProjection::Tool(index) => {
                if let Some((tool, result)) = debt.results.get(index) {
                    ledger.observe_tool_receipt(tool, result);
                }
            }
            receipts::ReceiptProjection::Background(index) => {
                if let Some((key, effects)) = debt.background_results.get(index) {
                    ledger.observe_background_receipt(key, effects);
                }
            }
        }
    }
    let mut settled = debt.settled_workspace_children;
    settled.extend(debt.settled_observation_gaps.into_keys());
    ledger.restore_unresolved_tool_effects(debt.unresolved, &settled);
    ledger.apply_host_reconciled_obligations(&debt.reconciled_obligations);
}

fn resolve_read_only_synthesis_from_receipts(
    surface: &SessionSurface,
    debt: &receipts::ReceiptDebt,
) {
    if !surface
        .agent
        .fact_needs_lazy_read_only_synthesis_classification()
    {
        return;
    }
    let (Some(run_id), Some(binding)) = (
        surface.run_id.as_ref(),
        surface.agent.checkpoint_capability_binding(),
    ) else {
        return;
    };
    let Ok(capability_binding_digest) =
        crate::content_digest::digest_json("aster.code.tool-admission-binding.v1", binding)
    else {
        return;
    };
    let owner = aster_effect::ToolAdmissionIdentityV1 {
        run_id: run_id.clone(),
        thread_id: thread_for_session(&surface.session_id),
        capability_binding_digest,
    };
    // This only removes the lazy read-only routing decision. The mutating
    // turn still needs its ordinary model response and completion evidence.
    if debt.proves_workspace_change_in(&owner) {
        surface
            .agent
            .fact_resolve_deferred_read_only_synthesis(None);
    }
}

/// Record the `(provider, digest)` identity of every context section this
/// model call saw, so a replay of the fact log can verify which section
/// content each turn actually consumed (identical pairs across turns are
/// prompt byte-stability at the section level). Best-effort like the steer
/// record: a failed append never blocks the model call. Durable-memory
/// recall sections are excluded — their evidence lane is the
/// `MemoryRecalled` telemetry, not the provider contract.
pub(super) fn append_context_sections_fact(
    surface: &SessionSurface,
    sections: &[(String, String)],
) {
    let Ok(log) = surface_fact_log(surface) else {
        return;
    };
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis())
        .unwrap_or_default();
    let payload = serde_json::json!({
        "sections": sections
            .iter()
            .map(|(provider, digest)| serde_json::json!({
                "provider": provider,
                "digest": digest,
            }))
            .collect::<Vec<_>>(),
    });
    // The key carries a payload digest so two model calls inside one
    // millisecond (fast tool cycles, instant mock clients) cannot collide
    // into a DuplicateFact rejection — identical payloads in the same
    // millisecond dedupe to one record, which is their identity anyway.
    let payload_fingerprint = crate::content_digest::digest_bytes(
        "aster.code.context.sections-key.v1",
        payload.to_string().as_bytes(),
    );
    let _ = log.append(
        &thread_for_session(&surface.session_id),
        &[NewFact {
            kind: "context.sections".into(),
            key: format!("context:{now_ms}:{payload_fingerprint}"),
            payload,
        }],
        None,
    );
}

pub(super) async fn apply_run_controls(
    surface: &SessionSurface,
    messages: &mut Vec<Message>,
) -> Result<(), ActorError> {
    persist_run_controls(surface, false, Some(messages)).await
}

/// Retain late accepted input without opening another actor/model turn.
/// All terminal outcomes use the same original inbox and pinned append seam.
pub(crate) async fn settle_terminal_run_controls(
    surface: &SessionSurface,
) -> Result<(), ActorError> {
    persist_run_controls(surface, true, None).await
}

pub(super) async fn persist_run_controls(
    surface: &SessionSurface,
    terminal: bool,
    mut messages: Option<&mut Vec<Message>>,
) -> Result<(), ActorError> {
    let Some(control) = &surface.run_control else {
        return Ok(());
    };
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0);
    let decided = control
        .persist_pending(terminal, now_ms, |item| append_steer_fact(surface, item))
        .await;
    control.observe_decisions(&decided.decisions).await;
    for item in decided.decisions {
        if item.receipt.state != crate::run_control::RunControlReceiptState::Applied {
            continue;
        }
        let (input, reason) = match &item.request.command {
            crate::run_control::RunControlCommand::Steer { input } => {
                if let Some(messages) = messages.as_deref_mut() {
                    messages.push(Message::user(input));
                }
                ((!terminal).then(|| input.clone()), None)
            }
            crate::run_control::RunControlCommand::Interrupt { reason, .. } => {
                (None, reason.clone())
            }
        };
        let receipt = item.receipt;
        record_run_event(
            surface,
            crate::agent::AgentEvent::RunControlApplied {
                request_id: receipt.request_id,
                operation: receipt.operation,
                turn_id: receipt.turn_id,
                turn_revision: receipt.turn_revision,
                input,
                reason,
            },
        )
        .await;
    }
    match decided.failure {
        Some(error) => Err(error),
        None => Ok(()),
    }
}

pub(super) fn append_steer_fact(
    surface: &SessionSurface,
    item: &crate::run_control::PendingRunControl,
) -> Result<(), ActorError> {
    if item.receipt.session_id != surface.session_id
        || surface.run_id.as_deref() != Some(item.receipt.run_id.as_str())
    {
        return Err(ActorError::Schema(
            "Steer does not belong to the original fact Run".into(),
        ));
    }
    let log = surface_fact_log(surface)?;
    append_steer_input(
        log.as_ref(),
        &item.receipt.session_id,
        &item.receipt.run_id,
        &item.receipt.request_id,
        &item.request.command,
    )
}

pub(super) fn append_steer_input(
    log: &dyn LogStore,
    session_id: &str,
    run_id: &str,
    request_id: &str,
    command: &crate::run_control::RunControlCommand,
) -> Result<(), ActorError> {
    let crate::run_control::RunControlCommand::Steer { input } = command else {
        return Ok(());
    };
    // A distinct prefix is outside the entire historical steer:{raw_id} set.
    // Fixed-array encoding distinguishes colons, Unicode and empty components.
    let digest = crate::content_digest::digest_json(
        "aster.code.steer-input.identity.v1",
        &[session_id, run_id, request_id],
    )
    .map_err(|error| ActorError::Schema(error.to_string()))?;
    aster_effect::append_input(
        log,
        &thread_for_session(session_id),
        message_fact(format!("run-steer-v1:{digest}"), input),
    )
}
