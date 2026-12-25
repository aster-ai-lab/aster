//! Session compaction for the fact-log turn engine.

use super::*;

pub(super) struct UsageStamp {
    pub(super) inner: Arc<dyn Completion>,
    pub(super) prompt_tokens: Arc<AtomicU64>,
}

impl Completion for UsageStamp {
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
        let prompt_tokens = Arc::clone(&self.prompt_tokens);
        Box::pin(async move {
            let decision = inner.complete_with_mode(request, cancel, mode).await?;
            let reported = inner.reported_prompt_tokens().unwrap_or(0);
            prompt_tokens.store(reported, Ordering::SeqCst);
            Ok(decision)
        })
    }

    fn reported_prompt_tokens(&self) -> Option<u64> {
        self.inner.reported_prompt_tokens()
    }
}

pub(super) struct SessionCompact {
    pub(super) client: Arc<dyn LlmClient>,
    pub(super) history: (Arc<FileLog>, String),
    pub(super) source: Option<crate::store::SessionFactSourceV1>,
    pub(super) artifacts: Option<crate::tools::ArtifactStore>,
    pub(super) events: Option<tokio::sync::mpsc::Sender<crate::agent::AgentEvent>>,
    pub(super) budget: crate::compaction::CompactionBudget,
    pub(super) fixed_prompt_tokens: Arc<AtomicU64>,
    pub(super) prompt_tokens: Arc<AtomicU64>,
}

impl Compactor for SessionCompact {
    fn compact(
        &self,
        messages: &[String],
    ) -> aster_effect::coding::BoxFuture<Result<String, ActorError>> {
        self.compact_with_tail(messages, &[])
    }

