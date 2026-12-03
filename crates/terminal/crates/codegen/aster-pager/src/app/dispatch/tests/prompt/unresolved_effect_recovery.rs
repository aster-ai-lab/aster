use super::*;

#[test]
fn unresolved_effect_keeps_the_failure_and_offers_review_before_a_new_session() {
    for (error, needs_review) in [
        (
            "tool_effect_unresolved: 1 invocation obligation(s) require identity-bound reconciliation; local scans, final text, and ordinary waivers cannot discharge them.",
            true,
        ),
        ("Connection reset by peer", false),
    ] {
        let mut app = test_app_with_agent();
        let id = AgentId(0);
        let agent = app.agents.get_mut(&id).unwrap();
        agent.session.state = AgentState::TurnRunning;
        agent.turn_started_at = Some(std::time::Instant::now());
        dispatch(
            Action::TaskComplete(TaskResult::PromptResponse {
                agent_id: id,
                result: Err(error.into()),
                http_status: None,
                prompt_id: None,
            }),
            &mut app,
        );
        let scrollback = &agent_ref(&app, id).scrollback;
        assert!((0..scrollback.len()).any(|index| matches!(
            scrollback.entry(index).map(|entry| &entry.block),
            Some(RenderBlock::SessionEvent(event))
                if matches!(&event.event, SessionEvent::TurnFailed { error: actual, .. } if actual == error)
        )));
        let review_hint = (0..scrollback.len()).any(|index| {
            matches!(
                scrollback.entry(index).map(|entry| &entry.block),
                Some(RenderBlock::System(message))
                    if message.text.contains("draft a workspace review")
                        && message.text.contains("/recover")
                        && message.text.contains("keeps the unconfirmed effects")
            )
        });
        assert_eq!(review_hint, needs_review);
        assert_eq!(app.agents.len(), 1);
    }
}

#[test]
fn recover_opens_a_review_draft_in_the_source_workspace_without_sending_it() {
    use crate::app::ScreenMode;
    use crate::app::actions::PermissionModeKind;
    use crate::app::app_view::WorktreeMode;

    for (screen_mode, yolo, auto) in [
        (ScreenMode::Fullscreen, true, false),
        (ScreenMode::Inline, false, true),
        (ScreenMode::Minimal, true, false),
    ] {
        let mut app = test_app_with_agent();
        app.is_aster = true;
        app.screen_mode = screen_mode;
        app.default_yolo = yolo;
        app.auto_mode_gate = auto;
        app.new_session_worktree_mode = WorktreeMode::Always;
        let source = AgentId(0);
        let workspace = app.cwd.join("source workspace");
        let agent = app.agents.get_mut(&source).unwrap();
        agent.session.cwd = workspace.clone();
        agent.session.set_yolo_mode_for_test(yolo);
        agent.session.set_auto_mode_for_test(auto);
        agent.current_branch = Some("main".into());
        agent
            .scrollback
            .push_block(RenderBlock::user_prompt("Prior prompt"));
        agent
            .scrollback
            .push_block(RenderBlock::system("Prior tool output"));

        let effects = dispatch(Action::SendPrompt("/recover".into()), &mut app);
        let recovered = AgentId(1);
        assert_eq!(app.active_view, ActiveView::Agent(recovered));
        let mut creates = effects.iter().filter_map(|effect| match effect {
            Effect::CreateSession {
                agent_id,
                cwd,
                permission_mode_override: Some(PermissionModeKind::Ask),
                preferred_session_id,
                ..
            } => Some((*agent_id, cwd, preferred_session_id.as_deref())),
            _ => None,
        });
        let (created, cwd, session_id) = creates.next().expect("fresh session creation");
        assert_eq!((created, cwd), (recovered, &workspace));
        assert_ne!(session_id.expect("minted fresh id"), "test-session");
        assert!(creates.next().is_none());
        assert!(
            effects.iter().all(|effect| matches!(
                effect,
                Effect::CreateSession { .. } | Effect::UnregisterActiveSession { .. }
            )),
            "unexpected effect {effects:?}"
        );

        let draft = "Perform a read-only review of workspace changes from session test-session. Report what is confirmed and wait for approval before repeating the interrupted operation or changing files.";
        let fresh = agent_ref(&app, recovered);
        assert_eq!(fresh.prompt.text(), draft);
        assert!(!fresh.session.is_worktree);
        assert!(!fresh.session.is_yolo() && !fresh.session.is_auto());
        assert_eq!(app.default_yolo, yolo);
        if screen_mode != ScreenMode::Minimal {
            assert!(scrollback_has_system_text(
                &app,
                source,
                "Prior tool output"
            ));
            let original = agent_ref(&app, source);
            assert_eq!(original.session.is_yolo(), yolo);
            assert_eq!(original.session.is_auto(), auto);
        }
        let after_create = dispatch(
            Action::TaskComplete(TaskResult::SessionCreated {
                agent_id: recovered,
                session_id: acp::SessionId::new(session_id.unwrap().to_owned()),
                models: None,
                modes: None,
            }),
            &mut app,
        );
        assert!(
            !after_create.iter().any(|effect| matches!(
                effect,
                Effect::SendPrompt { .. }
                    | Effect::SendPromptNow { .. }
                    | Effect::SendPromptBlocks { .. }
            )),
            "draft sent after creation: {after_create:?}"
        );
        let fresh = agent_ref(&app, recovered);
        assert_eq!(fresh.prompt.text(), draft);
        assert_eq!(fresh.session.queue_len(), 0);
        assert!(fresh.pending_first_prompt.is_none());
    }
}

