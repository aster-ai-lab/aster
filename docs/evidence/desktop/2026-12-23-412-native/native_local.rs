use aster_agent_acp::{AcpAgent, SpawnSpec};
use aster_agent_api::{Agent, SessionEvent, StartRequest};
use aster_proto::{ContentBlock, ItemKind, StopReason};
use std::{env, path::PathBuf};
use tokio::sync::mpsc;

fn prompt(s: &str) -> Vec<ContentBlock> {
    vec![ContentBlock::Text { text: s.into() }]
}
async fn end(events: &mut mpsc::UnboundedReceiver<SessionEvent>) -> String {
    while let Some(event) = events.recv().await {
        if let SessionEvent::Item(item) = event {
            match item.kind {
                ItemKind::TurnEnd { stop_reason, .. } => {
                    assert_eq!(stop_reason, StopReason::EndTurn);
                    return item.turn_id.expect("expected native marker");
                }
                ItemKind::Notice { text, .. } => eprintln!("notice: {text}"),
                _ => {}
            }
        }
    }
    panic!("no end")
}

fn assert_prefix(replay: &aster_agent_api::Transcript, prompts: &[&str]) {
    // Copied messages are child history, but the child did not execute the parent turns.
    let users = replay
        .items
        .iter()
        .filter_map(|i| match &i.kind {
            ItemKind::UserMessage { content } => Some(content.clone()),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(users, prompts.iter().map(|s| prompt(s)).collect::<Vec<_>>());
    let answers = replay
        .items
        .iter()
        .filter_map(|i| match &i.kind {
            ItemKind::AgentMessage { text, .. } => Some(text.as_str()),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(answers, vec!["fixture-response"; prompts.len()]);
}

#[tokio::test]
async fn real_fork() {
    let cwd = PathBuf::from(env::var_os("CASE_DIR").unwrap());
    let mut spec = SpawnSpec::new(env::var_os("CASE_ACP").unwrap());
    spec.cwd = Some(cwd.clone());
    spec.args = vec![
        "--desktop-catalog".into(),
        "--config".into(),
        env::var_os("CASE_CONFIG").unwrap(),
        "--cwd".into(),
        cwd.clone().into_os_string(),
    ];
    let agent = AcpAgent::new("aster", "Aster", spec);
    let (tx, mut rx) = mpsc::unbounded_channel();
    let parent = agent
        .start(
            StartRequest {
                cwd: cwd.clone(),
                options: Default::default(),
                content: prompt("first-001"),
            },
            tx,
        )
        .await
        .unwrap();
    let first = end(&mut rx).await;
    parent.send(prompt("second-002")).await.unwrap();
    let second = end(&mut rx).await;
    assert_ne!(first, second);
    eprintln!("native markers differ");
    let (tx, mut crx) = mpsc::unbounded_channel();
    let child = agent
        .fork(parent.native_id(), Some(&cwd), Some(&first), tx)
        .await
        .unwrap();
    assert_ne!(child.native_id(), parent.native_id());
    let replay = agent.read(child.native_id(), Some(&cwd)).await.unwrap();
    assert_prefix(&replay, &["first-001"]);
    let (tx, mut brx) = mpsc::unbounded_channel();
    let branch = agent
        .fork(parent.native_id(), Some(&cwd), Some(&first), tx)
        .await
        .unwrap();
    assert_ne!(branch.native_id(), child.native_id());
    let replay = agent.read(branch.native_id(), Some(&cwd)).await.unwrap();
    assert_prefix(&replay, &["first-001"]);
    branch.send(prompt("third-003-branch")).await.unwrap();
    end(&mut brx).await;
    branch.detach().await;
    child.send(prompt("third-003-child")).await.unwrap();
    end(&mut crx).await;
    parent.send(prompt("third-003-parent")).await.unwrap();
    end(&mut rx).await;
    child.detach().await;
    parent.detach().await;
    let original = agent.read(parent.native_id(), Some(&cwd)).await.unwrap();
    let ids = original
        .items
        .iter()
        .filter(|i| matches!(i.kind, ItemKind::TurnEnd { .. }))
        .map(|i| i.turn_id.clone().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(ids.len(), 3);
    assert_eq!(ids[0], first);
    assert_eq!(ids[1], second);
    let (tx, _) = mpsc::unbounded_channel();
    let historical = agent
        .fork(parent.native_id(), Some(&cwd), Some(&ids[1]), tx)
        .await
        .unwrap();
    let replay = agent
        .read(historical.native_id(), Some(&cwd))
        .await
        .unwrap();
    assert_prefix(&replay, &["first-001", "second-002"]);
    historical.detach().await;
    agent.shutdown().await;
}
