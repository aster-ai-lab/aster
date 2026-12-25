//! Host-requested conversation compaction.
//!
//! `/compact` summarizes the visible fact log with the session model and
//! appends `compaction.done`. The next user turn folds that summary in place
//! of the older transcript. This does not resume the actor, so compaction
//! itself is not a model turn.

use super::execution_coordinator::ExecutionCoordinator;
use super::session_persistence::SessionPersistenceContext;
use super::AgentSession;
use crate::compaction::CompactionBudget;
use crate::error::{write_or_recover, CodeError, Result};
use crate::llm::Message;
use aster_effect::LogStore;
use tokio_util::sync::CancellationToken;

impl AgentSession {
    /// Resolved context window for this session, in tokens.
    pub fn context_window_tokens(&self) -> usize {
        self.config.max_context_tokens
    }

    /// Summarize the current conversation and keep that summary for later turns.
    ///
    /// `focus` is host instruction for the summary. It is not written into the
    /// transcript. A session with fewer than two visible messages returns an
    /// error and leaves the log unchanged.
    pub async fn compact_conversation(&self, focus: Option<&str>) -> Result<()> {
        self.compact_conversation_inner(focus, &self.session_cancel, false, None, None)
            .await
    }

    /// Compact the conversation deterministically with zero LLM calls,
    /// building a priority-tiered, byte-bounded state snapshot from typed
    /// session observations while sealing all obligations and retaining the
    /// full pre-compaction transcript as a searchable artifact.
    pub async fn compact_conversation_deterministic(&self, focus: Option<&str>) -> Result<()> {
        self.compact_conversation_inner(
            focus,
            &self.session_cancel,
            false,
            Some(crate::compaction::CompactionModeV1::DeterministicSnapshot),
            None,
        )
        .await
    }

    /// Summarize the current conversation for host-driven lifecycle transitions
    /// (such as `/goal` setup on a long session), falling back to a bounded
    /// deterministic handoff if summary generation fails due to a transient
    /// provider/stream failure, timeout, or context overflow. Cancellation,
    /// corrupt policy, budget refusal, and auth/billing errors still fail closed.
    pub async fn compact_conversation_with_fallback(&self, focus: Option<&str>) -> Result<()> {
        self.compact_conversation_inner(focus, &self.session_cancel, true, None, None)
            .await
    }

    /// Compact the conversation with a caller-owned cancellation token.
    /// Cancellation before commit leaves the transcript unchanged. Once the
    /// summary is committed, saving the resulting session completes normally.
    /// Returns the same errors as [`Self::compact_conversation`] and reports
    /// cancellation as [`CodeError::TaskAdmissionCancelled`].
    pub async fn compact_conversation_with_cancel(
        &self,
        focus: Option<&str>,
        cancellation: &CancellationToken,
    ) -> Result<()> {
        self.compact_conversation_inner(focus, cancellation, false, None, None)
            .await
    }

    /// Compact the conversation with optional per-call mode and deterministic
    /// snapshot byte-budget overrides plus a caller-owned cancellation token.
    ///
    /// Fails closed if `snapshot_budget` is supplied while the effective mode
    /// resolves to [`crate::compaction::CompactionModeV1::Llm`].
    pub async fn compact_conversation_with_options(
        &self,
        focus: Option<&str>,
        mode: Option<crate::compaction::CompactionModeV1>,
        snapshot_budget: Option<crate::compaction::DeterministicSnapshotBudget>,
        cancellation: &CancellationToken,
    ) -> Result<()> {
        self.compact_conversation_inner(focus, cancellation, false, mode, snapshot_budget)
            .await
    }

