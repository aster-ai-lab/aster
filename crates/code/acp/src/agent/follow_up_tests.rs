use super::*;

#[test]
fn follow_up_method_is_a_closed_exact_extension() {
    assert_eq!(
        HostMethod::parse("aster/followup/generate"),
        Some(HostMethod::FollowUp)
    );
    assert_eq!(HostMethod::FollowUp.as_str(), "aster/followup/generate");
    assert_eq!(HostMethod::parse("aster/followup/generate/extra"), None);
    assert_eq!(
        HostMethod::parse("aster/suggestPrompt"),
        Some(HostMethod::SuggestPrompt)
    );
    assert_eq!(HostMethod::parse("aster/suggestPrompt/extra"), None);
}

#[tokio::test]
async fn prompt_suggestion_without_a_settled_turn_is_empty() {
    use acp::Agent as _;

    let root = tempfile::tempdir().unwrap();
    let mut launch = crate::agent::tests::test_launch(Some(root.path().join("store")));
    launch.workspace = root.path().to_owned();
    let agent = AsterCodeAgent::new(launch);
    let session = agent
        .new_session(acp::NewSessionRequest::new(root.path()))
        .await
        .unwrap();
    let params = serde_json::value::to_raw_value(&serde_json::json!({
        "sessionId": session.session_id,
        "generation": 28,
        "model": null,
    }))
    .unwrap();
    let response = agent
        .ext_method(acp::ExtRequest::new("aster/suggestPrompt", params.into()))
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(response.0.get()).unwrap(),
        serde_json::json!({"suggestion": null, "generation": 28})
    );
}

#[tokio::test]
async fn unknown_session_cannot_generate_follow_up_questions() {
    let agent = AsterCodeAgent::new(crate::agent::tests::test_launch(None));
    let params = serde_json::value::to_raw_value(&serde_json::json!({
        "sessionId": "missing",
        "prompt": "Fix the bug",
        "response": "The bug is fixed"
    }))
    .unwrap();
    let error = agent
        .handle_follow_up(&acp::ExtRequest::new(
            "aster/followup/generate",
            params.into(),
        ))
        .await;
    assert!(error.is_err());
}
