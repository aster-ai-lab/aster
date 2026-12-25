//! `task` and `skill` child runs on the fact machine.
//!
//! A child run drives the same `FactRun` a session send does, on its own
//! log, and closes through the same completion gate. It has no goal, no
//! checkpoint and no pre-analysis: the parent already planned the
//! delegated work. The child loop is only the engine the run borrows its
//! configuration, tools and gate from.

use super::*;

pub(crate) struct ChildRun {
    pub(crate) agent: crate::agent::AgentLoop,
    /// Names the child's fact thread and log directory.
    pub(crate) child_id: String,
    /// The parent session whose budget the child's model calls draw on.
    pub(crate) budget_session: Option<String>,
    pub(crate) events: Option<mpsc::Sender<AgentEvent>>,
    pub(crate) cancel: tokio_util::sync::CancellationToken,
}

impl ChildRun {
    pub(crate) async fn run(self, prompt: &str) -> anyhow::Result<AgentResult> {
        self.run_with_prefix(prompt, None).await
    }

    pub(crate) async fn run_with_prefix(
        self,
        prompt: &str,
        inherited_prefix: Option<&[crate::llm::Message]>,
    ) -> anyhow::Result<AgentResult> {
        let Self {
            agent,
            child_id,
            budget_session,
            events,
            cancel,
        } = self;
        struct AskUserChildGuard(String);
        impl Drop for AskUserChildGuard {
            fn drop(&mut self) {
                crate::ask_user::release_run(&self.0);
            }
        }
        let _ask_user_guard = AskUserChildGuard(child_id.clone());
        let agent = agent.into_child_run();
        let workspace = agent.tool_context_handle().workspace.clone();
        let effect_dir = crate::session_folder::child_effect_log_dir(&workspace, &child_id)?;
        let log = Arc::new(
            aster_effect::FileLog::open(&effect_dir).map_err(|error| anyhow::anyhow!(error))?,
        );
        if let Some(prefix) = inherited_prefix.filter(|messages| !messages.is_empty()) {
            let thread = crate::fact_control::thread_for_session(&child_id);
            crate::fact_control::seed_history(log.as_ref(), &thread, prefix, None)?;
        }
        let client = agent.scoped_llm_client_for_parts(budget_session.as_deref(), &events, &cancel);
        let executor = agent.tool_executor_handle();
        let (permission, yolo_lanes, max_tool_rounds) = agent.fact_execution_policy();
        let confirmation = agent.confirmation_provider();
        let surface = crate::fact_control::SessionSurface {
            response_meta: Default::default(),
            agent,
            session_id: child_id.clone(),
            effect_dir: effect_dir.clone(),
            persistence: None,
            fact_log: Arc::new(std::sync::Mutex::new(Some(log))),
            checkpoint: None,
            events,
            pending_memory_telemetry: Arc::new(std::sync::Mutex::new(Vec::new())),
            streamed_text: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            forced_stop: Arc::new(std::sync::Mutex::new(None)),
            cancel,
            transcript: Arc::new(std::sync::Mutex::new(Vec::new())),
            usage: Arc::new(std::sync::Mutex::new(crate::llm::TokenUsage::default())),
            confirmation,
            run_store: None,
            run_id: None,
            goal_tick: None,
            ledger: Arc::new(std::sync::Mutex::new(
                crate::harness_loop::MutationLedger::default(),
            )),
            reports: Arc::new(std::sync::Mutex::new(Vec::new())),
            run_control: None,
            targeted_paths: Arc::new(std::sync::Mutex::new(Vec::new())),
            prompt_prefix_cache: Default::default(),
            harness: None,
            host_harness_registry: None,
            host_harness_assembler: None,
        };
        let run = crate::fact_control::FactRun::open_projected_for(
            &workspace,
            &child_id,
            client,
            executor,
            (permission, &yolo_lanes, max_tool_rounds),
            surface.clone(),
            crate::fact_control::RunOwner::Child { effect_dir },
        )?;
        let interaction = async {
            let settled = run.user_text(prompt).await?;
            let mut settled = settle_host_input(&run, settled, &surface).await?;
            let stalled = continue_incomplete(&run, &surface, &mut settled).await?;
            anyhow::Ok((settled, stalled))
        }
        .await;
        let (settled, stalled) = match interaction {
            Ok(value) => value,
            Err(error) => {
                // The run still owns the child journal. Preserve the original
                // error even when its already-observed effects can be closed.
                if let Err(retention) =
                    crate::fact_control::retain_failed_child_effect_closure(&surface)
                {
                    tracing::warn!(%retention, "Could not retain failed child effect closure");
                }
                return Err(error);
            }
        };
        drop(run);
        let usage = surface
            .usage
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        let messages = crate::fact_control::retained_transcript(&surface)
            .map_err(|error| anyhow::anyhow!(error))?;
        let mut result = agent_result(&settled, messages, usage);
        result.forced_stop = surface
            .forced_stop
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
            .or_else(|| budget_denied_since_last_user_message(&settled.log));
        if stalled && result.forced_stop.is_none() {
            result.text = crate::agent::AgentLoop::no_progress_failure_text().to_string();
        }
        gate_surface_result(&surface, result, None)
    }
}