    async fn compact_conversation_inner(
        &self,
        focus: Option<&str>,
        cancellation: &CancellationToken,
        allow_deterministic_fallback: bool,
        mode_override: Option<crate::compaction::CompactionModeV1>,
        snapshot_budget_override: Option<crate::compaction::DeterministicSnapshotBudget>,
    ) -> Result<()> {
        let effective_mode = mode_override.unwrap_or(self.config.compaction_mode);
        if snapshot_budget_override.is_some()
            && effective_mode != crate::compaction::CompactionModeV1::DeterministicSnapshot
        {
            return Err(CodeError::SessionConfiguration {
                field: "deterministic_snapshot_max_bytes",
                message:
                    "snapshotMaxBytes requires effective compaction mode \"deterministic_snapshot\""
                        .to_string(),
            });
        }
        let cancelled = || CodeError::TaskAdmissionCancelled {
            session_id: self.session_id.clone(),
        };
        let _lease = tokio::select! {
            biased;
            _ = cancellation.cancelled() => return Err(cancelled()),
            lease = ExecutionCoordinator::admit(self, "compact") => lease?,
        };
        let focus = focus.map(str::trim).filter(|focus| !focus.is_empty());
        let log = self
            .run_admission
            .fact_log_slot()
            .lock()
            .map_err(|_| CodeError::Session("compaction original log is poisoned".into()))?
            .clone()
            .ok_or_else(|| CodeError::Session("compaction original log is absent".into()))?;
        let writer = log
            .try_writer_fence()
            .map_err(|error| CodeError::Session(error.to_string()))?;
        let facts = log
            .read(&crate::fact_control::thread_for_session(&self.session_id))
            .map_err(|error| CodeError::Session(error.to_string()))?;
        let persistence = SessionPersistenceContext::from_session(self);
        let source = persistence.source_from_facts(&facts)?;
        let from_log =
            if effective_mode == crate::compaction::CompactionModeV1::DeterministicSnapshot {
                let typed = crate::fact_control::checkpoint_messages_from_facts(&facts, None);
                if typed.len() >= 2 {
                    typed
                } else {
                    crate::fact_control::compaction_transcript_from_facts(&facts)
                }
            } else {
                crate::fact_control::compaction_transcript_from_facts(&facts)
            };
        let messages = if from_log.len() >= 2 {
            from_log
        } else if from_log.is_empty() {
            self.history()
        } else {
            from_log
        };
        if messages.len() < 2 {
            return Err(CodeError::Session("Nothing to compact yet.".into()));
        }
        let snapshot_budget = snapshot_budget_override.unwrap_or_else(|| {
            crate::compaction::DeterministicSnapshotBudget::new(
                self.config.deterministic_snapshot_max_bytes,
            )
            .unwrap_or_default()
        });
        let budget = CompactionBudget::for_auto_compaction(
            self.config.max_context_tokens,
            self.config.auto_compact_threshold,
            0,
        )
        .with_mode(effective_mode)
        .with_snapshot_budget(snapshot_budget);
        let provider_cancel = self.session_cancel.child_token();
        let _provider_guard = provider_cancel.clone().drop_guard();
        let client = (effective_mode != crate::compaction::CompactionModeV1::DeterministicSnapshot)
            .then(|| {
                super::agent_loop_runtime::build_agent_loop(self).scoped_llm_client_for_parts(
                    Some(&self.session_id),
                    &None,
                    &provider_cancel,
                )
            });
        let artifacts = self.tool_executor.model_readable_artifact_store();
        let workspace_path = self.workspace.clone();
        let session_id_for_history = self.session_id.clone();
        let summarize = async {
            let (original_text, workspace_history) = tokio::task::spawn_blocking(move || {
                let history = crate::fact_control::workspace_history_for_workspace(
                    &facts,
                    &session_id_for_history,
                    Some(&workspace_path),
                );
                let mut text = crate::fact_control::original_public_transcript_from_facts(&facts);
                if !history.is_empty() && !text.is_empty() {
                    text.push_str("\n\n");
                    text.push_str(&history);
                }
                (text, history)
            })
            .await
            .map_err(|error| {
                CodeError::Session(format!("compaction source projection failed: {error}"))
            })?;
            let original = match artifacts.as_ref() {
                Some(store) => if original_text.is_empty() {
                    crate::compaction::CompactionSource::from_messages(Some(store), &messages).await
                } else {
                    crate::compaction::CompactionSource::prepare(Some(store), original_text).await
                }
                .map_err(|error| CodeError::Session(format!("{error:#}")))?,
                None => None,
            };
            let has_original = original.is_some();
            let result =
                if effective_mode == crate::compaction::CompactionModeV1::DeterministicSnapshot {
                    crate::compaction::compact_messages_deterministic(
                        &self.session_id,
                        &messages,
                        budget,
                        focus,
                        source.as_ref(),
                        original,
                    )
                    .await
                } else {
                    let client = client.as_ref().ok_or_else(|| {
                        CodeError::Session("compaction client missing in llm mode".into())
                    })?;
                    if allow_deterministic_fallback {
                        crate::compaction::compact_messages_or_fallback(
                            &self.session_id,
                            &messages,
                            client,
                            budget,
                            focus,
                            source.as_ref(),
                            original,
                        )
                        .await
                    } else {
                        crate::compaction::compact_messages(
                            &self.session_id,
                            &messages,
                            client,
                            budget,
                            focus,
                            source.as_ref(),
                            original,
                        )
                        .await
                    }
                }
                .map_err(|error| CodeError::Session(format!("{error:#}")))?;
            Ok::<_, CodeError>(result.map(|mut compacted| {
                attach_workspace_history_to_summary(
                    &mut compacted.summary,
                    &workspace_history,
                    budget.summary_token_limit(),
                    has_original,
                );
                compacted
            }))
        };
        let compacted = tokio::select! {
            biased;
            _ = cancellation.cancelled() => return Err(cancelled()),
            _ = provider_cancel.cancelled() => return Err(cancelled()),
            result = summarize => result?,
        };
        let Some(compacted) = compacted else {
            return Err(CodeError::Session("Nothing to compact yet.".into()));
        };
        self.close_handle.mutate_immediate(|| -> Result<()> {
            if cancellation.is_cancelled() || provider_cancel.is_cancelled() {
                return Err(cancelled());
            }
            crate::fact_control::append_compaction_done(
                &log,
                &writer,
                &self.session_id,
                &compacted.summary,
                source.as_ref(),
            )
            .map_err(|error| CodeError::Session(error.to_string()))?;
            *write_or_recover(&self.history) = vec![Message::user_wire(&format!(
                "{}{}",
                crate::prompts::CONTEXT_SUMMARY_PREFIX,
                compacted.summary
            ))];
            Ok(())
        })??;
        persistence.auto_save_if_enabled().await;
        Ok(())
    }
}

