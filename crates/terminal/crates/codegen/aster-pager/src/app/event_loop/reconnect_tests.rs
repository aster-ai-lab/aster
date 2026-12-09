use super::*;
use crate::app::agent::AgentId;
use aster_acp_lib::{AcpAgentMessage, acp_channels};

#[tokio::test]
async fn reconnect_reports_healthy_load_before_stalled_load_times_out() {
    let (client, mut backend) = acp_channels();
    let (updates_tx, mut updates_rx) = tokio::sync::mpsc::unbounded_channel();
    let workspace = tempfile::tempdir().unwrap();
    let load_plans = [(AgentId(0), "stalled"), (AgentId(1), "healthy")]
        .into_iter()
        .map(|(id, session_id)| {
            (
                id,
                ReconnectLoadPlan {
                    session_id: acp::SessionId::new(session_id),
                    cwd: workspace.path().to_owned(),
                    meta: serde_json::json!({}),
                },
            )
        })
        .collect();
    let worker = tokio::spawn(reinitialize_connection(
        client.tx,
        crate::acp::ReconnectInitializeTemplate::default(),
        load_plans,
        updates_tx,
    ));

    let Some(AcpAgentMessage::Initialize(initialize)) =
        tokio::time::timeout(Duration::from_secs(5), backend.rx.recv())
            .await
            .unwrap()
    else {
        panic!("expected initialization");
    };
    initialize
        .response_tx
        .send(Ok(acp::InitializeResponse::new(acp::ProtocolVersion::V1)))
        .unwrap();
    let Some(AcpAgentMessage::Authenticate(authenticate)) =
        tokio::time::timeout(Duration::from_secs(5), backend.rx.recv())
            .await
            .unwrap()
    else {
        panic!("expected authentication");
    };
    authenticate
        .response_tx
        .send(Ok(acp::AuthenticateResponse::new()))
        .unwrap();
    assert!(matches!(
        updates_rx.recv().await,
        Some(ReconnectUpdate::Initialized)
    ));

    let mut stalled = None;
    for _ in 0..2 {
        let Some(AcpAgentMessage::LoadSession(load)) =
            tokio::time::timeout(Duration::from_secs(5), backend.rx.recv())
                .await
                .unwrap()
        else {
            panic!("expected both load requests while one stalls");
        };
        if load.request.session_id.0.as_ref() == "healthy" {
            load.response_tx
                .send(Ok(acp::LoadSessionResponse::new()))
                .unwrap();
        } else {
            assert_eq!(load.request.session_id.0.as_ref(), "stalled");
            stalled = Some(load.response_tx);
        }
    }
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(5), updates_rx.recv())
            .await
            .unwrap(),
        Some(ReconnectUpdate::Loaded {
            agent_id: AgentId(1),
            result: Ok(_),
            ..
        })
    ));
    assert!(updates_rx.try_recv().is_err());

    tokio::time::pause();
    tokio::time::advance(RECONNECT_REQUEST_TIMEOUT + Duration::from_millis(1)).await;
    assert!(matches!(
        updates_rx.recv().await,
        Some(ReconnectUpdate::Loaded { agent_id: AgentId(0), result: Err(reason), .. })
            if reason.contains("timed out")
    ));
    assert!(
        stalled
            .unwrap()
            .send(Ok(acp::LoadSessionResponse::new()))
            .is_err(),
        "a response after this tab's deadline cannot resolve another reload"
    );
    worker.await.unwrap();
    assert!(updates_rx.recv().await.is_none());
}

#[test]
fn reconnect_keeps_failed_queue_parked_and_ignores_stale_success() {
    let mut app = crate::app::app_view::tests::test_app();
    let id = AgentId(0);
    app.active_view = ActiveView::Agent(id);
    let mut agent = crate::test_util::make_agent_view(Some("session"), "/work");
    agent.session.enqueue_prompt("held draft".to_owned());
    agent
        .scrollback
        .push_block(crate::scrollback::block::RenderBlock::user_prompt(
            "old history",
        ));
    agent.begin_session_reload(1);
    app.agents.insert(id, agent);

    assert!(apply_reconnect_load(&mut app, id, 1, Err("reload timed out".to_owned())).is_empty());
    assert!(!app.agents[&id].accepts_replayed_update());
    assert_eq!(app.agents[&id].scrollback.len(), 2);
    assert!(dispatch::dispatch(Action::DrainQueue, &mut app).is_empty());
    assert_eq!(app.agents[&id].session.queue_len(), 1);

    let agent = app.agents.get_mut(&id).unwrap();
    agent.crash_interrupted_turn = true;
    agent.begin_session_reload(2);
    let stale = acp::LoadSessionResponse::new().meta(
        serde_json::json!({"activeGoalResumable": true})
            .as_object()
            .cloned(),
    );
    assert!(apply_reconnect_load(&mut app, id, 1, Ok(stale)).is_empty());
    assert!(app.agents[&id].crash_interrupted_turn);
    assert_eq!(app.agents[&id].crash_auto_resume_count, 0);
    assert!(app.agents[&id].session_reload.is_some());

    let effects = apply_reconnect_load(&mut app, id, 2, Ok(acp::LoadSessionResponse::new()));
    assert!(matches!(
        effects.as_slice(),
        [Effect::SendPrompt { agent_id: AgentId(0), text, .. }] if text == "held draft"
    ));
    assert_eq!(app.agents[&id].session.queue_len(), 0);
}

#[test]
fn failed_reload_schedules_backoff_retry_and_drains_background_tab_on_recovery() {
    let mut app = crate::app::app_view::tests::test_app();
    let active_id = AgentId(0);
    let bg_id = AgentId(1);
    app.active_view = ActiveView::Agent(active_id);
    app.agents.insert(
        active_id,
        crate::test_util::make_agent_view(Some("s0"), "/work"),
    );
    let mut bg = crate::test_util::make_agent_view(Some("s1"), "/work");
    bg.session.id = bg_id;
    bg.session.enqueue_prompt("bg queued".to_owned());
    bg.begin_session_reload(1);
    app.agents.insert(bg_id, bg);

    assert!(
        apply_reconnect_load(&mut app, bg_id, 1, Err("reload timed out".to_owned())).is_empty()
    );
    assert!(app.agents[&bg_id].session_reload_failed);
    let retry_at = app.agents[&bg_id]
        .session_reload_retry_at
        .expect("backoff retry must be scheduled");
    assert!(
        app.needs_animation(),
        "scheduled reload retry must keep animation tick alive"
    );

    let effects = reconcile_overdue_reload_retries(&mut app, retry_at)
        .expect("overdue retry must emit RetrySessionReload");
    let retry_gen = match effects.as_slice() {
        [
            Effect::RetrySessionReload {
                agent_id,
                generation,
                ..
            },
        ] => {
            assert_eq!(*agent_id, bg_id);
            *generation
        }
        other => panic!("expected RetrySessionReload, got {other:?}"),
    };
    let effects = apply_reconnect_load(
        &mut app,
        bg_id,
        retry_gen,
        Ok(acp::LoadSessionResponse::new()),
    );
    assert!(!app.agents[&bg_id].session_reload_failed);
    assert!(
        matches!(
            effects.as_slice(),
            [Effect::SendPrompt { agent_id, text, .. }] if *agent_id == bg_id && text == "bg queued"
        ),
        "background tab must drain queued prompts once reload recovers, got {effects:?}"
    );
}
