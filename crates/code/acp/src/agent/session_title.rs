use super::*;

impl AsterCodeAgent {
    /// Let the terminal display the title as soon as it is ready, independently
    /// of how long the first user turn takes to settle.
    pub(super) fn start_automatic_title(&self, session: &Arc<AgentSession>, user_text: &str) {
        let Some(client) = self.client.borrow().as_ref().map(Rc::downgrade) else {
            return;
        };
        let session = Arc::clone(session);
        let user_text: String = user_text.chars().take(4_000).collect();
        tokio::task::spawn_local(async move {
            let Some(title) = session
                .generate_first_turn_title(&user_text, tokio_util::sync::CancellationToken::new())
                .await
            else {
                return;
            };
            if session.is_closed() {
                return;
            }
            let Some(client) = client.upgrade() else {
                return;
            };
            let id = session.session_id().to_owned();
            let workspace = session.workspace().to_owned();
            let title = tokio::task::spawn_blocking(move || {
                aster_core::session_folder::save_automatic_title(&workspace, &id, &title)
            })
            .await;
            match title {
                Ok(Ok(Some(title))) => {
                    send_automatic_title(
                        &client,
                        &acp::SessionId::new(session.session_id()),
                        &title,
                    )
                    .await;
                }
                Ok(Ok(None)) => {}
                Ok(Err(error)) => tracing::warn!(%error, "could not save automatic session title"),
                Err(error) => tracing::warn!(%error, "automatic session title worker failed"),
            }
        });
    }

    pub(super) async fn emit_automatic_title(&self, session_id: &acp::SessionId, title: &str) {
        let client = self.client.borrow().clone();
        if let Some(client) = client {
            send_automatic_title(&client, session_id, title).await;
        }
    }
}

async fn send_automatic_title(
    client: &acp::AgentSideConnection,
    session_id: &acp::SessionId,
    title: &str,
) {
    super::emit::send_session_update(
        client,
        session_id,
        acp::Meta::new(),
        serde_json::json!({
            "sessionUpdate": "session_summary_generated",
            "session_summary": title,
        }),
    )
    .await;
}