#[test]
fn recover_refuses_running_cancelling_and_loading_sources() {
    for (state, loading) in [
        (AgentState::TurnRunning, false),
        (AgentState::TurnCancelling, false),
        (AgentState::Idle, true),
    ] {
        let mut app = test_app_with_agent();
        let id = AgentId(0);
        let agent = app.agents.get_mut(&id).unwrap();
        agent.session.state = state;
        agent.session.loading_replay = loading;
        let effects = dispatch(Action::SendPrompt("/recover".into()), &mut app);
        assert!(effects.is_empty(), "{effects:?}");
        assert_eq!(app.active_view, ActiveView::Agent(id));
        assert_eq!(agent_ref(&app, id).session.queue_len(), 0);
        assert!(scrollback_has_system_text(
            &app,
            id,
            "Wait for the current session to settle"
        ));
    }
}

#[test]
fn recover_without_a_source_stays_on_welcome_or_the_empty_session() {
    let mut welcome = test_app();
    let effects = dispatch(Action::SendPrompt("/recover".into()), &mut welcome);
    assert!(effects.is_empty(), "{effects:?}");
    assert_eq!(welcome.active_view, ActiveView::Welcome);
    assert!(welcome.agents.is_empty());
    assert!(welcome.deferred_startup.prompt.is_none());

    let mut empty = test_app_with_agent();
    let id = AgentId(0);
    let effects = dispatch(Action::SendPrompt("/recover".into()), &mut empty);
    assert!(effects.is_empty(), "{effects:?}");
    assert_eq!(empty.active_view, ActiveView::Agent(id));
    assert!(scrollback_has_system_text(
        &empty,
        id,
        "Open an interrupted session"
    ));
}

#[test]
fn cold_restore_advertises_recover_only_for_an_unresolved_invocation() {
    for interrupted_turn_unresolved_tool in [true, false] {
        let mut app = test_app_with_agent();
        let id = AgentId(0);
        let effects = dispatch(
            Action::TaskComplete(TaskResult::SessionLoaded {
                agent_id: id,
                session_id: acp::SessionId::new("test-session"),
                models: None,
                modes: None,
                code_restored: false,
                restore_summary: None,
                restore_degree: None,
                interrupted_turn_unresolved_tool,
                running_prompt_id: None,
            }),
            &mut app,
        );
        assert_eq!(
            scrollback_has_system_text(
                &app,
                id,
                "Interrupted turn stopped before an unresolved tool boundary. Use /recover"
            ),
            interrupted_turn_unresolved_tool,
        );
        assert!(!effects.iter().any(|effect| matches!(
            effect,
            Effect::SendPrompt { .. } | Effect::ResumeInterruptedTurn { .. }
        )));
    }
}
