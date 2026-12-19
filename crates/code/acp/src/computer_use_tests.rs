use super::*;
#[test]
fn only_observations_can_return_images() -> Result<()> {
    let result = json!({"ok":true,"png":STANDARD.encode(b"\x89PNG\r\n\x1a\nfixture")});
    let observed = output(&result, true)?;
    assert_eq!(observed.images.len(), 1);
    assert!(observed.content.contains("one model step"));
    assert!(observed.content.contains("omitted from later history"));
    assert!(!observed.content.contains("fixture"));
    assert!(output(&result, false)?.images.is_empty());
    assert!(output(&json!({"ok":false}), true)?.images.is_empty());
    assert!(output(&json!({"ok":true,"png":"YQ=="}), true).is_err());
    Ok(())
}

#[test]
fn unconfirmed_input_is_distinct_from_denial() -> Result<()> {
    let uncertain = output(&json!({"ok":false,"unconfirmed":true}), false)?;
    let denied = output(&json!({"ok":false}), false)?;
    let delivered = output(&json!({"ok":true}), false)?;
    assert!(delivered.success);
    assert!(delivered.images.is_empty());
    assert!(delivered.content.contains("receipt contains no screenshot"));
    assert!(delivered
        .content
        .contains("computer_use with action observe"));
    assert!(delivered.content.contains("Observe to verify"));
    assert!(delivered.content.contains("Do not repeat"));
    assert!(!uncertain.success && !denied.success);
    assert!(uncertain.content.contains("may already have taken effect"));
    assert!(uncertain.content.contains("Do not repeat"));
    assert!(uncertain.images.is_empty());
    assert!(denied.content.contains("declined"));
    Ok(())
}

#[test]
fn missing_observation_is_recoverable_without_claiming_user_denial() -> Result<()> {
    let reply = json!({"ok":false,"requiresObservation":true});
    let result = output(&reply, false)?;
    assert!(!result.success);
    assert!(result.content.contains("No input sent"));
    assert!(result.content.contains("action observe"));
    assert!(result.images.is_empty());
    assert!(!output(&reply, true)?.content.contains("action observe"));
    Ok(())
}

#[tokio::test]
async fn text_only_models_never_request_a_frame() -> Result<()> {
    let root = tempfile::tempdir()?;
    let tool = ComputerUse {
        bridge: DocumentBridge::new(),
        session: "test".into(),
        text_only: true,
        local_approval: true,
    };
    let ctx = ToolContext::new(root.path().to_owned());
    let output = tool.execute(&json!({"action":"observe"}), &ctx).await?;
    assert!(!output.success);
    assert!(output.content.contains("vision model"));
    assert!(output.images.is_empty());
    Ok(())
}

#[test]
fn permission_and_capture_failures_do_not_imply_delivery() -> Result<()> {
    for (reason, label) in [
        ("screen", "Screen Recording"),
        ("input", "Accessibility"),
        ("capture", "capture"),
    ] {
        let result = output(&json!({"ok":false,"blocked":reason}), reason != "input")?;
        assert!(!result.success && result.images.is_empty());
        assert!(result.content.contains(label));
        assert!(!result.content.contains("may already"));
    }
    Ok(())
}

#[test]
fn fresh_frame_refusals_report_the_specific_pre_dispatch_blocker() -> Result<()> {
    for (reason, detail) in [("focus", "focused window"), ("changed", "pixels")] {
        let reply = json!({"ok":false,"blocked":reason,"requiresObservation":true});
        let result = output(&reply, false)?;
        assert!(!result.success && result.images.is_empty());
        assert!(result.content.contains(detail));
        assert!(result.content.contains("No input sent"));
        assert!(!result.content.contains("declined"));
    }
    Ok(())
}

#[tokio::test]
async fn combined_steps_require_host_owned_approval() -> Result<()> {
    let root = tempfile::tempdir()?;
    let ctx = ToolContext::new(root.path().to_owned());
    let mut tool = ComputerUse {
        bridge: DocumentBridge::new(),
        session: "test".into(),
        text_only: false,
        local_approval: false,
    };
    assert_eq!(
        tool.parameters()["properties"]["action"]["enum"],
        json!(["observe", "click", "text"])
    );
    let args = json!({"action":"click_then_observe","x":0.1,"y":0.2});
    assert!(!tool.execute(&args, &ctx).await?.success);
    tool.local_approval = true;
    assert!(tool.parameters()["properties"]["action"]["enum"]
        .as_array()
        .unwrap()
        .contains(&args["action"]));
    tool.text_only = true;
    assert!(!tool.execute(&args, &ctx).await?.success);
    Ok(())
}
