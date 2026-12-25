use aster_core::{
    permissions::{PermissionDecision, PermissionPolicy},
    release::AgentReleaseManifest,
    Agent, AgentProtocolCommandV1, AgentProtocolHost, AgentProtocolRunCancelV1,
    AgentProtocolRunIdentityV1, AgentProtocolRunStartV1, PlanningMode, SessionOptions,
    AGENT_PROTOCOL_V1,
};
use serde_json::json;
use std::{
    env, fs,
    sync::Arc,
    time::{Duration, Instant},
};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let manifest = AgentReleaseManifest::parse(&fs::read_to_string("../asset.acl")?)?;
    let agent = Agent::new(env::var("ASTER_CONFIG")?).await?;
    let policy = PermissionPolicy {
        default_decision: PermissionDecision::Deny,
        ..PermissionPolicy::default()
    }
    .allow("bash(sleep 30)");
    let options = SessionOptions::new()
        .with_planning_mode(PlanningMode::Disabled)
        .with_permission_policy(policy)
        .with_confirmation_manager(Arc::new(aster_core::hitl::AutoApproveConfirmation));
    let session = agent
        .session_async(env::current_dir()?.display().to_string(), Some(options))
        .await?;
    let identity = AgentProtocolRunIdentityV1 {
        schema: AgentProtocolRunIdentityV1::SCHEMA.into(),
        protocol: AGENT_PROTOCOL_V1.into(),
        agent_release_identity: manifest.artifact().digest().to_string(),
        session_id: session.session_id().into(),
        run_id: "cancel-1".into(),
    };
    let start = AgentProtocolCommandV1::Start {
        request: AgentProtocolRunStartV1 {
            schema: AgentProtocolRunStartV1::SCHEMA.into(),
            request_id: "launch".into(),
            identity: identity.clone(),
            prompt: fs::read_to_string("../prompt.txt")?,
            models: None,
        },
    };
    let command = AgentProtocolCommandV1::Cancel {
        request: AgentProtocolRunCancelV1 {
            schema: AgentProtocolRunCancelV1::SCHEMA.into(),
            request_id: "stop".into(),
            identity: identity.clone(),
            reason: "test".into(),
        },
    };
    let host = AgentProtocolHost::from_manifest(&manifest, session.into())?;
    let initial = host.execute(&start).await?;
    loop {
        let page = host.event_page(&identity, None, 64).await?;
        if page.state.is_terminal() {
            std::process::exit(7);
        }
        if page
            .events
            .iter()
            .any(|record| record.event.event_type.as_str() == "tool_execution_start")
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    tokio::time::sleep(Duration::from_millis(200)).await;
    let before = Instant::now();
    let receipt = match host.execute(&command).await {
        Ok(receipt) => receipt,
        Err(error)
            if error.runtime_code() == "aster.code.agent_protocol.run_cancellation_pending" =>
        {
            std::process::exit(20);
        }
        Err(error) => return Err(error.into()),
    };
    let elapsed = before.elapsed().as_millis();
    let replay = host.execute(&command).await?;
    let page = host.event_page(&identity, None, 64).await?;
    println!(
        "{}",
        json!({"start":start,"initial":initial,"command":command,"receipt":receipt,
                         "page":page,"replay":replay,"cancel_ms":elapsed})
    );
    Ok(())
}
