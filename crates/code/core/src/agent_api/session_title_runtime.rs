use super::*;
use crate::llm::structured::{NativeStructuredSupport, StructuredDirective};

impl AgentSession {
    /// Generate the first session title without adding a user turn or executing tools.
    pub async fn generate_session_title(&self, prompt: &str) -> Option<String> {
        let cancel = self.session_cancel.child_token();
        self.generate_session_title_inner(prompt, false, true, cancel)
            .await
    }

    /// Generate the first session title concurrently with Turn 1 execution,
    /// before Turn 1 appends its user message to `session.history()`.
    pub async fn generate_first_turn_title(
        &self,
        prompt: &str,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Option<String> {
        let linked = self.session_cancel.child_token();
        let combined = cancel.child_token();
        let linked_for_cancel = linked.clone();
        let combined_for_session = combined.clone();
        let _link_drop = tokio::spawn(async move {
            tokio::select! {
                _ = linked_for_cancel.cancelled() => combined_for_session.cancel(),
                _ = combined_for_session.cancelled() => {}
            }
        });
        self.generate_session_title_inner(prompt, true, false, combined)
            .await
    }

    async fn generate_session_title_inner(
        &self,
        prompt: &str,
        allow_empty_history: bool,
        save_after: bool,
        cancellation: tokio_util::sync::CancellationToken,
    ) -> Option<String> {
        let user_count = crate::error::read_or_recover(&self.history)
            .iter()
            .filter(|message| message.role == "user")
            .take(2)
            .count();
        let eligible = if allow_empty_history {
            user_count <= 1
        } else {
            user_count == 1
        };
        if self.closed.load(std::sync::atomic::Ordering::Relaxed) || !eligible {
            return None;
        }
        let _cancel_on_drop = cancellation.clone().drop_guard();
        let agent_loop = super::agent_loop_runtime::build_agent_loop(self);
        let governed =
            agent_loop.scoped_llm_client_for_parts(Some(&self.session_id), &None, &cancellation);
        let client = governed
            .fork_for_session(&format!("{}:session-title", self.session_id))
            .unwrap_or(governed);
        let client = client.with_minimal_reasoning().unwrap_or(client);
        let client = client.with_output_cap(100)?;
        let schema = serde_json::json!({
            "type": "object", "additionalProperties": false,
            "required": ["session_title"],
            "properties": {"session_title": {"type": "string", "minLength": 1, "maxLength": 128}},
        });
        let force_tool = matches!(
            client.native_structured_support(),
            NativeStructuredSupport::ForcedTool | NativeStructuredSupport::JsonSchema
        );
        let tools = [crate::llm::ToolDefinition {
            name: "session_title".into(),
            description: "Generate the session title for the user request".into(),
            parameters: schema.clone(),
        }];
        let directive = StructuredDirective {
            force_tool: force_tool.then(|| "session_title".into()),
            validation_schema: Some(schema),
            ..Default::default()
        };
        let messages = [crate::llm::Message::user(&format!(
            "<user_query>\n{}\n</user_query>",
            prompt.chars().take(4_000).collect::<String>(),
        ))];
        let system = "You are tasked with generating the session title. Produce a short and distinctive 5-10 word descriptive title for the user's request. Use the user's language. Generate the session_title and nothing else.";
        let (system, tools) = if force_tool {
            (system, tools.as_slice())
        } else {
            (
                r#"Return only a JSON object of the form {"session_title":"..."}. Use the user's language for a distinctive 5-10 word title, at most 128 characters. No extra fields or markdown."#,
                &[][..],
            )
        };
        let response = tokio::select! {
            biased;
            _ = cancellation.cancelled() => return None,
            result = tokio::time::timeout(
                std::time::Duration::from_secs(5),
                client.complete_structured(&messages, Some(system), tools, &directive),
            ) => result.ok()?.ok()?,
        };
        if save_after {
            super::session_persistence::SessionPersistenceContext::from_session(self)
                .auto_save_if_enabled()
                .await;
        }
        #[derive(serde::Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Title {
            session_title: String,
        }
        let title: Title = if force_tool {
            let mut calls = response
                .message
                .content
                .into_iter()
                .filter_map(|block| match block {
                    crate::llm::ContentBlock::ToolUse { name, input, .. } => Some((name, input)),
                    _ => None,
                });
            let (name, input) = calls.next()?;
            if name != "session_title" || calls.next().is_some() {
                return None;
            }
            serde_json::from_value(input).ok()?
        } else {
            if !response
                .message
                .content
                .iter()
                .all(|block| matches!(block, crate::llm::ContentBlock::Text { .. }))
            {
                return None;
            }
            serde_json::from_str(&response.message.text()).ok()?
        };
        if title.session_title.trim().is_empty() || title.session_title.chars().count() > 128 {
            return None;
        }
        Some(title.session_title)
    }
}

#[cfg(test)]
#[path = "session_title_runtime_tests.rs"]
mod tests;