/// Replace any model-generated `## Session file changes` section with the
/// receipt-reconstructed file history and read-only `baseline_file` paths,
/// preserving exact parity between manual `/compact` and automatic compaction.
fn attach_workspace_history_to_summary(
    summary: &mut String,
    workspace_history: &str,
    summary_token_limit: usize,
    has_original_source: bool,
) {
    while summary.contains("## Session file changes") {
        *summary = crate::compaction_carry::strip_heading(summary, "## Session file changes");
    }
    if workspace_history.is_empty() {
        return;
    }
    let visible_history = if crate::llm::estimate_text_tokens(workspace_history)
        > summary_token_limit
    {
        if has_original_source {
            "## Session file changes\nThe full file history is in the attached context source. Current files may have been edited."
        } else {
            "## Session file changes\nFile history exceeds the context budget. Current files may have been edited. Original versions are unknown."
        }
    } else {
        workspace_history
    };
    const COMPACTION_SOURCE_MARKER: &str = "\n\n## Compaction source";
    if let Some(pos) = summary.find(COMPACTION_SOURCE_MARKER) {
        let insertion = format!("\n\n{visible_history}");
        summary.insert_str(pos, &insertion);
    } else {
        summary.push_str("\n\n");
        summary.push_str(visible_history);
    }
}