    fn compact_with_tail(
        &self,
        messages: &[String],
        kept: &[String],
    ) -> aster_effect::coding::BoxFuture<Result<String, ActorError>> {
        let client = Arc::clone(&self.client);
        let (log, thread) = self.history.clone();
        let source = self.source.clone();
        let artifacts = self.artifacts.clone();
        let events = self.events.clone();
        let budget = self.budget;
        let window = budget.max_context_tokens as u64;
        let fixed_tokens = self.fixed_prompt_tokens.load(Ordering::SeqCst) as usize;
        let used = self.prompt_tokens.load(Ordering::SeqCst);
        let messages = messages.to_vec();
        let kept = kept.to_vec();
        let retain_source = artifacts.is_some();
        Box::pin(async move {
            // The bounded original-log read may finish after caller cancellation.
            let is_deterministic =
                budget.mode() == crate::compaction::CompactionModeV1::DeterministicSnapshot;
            let (
                ([messages, kept], continuation_tokens),
                original_text,
                workspace,
                typed_events,
                scope_barrier,
            ) = tokio::task::spawn_blocking(move || {
                let facts = log.read(&thread)?;
                let workspace = workspace_history(&facts, &thread);
                let cut_seq = facts.last().map_or(0, |fact| fact.seq);
                let scope_barrier = scope_tree::build_compact_barrier(&facts, cut_seq);
                let typed_events = is_deterministic.then(|| {
                    let typed_msgs = checkpoints::checkpoint_messages_from_facts(&facts, None);
                    crate::compaction::extract_session_events_from_messages(&typed_msgs)
                });
                let original = retain_source.then(|| {
                    let mut transcript = checkpoints::original_public_transcript_from_facts(&facts);
                    if !workspace.is_empty() {
                        transcript.push_str("\n\n");
                        transcript.push_str(&workspace);
                    }
                    transcript
                });
                Ok::<_, ActorError>((
                    history_seed::with_original_tool_text(&messages, &kept, facts)?,
                    original,
                    workspace,
                    typed_events,
                    scope_barrier,
                ))
            })
            .await
            .map_err(|error| ActorError::Handler {
                key: "compaction-input-tool-history".into(),
                message: error.to_string(),
            })??;
            // Summarize the public observation, not its stored receipt envelope.
            let messages = messages
                .into_iter()
                .map(|line| match line.split_once('\n') {
                    Some((role @ ("tool" | "tool-error"), body)) => format!(
                        "{role}\n{}",
                        crate::compaction::render_message_for_summary(&message_from_folded_tool(
                            "",
                            body,
                            role == "tool-error",
                            None,
                            true,
                        ))
                    ),
                    _ => line,
                })
                .collect::<Vec<_>>();
            let kept_tokens = kept
                .iter()
                .map(|line| match line.split_once('\n') {
                    Some((role @ ("tool" | "tool-error"), body)) => {
                        crate::llm::estimate_message_tokens(&[message_from_folded_tool(
                            "",
                            body,
                            role == "tool-error",
                            None,
                            true,
                        )])
                    }
                    _ => crate::llm::estimate_text_tokens(line),
                })
                .sum::<usize>()
                .saturating_add(continuation_tokens);
            let reserved_tokens = fixed_tokens.saturating_add(kept_tokens);
            let mut budget = budget.with_fixed_prompt_tokens(reserved_tokens);
            let original = match original_text {
                Some(text) => {
                    crate::compaction::CompactionSource::prepare(artifacts.as_ref(), text)
                        .await
                        .map_err(|error| ActorError::Handler {
                            key: "compaction-source".into(),
                            message: format!("{error:#}"),
                        })?
                }
                None => None,
            };
            let available = budget.summary_token_limit();
            let original = original.filter(|original| original.estimated_tokens() < available);
            budget.message_token_limit = available
                .saturating_sub(
                    original
                        .as_ref()
                        .map_or(0, crate::compaction::CompactionSource::estimated_tokens),
                )
                .max(1);
            let mut visible_history = workspace.as_str();
            if crate::llm::estimate_text_tokens(&workspace) > budget.summary_token_limit() {
                visible_history = if original.is_some() {
                    "## Session file changes\nThe full file history is in the attached context source. Current files may have been edited."
                } else {
                    "## Session file changes\nFile history exceeds the context budget. Current files may have been edited. Original versions are unknown."
                };
            }
            if !visible_history.is_empty() {
                budget.message_token_limit = budget
                    .message_token_limit
                    .saturating_sub(crate::llm::estimate_text_tokens(visible_history))
                    .max(1);
            }
            let mut ledger = crate::compaction::CompactionLedger::open(
                window,
                used,
                budget.target_context_tokens as u64,
                budget.trigger_threshold(),
            );
            ledger.mark_started();
            if let Some(events) = &events {
                if let Some((phase, tokens_used, context_window, tokens_after)) =
                    ledger.auto_compact_fields()
                {
                    let _ = events
                        .send(crate::agent::AgentEvent::AutoCompact {
                            phase: phase.into(),
                            tokens_used,
                            context_window,
                            tokens_after,
                        })
                        .await;
                }
            }
            let mut summary = if budget.mode()
                == crate::compaction::CompactionModeV1::DeterministicSnapshot
            {
                crate::compaction::deterministic_folded_handoff_with_events(
                    &messages,
                    budget,
                    source.as_ref(),
                    typed_events.as_ref(),
                )
            } else {
                let compact_client = client
                    .with_minimal_reasoning()
                    .unwrap_or_else(|| Arc::clone(&client));
                compact_handoff(compact_client.as_ref(), &messages, budget, source.as_ref()).await
            };
            while summary.contains("## Session file changes") {
                summary =
                    crate::compaction_carry::strip_heading(&summary, "## Session file changes");
            }
            if !visible_history.is_empty() {
                summary.push_str("\n\n");
                summary.push_str(visible_history);
            }
            if let Some(barrier) = scope_barrier.as_ref() {
                summary.push_str("\n\n");
                summary.push_str(&scope_tree::render_barrier_lineage_section(barrier));
            }
            if let Some(original) = original {
                if let Err(error) = original.attach(&mut summary).await {
                    // E8: never leave the ledger stuck in Started after a
                    // mid-flight attach failure.
                    ledger.mark_failed();
                    if let Some(events) = &events {
                        if let Some((phase, tokens_used, context_window, tokens_after)) =
                            ledger.auto_compact_fields()
                        {
                            let _ = events
                                .send(crate::agent::AgentEvent::AutoCompact {
                                    phase: phase.into(),
                                    tokens_used,
                                    context_window,
                                    tokens_after,
                                })
                                .await;
                        }
                    }
                    return Err(ActorError::Handler {
                        key: "compaction-source".into(),
                        message: format!("{error:#}"),
                    });
                }
            }
            let summary_tokens = crate::llm::estimate_message_tokens(&[Message::user_wire(
                &format!("{}{}", crate::prompts::CONTEXT_SUMMARY_PREFIX, summary),
            )]);
            let tokens_after = reserved_tokens.saturating_add(summary_tokens) as u64;
            let carried_standing = crate::compaction_carry::obligations_from_folded(&messages)
                .standing
                .len();
            ledger.mark_completed(tokens_after, carried_standing);
            tracing::info!(
                fixed_prompt_tokens = fixed_tokens,
                kept_tokens,
                summary_tokens,
                estimated_prompt_tokens = tokens_after,
                target_tokens = ledger.target_context_tokens(),
                target_exceeded = tokens_after > ledger.target_context_tokens(),
                carried_standing_lines = ledger.carried_standing_lines(),
                ledger_phase = ?ledger.phase(),
                ledger_tokens_used = ledger.tokens_used(),
                ledger_tokens_after = ?ledger.tokens_after(),
                ledger_context_window = ledger.context_window(),
                ledger_triggered = ledger.should_trigger(),
                "Fact compaction applied"
            );
            if let Some(events) = &events {
                if let Some((phase, tokens_used, context_window, tokens_after)) =
                    ledger.auto_compact_fields()
                {
                    let _ = events
                        .send(crate::agent::AgentEvent::AutoCompact {
                            phase: phase.into(),
                            tokens_used,
                            context_window,
                            tokens_after,
                        })
                        .await;
                }
            }
            Ok(summary)
        })
    }
}

