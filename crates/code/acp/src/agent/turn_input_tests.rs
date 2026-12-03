#![cfg(test)]

use super::*;
use acp::Agent as _;
use std::future::Future;

#[tokio::test]
async fn cancel_wakes_the_turn_before_registry_cleanup() {
    for prompt_id in [None, Some("active")] {
        let agent = AsterCodeAgent::new(tests::test_launch(None));
        agent.turn_generation.lock().await.insert(
            "blocked".into(),
            TurnGeneration {
                number: 1,
                prompt_id: Some("active".into()),
                ..Default::default()
            },
        );
        let registry = agent.sessions.lock().await;
        let notified = agent.turn_cancel.notified();
        tokio::pin!(notified);
        let mut meta = acp::Meta::new();
        if let Some(prompt_id) = prompt_id {
            meta.insert("promptId".into(), prompt_id.into());
        }
        let cancel = agent
            .cancel(acp::CancelNotification::new(acp::SessionId::new("blocked")).meta(Some(meta)));
        tokio::pin!(cancel);
        tokio::time::timeout(std::time::Duration::from_millis(150), async {
            tokio::select! {
                _ = &mut notified => {},
                result = &mut cancel => panic!("registry cleanup must still be waiting: {result:?}"),
            }
        })
        .await
        .expect(
            "recorded cancellation must wake the running turn without waiting for registry cleanup",
        );
        drop(registry);
        cancel.await.unwrap();
    }
}

#[tokio::test]
async fn stale_cancel_cannot_mark_the_next_generation() {
    let agent = AsterCodeAgent::new(tests::test_launch(None));
    let id = acp::SessionId::new("session");
    agent.turn_generation.lock().await.insert(
        id.0.to_string(),
        TurnGeneration {
            number: 2,
            prompt_id: Some("next".into()),
            ..Default::default()
        },
    );
    let cancel = |prompt: &str| {
        acp::CancelNotification::new(id.clone())
            .meta(serde_json::json!({"promptId": prompt}).as_object().cloned())
    };
    agent.cancel(cancel("previous")).await.unwrap();
    assert!(agent.cancelled_generation.lock().await.is_empty());
    agent.cancel(cancel("next")).await.unwrap();
    assert!(agent.turn_was_cancelled(id.0.as_ref(), 2).await);
    agent
        .turn_generation
        .lock()
        .await
        .get_mut(id.0.as_ref())
        .unwrap()
        .prompt_id = None;
    agent.cancelled_generation.lock().await.clear();
    agent.cancel(cancel("next")).await.unwrap();
    assert!(agent.cancelled_generation.lock().await.is_empty());
    agent
        .cancel(acp::CancelNotification::new(id.clone()))
        .await
        .unwrap();
    assert!(agent.turn_was_cancelled(id.0.as_ref(), 2).await);
}

#[tokio::test]
async fn malformed_cancel_target_does_not_cancel() {
    let agent = AsterCodeAgent::new(tests::test_launch(None));
    for target in [
        serde_json::Value::Null,
        serde_json::json!(true),
        serde_json::json!(1),
        serde_json::json!(""),
        serde_json::json!({}),
    ] {
        let error = agent
            .cancel(
                acp::CancelNotification::new(acp::SessionId::new("session"))
                    .meta(serde_json::json!({"promptId": target}).as_object().cloned()),
            )
            .await
            .unwrap_err();
        assert_eq!(serde_json::to_value(error).unwrap()["code"], -32602);
        assert!(agent.cancelled_generation.lock().await.is_empty());
    }
}

#[tokio::test]
async fn send_now_cancels_before_waiting_for_the_previous_turn_permit() {
    for (meta, cancelled) in [
        (serde_json::json!({"sendNow": true}), true),
        (serde_json::json!({"sendNow": false}), false),
        (serde_json::json!({}), false),
    ] {
        let root = tempfile::tempdir().unwrap();
        let mut launch = tests::test_launch(Some(root.path().join("sessions")));
        launch.workspace = root.path().to_owned();
        let agent = AsterCodeAgent::new(launch);
        let id = agent
            .new_session(acp::NewSessionRequest::new(root.path()))
            .await
            .unwrap()
            .session_id;
        agent.turn_generation.lock().await.insert(
            id.0.to_string(),
            TurnGeneration {
                number: 11,
                ..Default::default()
            },
        );
        let (queue, session) = {
            let sessions = agent.sessions.lock().await;
            let live = sessions.get(id.0.as_ref()).unwrap();
            (Arc::clone(&live.turn_queue), Arc::clone(&live.session))
        };
        let _previous_turn = queue.acquire_owned().await.unwrap();
        let request = acp::PromptRequest::new(
            id.clone(),
            vec![acp::ContentBlock::Text(acp::TextContent::new(
                "exact next message",
            ))],
        )
        .meta(meta.as_object().cloned());
        let mut next = Box::pin(agent.prompt(request));
        assert!(
            std::future::poll_fn(|cx| std::task::Poll::Ready(next.as_mut().poll(cx).is_pending()))
                .await
        );
        assert_eq!(
            agent
                .cancelled_generation
                .lock()
                .await
                .get(id.0.as_ref())
                .copied(),
            cancelled.then_some(11)
        );
        drop(next);
        session.close().await;
    }
}

