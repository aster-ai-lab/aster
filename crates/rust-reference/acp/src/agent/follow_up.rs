use super::*;

pub(super) struct TurnFollowUp {
    pub prompt: String,
    pub response: Option<String>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct PromptSuggestionParams {
    session_id: String,
    generation: u64,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct FollowUpParams {
    session_id: String,
    prompt: String,
    response: String,
}

impl AsterCodeAgent {
    /// The terminal requests its ghost text after the prompt has returned. Use
    /// the settled model reply and keep the model call outside the turn queue.
    pub(super) async fn handle_prompt_suggestion(
        &self,
        args: &acp::ExtRequest,
    ) -> acp::Result<acp::ExtResponse> {
        if args.params.get().len() > 16 * 1024 {
            return Err(acp::Error::invalid_params());
        }
        let params: PromptSuggestionParams = serde_json::from_str(args.params.get())
            .map_err(|error| acp::Error::invalid_params().data(error.to_string()))?;
        let suggestion = self.suggest_from_completed_turn(&params.session_id).await;
        let raw = serde_json::value::to_raw_value(&serde_json::json!({
            "generation": params.generation,
            "suggestion": suggestion,
        }))
        .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        Ok(acp::ExtResponse::new(raw.into()))
    }

    async fn suggest_from_completed_turn(&self, session_id: &str) -> Option<String> {
        let (session, generation, context) = {
            let sessions = self.sessions.lock().await;
            let live = sessions.get(session_id)?;
            if live
                .turn_started
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .is_some()
            {
                return None;
            }
            let mut generations = self.turn_generation.lock().await;
            let turn = generations.get_mut(session_id)?;
            (
                Arc::clone(&live.session),
                turn.number,
                turn.follow_up.take()?,
            )
        };
        let suggestion = session
            .generate_follow_up_suggestions(&context.prompt, context.response.as_deref()?)
            .await?
            .primary;
        if suggestion.chars().any(char::is_control) {
            return None;
        }
        let generations = self.turn_generation.lock().await;
        generations
            .get(session_id)
            .filter(|turn| turn.number == generation && !session.is_closed())?;
        Some(suggestion)
    }

    /// Independent post-turn generation. This never calls ask_user and never
    /// opens another user turn; an unavailable suggestion is returned as null.
    pub(super) async fn handle_follow_up(
        &self,
        args: &acp::ExtRequest,
    ) -> acp::Result<acp::ExtResponse> {
        let params: FollowUpParams = serde_json::from_str(args.params.get())
            .map_err(|error| acp::Error::invalid_params().data(error.to_string()))?;
        if params.session_id.trim().is_empty()
            || params.prompt.trim().is_empty()
            || params.response.trim().is_empty()
            || params.prompt.chars().count() > 16_000
            || params.response.chars().count() > 24_000
        {
            return Err(acp::Error::invalid_params().data("invalid follow-up request"));
        }
        let session = {
            let sessions = self.sessions.lock().await;
            sessions
                .get(&params.session_id)
                .map(|live| Arc::clone(&live.session))
                .ok_or_else(|| acp::Error::invalid_params().data("unknown session id"))?
        };
        let suggestions = session
            .generate_follow_up_suggestions(&params.prompt, &params.response)
            .await;
        let raw =
            serde_json::value::to_raw_value(&serde_json::json!({ "suggestions": suggestions }))
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))?;
        Ok(acp::ExtResponse::new(raw.into()))
    }
}

#[cfg(test)]
#[path = "follow_up_tests.rs"]
mod tests;