/// Keep fitting prefixes losslessly; otherwise use the shared summary budget.
/// Mandatory original obligations are sealed outside the discretionary allowance.
pub(super) async fn compact_handoff(
    client: &dyn LlmClient,
    messages: &[String],
    budget: crate::compaction::CompactionBudget,
    source: Option<&crate::store::SessionFactSourceV1>,
) -> String {
    let joined = messages.join("\n");
    let summary_token_limit = budget.summary_token_limit();
    if crate::llm::token_estimation::estimate_text_tokens(&joined) <= summary_token_limit {
        let mut carried = crate::compaction_carry::obligations_from_folded(messages);
        carried.durable_source = source.cloned();
        let handoff = crate::compaction_carry::seal_summary(&joined, &carried);
        if handoff.contains(&joined) {
            return handoff;
        }
    }
    match crate::compaction::summarize_folded_prefix(client, messages, budget, source).await {
        Ok(summary) => summary,
        Err(_) => fallback_handoff(messages, budget, source),
    }
}

fn fallback_handoff(
    messages: &[String],
    budget: crate::compaction::CompactionBudget,
    source: Option<&crate::store::SessionFactSourceV1>,
) -> String {
    let mut carried = crate::compaction_carry::obligations_from_folded(messages);
    carried.durable_source = source.cloned();
    crate::compaction_carry::cap_fallback_goals(&mut carried);
    let summary = crate::compaction_carry::strip_model_sections(&bounded_summary(messages));
    let summary =
        crate::compaction::truncate_summary_to_token_limit(&summary, budget.summary_token_limit());
    crate::compaction_carry::seal_summary(&summary, &carried)
}

/// Keep a short handoff when the prefix is long. A joined transcript would
/// put the same tokens back into the next prompt.
pub(super) fn bounded_summary(messages: &[String]) -> String {
    const MAX_CHARS: usize = 32_000;
    let joined = messages.join("\n");
    if joined.len() <= MAX_CHARS {
        return joined;
    }
    let head_end = char_boundary_at(&joined, 8_000);
    let tail_start = char_boundary_before(&joined, joined.len().saturating_sub(8_000));
    format!(
        "{}\n\n[earlier transcript compacted]\n\n{}",
        &joined[..head_end],
        &joined[tail_start..]
    )
}

pub(super) fn char_boundary_at(text: &str, index: usize) -> usize {
    let index = index.min(text.len());
    (index..=text.len())
        .find(|cursor| text.is_char_boundary(*cursor))
        .unwrap_or(text.len())
}

pub(super) fn char_boundary_before(text: &str, index: usize) -> usize {
    let index = index.min(text.len());
    (0..=index)
        .rev()
        .find(|cursor| text.is_char_boundary(*cursor))
        .unwrap_or(0)
}

/// First and latest observations are reconstructed from receipts on every
/// compaction. A model summary cannot supply or replace a file identity.
fn workspace_history(facts: &[aster_effect::Fact], session_id: &str) -> String {
    workspace_history_for_workspace(facts, session_id, None)
}

/// First and latest observations reconstructed from durable receipts, using
/// `workspace` when available so read-only `baseline_file` snapshots survive
/// process restarts without relying on process-local memory.
pub(crate) fn workspace_history_for_workspace(
    facts: &[aster_effect::Fact],
    session_id: &str,
    workspace: Option<&std::path::Path>,
) -> String {
    use super::receipts::{fold_cache_evidence, ReceiptProjection};
    use std::collections::BTreeMap;

    let evidence = fold_cache_evidence(facts);
    let mut files = BTreeMap::new();
    for item in evidence.projection_order {
        let effects = match item {
            ReceiptProjection::Tool(index) => &evidence.results[index].1.effects,
            ReceiptProjection::Background(index) => &evidence.background_results[index].1,
        };
        for change in &effects.changes {
            if crate::porcelain::is_harness_path(&change.path) {
                continue;
            }
            let row = files
                .entry(&change.path)
                .or_insert((change.before.as_ref(), &change.after));
            row.1 = &change.after;
        }
    }
    if files.is_empty() {
        return String::new();
    }
    let mut section = String::from("## Session file changes\nFirst observed before and latest observed after. A null baseline is unknown. Do not use edited files as originals. When baseline_file is present, read or diff against that immutable baseline copy instead of scraping session logs.");
    for (path, (before, after)) in files {
        let mut row = serde_json::json!({"path": path, "before": before, "after": after});
        let existed_before =
            before.is_some_and(|identity| identity.kind == aster_effect::ToolFileKind::File);
        if existed_before {
            if let Some(baseline_path) =
                crate::baseline_snapshot::lookup_baseline_file_for_workspace(
                    workspace, session_id, path,
                )
            {
                if let Some(obj) = row.as_object_mut() {
                    obj.insert(
                        "baseline_file".to_string(),
                        serde_json::json!(baseline_path.to_string_lossy()),
                    );
                }
            }
        }
        section.push('\n');
        section.push_str(&row.to_string());
    }
    section
}