#[tokio::test]
async fn malformed_send_now_is_refused_without_cancelling_a_turn() {
    let root = tempfile::tempdir().unwrap();
    let mut launch = tests::test_launch(Some(root.path().join("sessions")));
    launch.workspace = root.path().to_owned();
    let agent = AsterCodeAgent::new(launch);
    let id = agent
        .new_session(acp::NewSessionRequest::new(root.path()))
        .await
        .unwrap()
        .session_id;
    for value in [
        serde_json::json!("true"),
        serde_json::json!(1),
        serde_json::Value::Null,
    ] {
        let request = acp::PromptRequest::new(
            id.clone(),
            vec![acp::ContentBlock::Text(acp::TextContent::new(
                "must not run",
            ))],
        )
        .meta(serde_json::json!({"sendNow": value}).as_object().cloned());
        let result =
            tokio::time::timeout(std::time::Duration::from_secs(2), agent.prompt(request)).await;
        let error = result
            .expect("invalid send-now metadata must be refused before work")
            .unwrap_err();
        assert!(error
            .data
            .unwrap()
            .as_str()
            .unwrap()
            .contains("sendNow must be a boolean"));
        assert!(agent.cancelled_generation.lock().await.is_empty());
    }
}

#[test]
fn direct_bash_metadata_is_never_reinterpreted_as_model_text() {
    for command in [
        serde_json::json!("printf direct-command"),
        serde_json::Value::Null,
        serde_json::json!(17),
        serde_json::json!({"command": "printf direct-command"}),
    ] {
        let block = acp::TextContent::new("text must not replace command intent").meta(
            serde_json::json!({"bash_command": command})
                .as_object()
                .cloned(),
        );
        let error = AsterCodeAgent::prompt_content(&[
            acp::ContentBlock::Text(acp::TextContent::new("ordinary prefix")),
            acp::ContentBlock::Text(block),
        ])
        .unwrap_err();
        assert_eq!(
            serde_json::to_value(error).unwrap()["data"],
            "Direct shell commands are unavailable with the Code backend."
        );
    }
}

#[test]
fn ordinary_text_and_unrelated_metadata_preserve_exact_user_bytes() {
    let text = "  中文 e\u{301}\nordinary text  ";
    let block = acp::TextContent::new(text).meta(
        serde_json::json!({"client_label": "text"})
            .as_object()
            .cloned(),
    );
    let (actual, attachments) =
        AsterCodeAgent::prompt_content(&[acp::ContentBlock::Text(block)]).unwrap();
    assert_eq!(actual, text);
    assert!(attachments.is_empty());
}

#[tokio::test]
async fn send_now_rejected_by_full_queue_does_not_cancel_active_turn() {
    let root = tempfile::tempdir().unwrap();
    let mut launch = tests::test_launch(Some(root.path().join("sessions")));
    launch.workspace = root.path().to_owned();
    let agent = AsterCodeAgent::new(launch);
    let id = agent
        .new_session(acp::NewSessionRequest::new(root.path()))
        .await
        .unwrap()
        .session_id;
    agent.turn_generation.lock().await.insert(
        id.0.to_string(),
        TurnGeneration {
            number: 7,
            ..Default::default()
        },
    );
    let (queue, session) = {
        let sessions = agent.sessions.lock().await;
        let live = sessions.get(id.0.as_ref()).unwrap();
        (Arc::clone(&live.turn_queue), Arc::clone(&live.session))
    };
    let _active = queue.acquire_owned().await.unwrap();
    let mut held_slots = Vec::with_capacity(MAX_QUEUED_PROMPTS);
    for _ in 0..MAX_QUEUED_PROMPTS {
        held_slots.push(queue.reserve().expect("slot within cap"));
    }

    let request = acp::PromptRequest::new(
        id.clone(),
        vec![acp::ContentBlock::Text(acp::TextContent::new("overflow"))],
    )
    .meta(serde_json::json!({"sendNow": true}).as_object().cloned());
    let err = agent.prompt(request).await.unwrap_err();
    assert!(
        err.data
            .as_ref()
            .and_then(|v| v.as_str())
            .is_some_and(|text| text.contains("prompt queue is full")),
        "unexpected error: {err:?}"
    );
    assert!(
        agent.cancelled_generation.lock().await.is_empty(),
        "a rejected sendNow prompt must not cancel the active turn"
    );

    drop(held_slots);
    session.close().await;
}

#[tokio::test]
async fn output_schema_on_inspection_command_fails_before_cancelling_or_bumping_generation() {
    let root = tempfile::tempdir().unwrap();
    let mut launch = tests::test_launch(Some(root.path().join("sessions")));
    launch.workspace = root.path().to_owned();
    let agent = AsterCodeAgent::new(launch);
    let id = agent
        .new_session(acp::NewSessionRequest::new(root.path()))
        .await
        .unwrap()
        .session_id;
    agent.turn_generation.lock().await.insert(
        id.0.to_string(),
        TurnGeneration {
            number: 3,
            ..Default::default()
        },
    );

    let request = acp::PromptRequest::new(
        id.clone(),
        vec![acp::ContentBlock::Text(acp::TextContent::new("/tasks"))],
    )
    .meta(
        serde_json::json!({
            "sendNow": true,
            "outputSchema": {"type": "object", "properties": {}}
        })
        .as_object()
        .cloned(),
    );
    let err = agent.prompt(request).await.unwrap_err();
    assert!(
        err.data
            .as_ref()
            .and_then(|v| v.as_str())
            .is_some_and(|text| text.contains("ordinary model turns")),
        "unexpected error: {err:?}"
    );
    assert!(agent.cancelled_generation.lock().await.is_empty());
    assert_eq!(
        agent
            .turn_generation
            .lock()
            .await
            .get(id.0.as_ref())
            .unwrap()
            .number,
        3
    );
}
