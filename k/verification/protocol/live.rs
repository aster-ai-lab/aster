use aster_core::permissions::{PermissionDecision, PermissionPolicy};
use aster_core::AgentProtocolChangeSetRequestV1;
use aster_core::{
    release::AgentReleaseManifest, Agent, AgentProtocolCommandV1, AgentProtocolHost,
    AgentProtocolRunIdentityV1, AgentProtocolRunStartV1, PlanningMode, SessionOptions,
    AGENT_PROTOCOL_V1,
};
use serde_json::json;
use std::{env, fs, time::Duration};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let manifest = AgentReleaseManifest::parse(&fs::read_to_string("../asset.acl")?)?;
    let agent = Agent::new(env::var("ASTER_CONFIG")?).await?;
    let mutation = std::path::Path::new("../write.txt").is_file();
    let checkpoint = fs::read_to_string("../checkpoint.txt").ok();
    let mut policy = PermissionPolicy {
        default_decision: PermissionDecision::Deny,
        ..PermissionPolicy::default()
    };
    if let Ok(address) = fs::read_to_string("../render.txt") {
        #[cfg(feature = "headless-search")]
        {
            use aster_search::{
                aster_use_browser::{PageRenderer, RenderRequest, WaitCondition},
                MoliPool,
            };
            assert!(address.starts_with("http://127.0.0.1:"));
            let opts = aster_core::config::HeadlessConfig {
                auto_download_moli: false,
                ..Default::default()
            };
            let file = aster_core::ensure_moli(&opts, Duration::from_secs(5)).await?;
            assert_eq!(
                file,
                std::path::Path::new(&env::var("ASTER_MOLI_EXECUTABLE")?)
            );
            let pool = MoliPool::from_executable(file);
            let rendered = pool
                .render(RenderRequest {
                    url: address.parse()?,
                    wait: WaitCondition::Load,
                    timeout_ms: 10000,
                    user_agent: None,
                    screenshot_path: None,
                })
                .await?;
            let (_, tail) = rendered
                .html
                .split_once("<p id=\"result\">")
                .ok_or("missing element")?;
            let (code, _) = tail.split_once("</p>").ok_or("unclosed element")?;
            assert!(!code.is_empty() && code.len() <= 64);
            fs::write("data/result.txt", code)?;
            policy = policy.allow("read(data/result.txt)");
        }
        #[cfg(not(feature = "headless-search"))]
        return Err(format!("Missing renderer for address of length {}", address.len()).into());
    }
    if let Ok(expected) = fs::read_to_string("../moli.txt") {
        #[cfg(feature = "headless-search")]
        {
            let opts = aster_core::config::HeadlessConfig {
                auto_download_moli: false,
                ..Default::default()
            };
            let info = aster_core::moli_runtime_info(Some(&opts));
            assert_eq!(info.version, aster_core::default_moli_version());
            assert_eq!(info.executable.as_deref(), Some(expected.as_str()));
            assert!(!info.auto_download && !info.packaged && info.target.is_some());
            let file = aster_core::ensure_moli(&opts, Duration::from_secs(5)).await?;
            assert_eq!(file, std::path::Path::new(&expected));
            let bytes = fs::read(&file)?;
            fs::write(&file, "modified")?;
            assert!(aster_core::ensure_moli(&opts, Duration::from_secs(5))
                .await
                .is_err());
            fs::write("data/result.txt", bytes)?;
            policy = policy.allow("read(data/result.txt)");
        }
        #[cfg(not(feature = "headless-search"))]
        return Err(format!(
            "Missing headless-search for fixture of length {}",
            expected.len()
        )
        .into());
    }
    if mutation {
        let code = fs::read_to_string("../write.txt")?;
        assert!(!code.is_empty() && code.bytes().all(|c| c.is_ascii_alphanumeric()));
        policy = policy
            .allow("write(parcel.txt)")
            .allow("bash(test -f parcel.txt)")
            .allow(&format!("bash(grep -Fxq {code} parcel.txt)"))
            .allow(&format!(
                "bash(test -f parcel.txt && grep -Fxq {code} parcel.txt)"
            ));
    }
    let storage = std::sync::Arc::new(
        aster_core::store::FileSessionStore::new(
            env::current_dir()?.parent().unwrap().join("snapshots"),
        )
        .await?,
    );
    let options = || {
        SessionOptions::new()
            .with_session_store(storage.clone())
            .with_planning_mode(PlanningMode::Disabled)
            .with_permission_policy(policy.clone())
            .with_confirmation_manager(std::sync::Arc::new(
                aster_core::hitl::AutoApproveConfirmation,
            ))
    };
    let session = agent
        .session_async(env::current_dir()?.display().to_string(), Some(options()))
        .await?;
    let command = AgentProtocolCommandV1::Start {
        request: AgentProtocolRunStartV1 {
            schema: AgentProtocolRunStartV1::SCHEMA.into(),
            identity: AgentProtocolRunIdentityV1 {
                schema: AgentProtocolRunIdentityV1::SCHEMA.into(),
                protocol: AGENT_PROTOCOL_V1.into(),
                agent_release_identity: manifest.artifact().digest().to_string(),
                session_id: session.session_id().to_string(),
                run_id: "live-1".into(),
            },
            request_id: "launch".into(),
            prompt: fs::read_to_string("../prompt.txt")?,
            models: None,
        },
    };
    let host = AgentProtocolHost::from_manifest(&manifest, session.into())?;
    let receipt = host.execute(&command).await?;
    let page = loop {
        let page = host.event_page(command.identity(), None, 64).await?;
        if page.state.is_terminal() {
            break page;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let replay = host.execute(&command).await?;
    let mut row = json!({"command":command,"receipt":receipt,"page":page,"replay":replay});
    if mutation {
        let query = AgentProtocolChangeSetRequestV1 {
            schema: AgentProtocolChangeSetRequestV1::SCHEMA.into(),
            identity: command.identity().clone(),
        };
        for _ in 0..100 {
            if let Ok(changes) = host.change_set_for(&query).await {
                row["changes"] = json!(changes);
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }
    let mut pages = Vec::new();
    if mutation || checkpoint.is_some() {
        pages.push(host.event_page(command.identity(), None, 1).await?);
    }
    let sid = &command.identity().session_id;
    // A terminal page may be visible while the host still holds the
    // session lease to persist the immutable workspace change set.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        match host.session().save().await {
            Ok(()) => break,
            Err(aster_core::CodeError::SessionBusy { .. })
                if tokio::time::Instant::now() < deadline =>
            {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Err(_) => std::process::exit(9),
        }
    }
    assert!(agent.close_session(sid).await);
    drop(host);
    if mutation || checkpoint.is_some() {
        let session = agent
            .resume_session_async(sid, options())
            .await
            .unwrap_or_else(|_| std::process::exit(10));
        let reopened = AgentProtocolHost::from_manifest(&manifest, session.into())?;
        let mut cursor = pages[0].next_after_event_sequence.unwrap();
        let last = page.next_after_event_sequence.unwrap();
        assert!(cursor == 0 && last > cursor && last < 64);
        loop {
            let part = reopened
                .event_page(command.identity(), Some(cursor), 3)
                .await?;
            let next = part.next_after_event_sequence.unwrap();
            pages.push(part);
            if cursor == last {
                break;
            }
            assert!(next > cursor && next <= last);
            cursor = next;
        }
        row["pages"] = json!(pages);
        if let Some(source) = checkpoint {
            let conflict = AgentProtocolCommandV1::Recover {
                request: aster_core::AgentProtocolRunRecoverV1 {
                    schema: aster_core::AgentProtocolRunRecoverV1::SCHEMA.into(),
                    request_id: "recover".into(),
                    identity: command.identity().clone(),
                    checkpoint_run_id: source,
                },
            };
            conflict.validate()?;
            row["conflict_rejected"] = json!(matches!(
                reopened.execute(&conflict).await,
                Err(aster_core::AgentProtocolHostError::Code(
                    aster_core::CodeError::RunIdentityConflict { .. }
                ))
            ));
        } else {
            let query = AgentProtocolChangeSetRequestV1 {
                schema: AgentProtocolChangeSetRequestV1::SCHEMA.into(),
                identity: command.identity().clone(),
            };
            let changes = reopened
                .change_set_for(&query)
                .await
                .unwrap_or_else(|_| std::process::exit(11));
            assert_eq!(row["changes"], json!(changes));
        }
        let result = reopened
            .execute(&command)
            .await
            .unwrap_or_else(|_| std::process::exit(12));
        result.validate_for(&command)?;
        assert!(result.replayed);
        assert!(agent.close_session(sid).await);
    }
    println!("{row}");
    Ok(())
}