/// One extra model turn when the reply looks unfinished, matching the legacy
/// loop. A repeated incomplete reply stops with the no-progress diagnostic.
async fn continue_incomplete(
    run: &crate::fact_control::FactRun,
    surface: &crate::fact_control::SessionSurface,
    settled: &mut aster_effect::Settlement<aster_effect::CodingView>,
) -> anyhow::Result<bool> {
    let (enabled, max_continuations, max_rounds) = surface.agent.continuation_policy();
    if !enabled {
        return Ok(false);
    }
    let mut model_turns = 1usize;
    let mut continuations = 0u32;
    let mut previous = incomplete_fingerprint(settled.view.assistant.as_deref().unwrap_or(""));
    while crate::agent::AgentLoop::looks_incomplete(settled.view.assistant.as_deref().unwrap_or(""))
    {
        if continuations >= max_continuations || (max_rounds != 0 && model_turns >= max_rounds) {
            return Ok(false);
        }
        continuations += 1;
        model_turns += 1;
        let next = run.user_text(crate::prompts::CONTINUATION).await?;
        *settled = settle_host_input(run, next, surface).await?;
        let next = incomplete_fingerprint(settled.view.assistant.as_deref().unwrap_or(""));
        if crate::agent::AgentLoop::looks_incomplete(
            settled.view.assistant.as_deref().unwrap_or(""),
        ) && next == previous
        {
            return Ok(true);
        }
        previous = next;
    }
    Ok(false)
}

fn incomplete_fingerprint(text: &str) -> String {
    text.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn budget_denied_since_last_user_message(
    log: &[aster_effect::Fact],
) -> Option<crate::harness_loop::ForcedStop> {
    let start = log
        .iter()
        .rposition(|fact| fact.kind == "user.message")
        .unwrap_or(0);
    log[start..]
        .iter()
        .any(|fact| fact.kind == "budget.denied")
        .then_some(crate::harness_loop::ForcedStop::ToolBudget)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::Ordering;

    #[tokio::test]
    async fn zero_tool_rounds_child_continues_without_removing_independent_guards() {
        let incomplete = "Let me inspect the code...";
        for (rounds, continuations, repeated, expected_calls, expected_text) in [
            (0, 1, false, 2, "Completed the controlled task."),
            (0, 0, false, 1, incomplete),
            (1, 1, false, 1, incomplete),
            (
                0,
                2,
                true,
                2,
                crate::agent::AgentLoop::no_progress_failure_text(),
            ),
        ] {
            let workspace = tempfile::tempdir().unwrap();
            let client = Arc::new(crate::agent::tests::MockLlmClient::new(vec![
                crate::agent::tests::MockLlmClient::text_response(incomplete),
                crate::agent::tests::MockLlmClient::text_response(if repeated {
                    incomplete
                } else {
                    "Completed the controlled task."
                }),
            ]));
            let run = ChildRun {
                agent: crate::agent::AgentLoop::new(
                    client.clone(),
                    Arc::new(crate::tools::ToolExecutor::new(
                        workspace.path().display().to_string(),
                    )),
                    crate::tools::ToolContext::new(workspace.path().to_path_buf()),
                    crate::agent::AgentConfig {
                        max_tool_rounds: rounds,
                        continuation_enabled: true,
                        max_continuation_turns: continuations,
                        planning_mode: crate::PlanningMode::Disabled,
                        auto_compact: false,
                        ..Default::default()
                    },
                ),
                child_id: "controlled-continuation".into(),
                budget_session: None,
                events: None,
                cancel: tokio_util::sync::CancellationToken::new(),
            };
            let result = run.run("Complete the controlled task").await.unwrap();
            assert_eq!(
                result.text, expected_text,
                "rounds={rounds}, continuations={continuations}, repeated={repeated}"
            );
            assert_eq!(client.call_count.load(Ordering::SeqCst), expected_calls);
            workspace.close().unwrap();
        }
    }
}
