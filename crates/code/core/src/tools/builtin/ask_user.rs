//! Structured question. Parks on a fact, without granting permission or steering.

use crate::agent::AgentEvent;
use crate::ask_user::{self, AskUserError};
use crate::tools::types::{Tool, ToolCapabilities, ToolContext, ToolOutput};
use anyhow::Result;
use async_trait::async_trait;

pub struct AskUserTool;

#[async_trait]
impl Tool for AskUserTool {
    fn name(&self) -> &str {
        "ask_user"
    }

    fn description(&self) -> &str {
        "Pause for a structured user answer. This does not write files, grant a permission, or steer the run."
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "question": { "type": "string" },
                "options": { "type": "array", "items": { "type": "string" }, "maxItems": 8 },
                "allow_free_text": { "type": "boolean" }
            },
            "required": ["question"]
        })
    }

    fn capabilities(&self, _args: &serde_json::Value) -> ToolCapabilities {
        ToolCapabilities {
            read_only: true,
            idempotent: false,
            resumable: false,
            cancellation_safe: true,
            supports_pagination: false,
            max_parallelism: 1,
            output_kind: crate::tools::ToolOutputKind::Structured,
        }
    }

    fn validate_execution_available(
        &self,
        args: &serde_json::Value,
        ctx: &ToolContext,
    ) -> Result<()> {
        let session_id = ctx.session_id.as_deref().unwrap_or("run");
        let budget_run_id = ctx.run_id().unwrap_or(session_id);
        if ask_user::budget_exhausted(budget_run_id) {
            anyhow::bail!("{}", ask_user::CAP_EXCEEDED_GUIDANCE);
        }
        let Some(question) = args.get("question").and_then(|value| value.as_str()) else {
            anyhow::bail!("question parameter is required");
        };
        if question.trim().is_empty() {
            anyhow::bail!("question is required");
        }
        if args
            .get("options")
            .and_then(|value| value.as_array())
            .is_some_and(|items| items.len() > ask_user::MAX_OPTIONS)
        {
            anyhow::bail!("too many options");
        }
        Ok(())
    }

    async fn execute(&self, args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        let Some(question) = args.get("question").and_then(|value| value.as_str()) else {
            return Ok(ToolOutput::error("question parameter is required"));
        };
        let options = args
            .get("options")
            .and_then(|value| value.as_array())
            .map(|items| {
                items
                    .iter()
                    .filter_map(|item| item.as_str().map(str::to_string))
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        let allow_free_text = args
            .get("allow_free_text")
            .and_then(|value| value.as_bool())
            .unwrap_or(false);
        let session_id = ctx.session_id.as_deref().unwrap_or("run");
        let budget_run_id = ctx.run_id().unwrap_or(session_id);
        let question_id = format!("ask-{}-{}", session_id, ctx.run_id().unwrap_or("0"));
        let event = match ask_user::begin(
            budget_run_id,
            &question_id,
            question,
            &options,
            allow_free_text,
        ) {
            Ok(event) => event,
            Err(AskUserError::CapExceeded) => {
                return Ok(ToolOutput::error(ask_user::CAP_EXCEEDED_GUIDANCE));
            }
            Err(AskUserError::Invalid(message)) => return Ok(ToolOutput::error(message)),
            Err(AskUserError::ElicitationBusy) => {
                return Ok(ToolOutput::error(
                    "a pending ask_user elicitation already owns this id",
                ));
            }
        };
        if let Some(tx) = &ctx.agent_event_tx {
            let _ = tx.send(AgentEvent::UserQuestion {
                question_id: event.question_id.clone(),
                question: event.question.clone(),
                options: event.options.clone(),
                allow_free_text: event.allow_free_text,
                form: None,
            });
        }
        let thread = crate::fact_control::thread_for_session(session_id);
        let payload = serde_json::to_value(aster_effect::ModelDecision::Question {
            question_id: event.question_id.clone(),
            question: event.question.clone(),
            allow_free_text: event.allow_free_text,
            options: event.options.clone(),
        })
        .unwrap_or_else(|error| serde_json::json!({ "kind": "text", "text": error.to_string() }));
        let owned_log;
        let log: &aster_effect::FileLog = match ctx.fact_log.as_deref() {
            Some(existing) => existing,
            None => {
                owned_log = match aster_effect::FileLog::open(
                    crate::session_folder::effect_log_dir(&ctx.workspace, session_id),
                ) {
                    Ok(log) => log,
                    Err(error) => {
                        let _ = crate::elicitation::cancel(&event.question_id);
                        ask_user::rollback_budget_slot(budget_run_id);
                        return Ok(ToolOutput::error(error.to_string()));
                    }
                };
                &owned_log
            }
        };
        if let Err(error) = aster_effect::LogStore::append(
            log,
            &thread,
            &[aster_effect::NewFact {
                kind: "model.turn".into(),
                key: format!("ask:{}", event.question_id),
                payload,
            }],
            None,
        ) {
            let _ = crate::elicitation::cancel(&event.question_id);
            ask_user::rollback_budget_slot(budget_run_id);
            return Ok(ToolOutput::error(error.to_string()));
        }
        let content = serde_json::json!({
            "schema": ask_user::USER_QUESTION_SCHEMA,
            "question_id": event.question_id,
            "status": "parked",
            "allow_free_text": event.allow_free_text,
            "options": event.options,
            "permission_grant": false,
        })
        .to_string();
        Ok(
            ToolOutput::success(content).with_metadata(serde_json::json!({
                "schema": ask_user::USER_QUESTION_SCHEMA,
                "permission_grant": false,
                "wrote_files": false,
                "parked_on_log": true,
            })),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::llm::{ContentBlock, ToolResultContentField};

    #[tokio::test]
    async fn answer_is_on_the_next_model_tool_result_and_is_not_a_grant() {
        let root = tempfile::tempdir().unwrap();
        let session = format!(
            "ask-{}",
            root.path()
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
        );
        let (event_tx, mut events) = tokio::sync::broadcast::channel(4);
        let tool = AskUserTool;
        let ctx = ToolContext::new(root.path().to_path_buf())
            .with_session_id(&session)
            .with_agent_event_tx(event_tx);
        let args = serde_json::json!({
            "question": "Which name?",
            "options": ["left", "right"]
        });
        let output = tool.execute(&args, &ctx).await.unwrap();
        let event = events.recv().await.unwrap();
        match event {
            crate::agent::AgentEvent::UserQuestion {
                options,
                allow_free_text,
                ..
            } => {
                assert_eq!(options, vec!["left".to_string(), "right".to_string()]);
                assert!(!allow_free_text);
            }
            other => panic!("expected a question event, got {other:?}"),
        }
        assert!(output.success);
        assert!(output.content.contains("\"status\":\"parked\""));
        let metadata = output.metadata.expect("answer metadata");
        assert_eq!(metadata["permission_grant"], false);
        assert_eq!(metadata["wrote_files"], false);
        let thread = crate::fact_control::thread_for_session(&session);
        let facts = crate::fact_control::read_workspace_facts(root.path(), &thread).unwrap();
        let turn = facts
            .iter()
            .find(|fact| fact.kind == "model.turn")
            .expect("question fact");
        assert_eq!(turn.payload["allow_free_text"], false);
        assert_eq!(turn.payload["options"][0], "left");
        assert_eq!(turn.payload["options"][1], "right");

        let message = crate::llm::Message::tool_result("ask-1", &output.content, false);
        let visible = message.content.iter().find_map(|block| match block {
            ContentBlock::ToolResult {
                content: ToolResultContentField::Text(text),
                ..
            } => Some(text.as_str()),
            _ => None,
        });
        assert!(
            visible.is_some_and(|text| text.contains("\"status\":\"parked\"") && text.contains("left")),
            "the parked question, including its options, is the tool result"
        );
    }

    #[tokio::test]
    async fn ask_user_cap_is_scoped_per_run_not_per_session() {
        let root = tempfile::tempdir().unwrap();
        let session = format!("ask-per-run-{}", uuid::Uuid::new_v4());
        let tool = AskUserTool;
        let args = serde_json::json!({
            "question": "Pick one?",
            "options": ["a", "b"]
        });

        let run1 = format!("run-1-{}", uuid::Uuid::new_v4());
        let ctx1 = ToolContext::new(root.path().to_path_buf())
            .with_session_id(&session)
            .with_run_id(&run1);
        for index in 0..3 {
            let out = tool.execute(&args, &ctx1).await.unwrap();
            assert!(
                out.success,
                "run1 question {index} should succeed: {}",
                out.content
            );
        }
        let fourth = tool.execute(&args, &ctx1).await.unwrap();
        assert!(
            !fourth.success && fourth.content.contains("ask_user question cap exceeded"),
            "fourth question in run1 must fail closed: {}",
            fourth.content
        );
        ask_user::release_run(&run1);

        // A second run in the exact same session must receive a fresh 3-question budget.
        let run2 = format!("run-2-{}", uuid::Uuid::new_v4());
        let ctx2 = ToolContext::new(root.path().to_path_buf())
            .with_session_id(&session)
            .with_run_id(&run2);
        for index in 0..3 {
            let out = tool.execute(&args, &ctx2).await.unwrap();
            assert!(
                out.success,
                "run2 question {index} should succeed: {}",
                out.content
            );
        }
        let fourth_run2 = tool.execute(&args, &ctx2).await.unwrap();
        assert!(
            !fourth_run2.success
                && fourth_run2
                    .content
                    .contains("ask_user question cap exceeded"),
            "fourth question in run2 must still fail closed: {}",
            fourth_run2.content
        );
        ask_user::release_run(&run2);
    }
}
