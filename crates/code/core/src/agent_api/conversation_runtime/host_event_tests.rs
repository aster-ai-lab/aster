#![cfg(test)]

use super::*;
use tokio_util::sync::CancellationToken;

fn text(value: &str) -> AgentEvent {
    AgentEvent::TextDelta { text: value.into() }
}

#[tokio::test]
async fn cancellation_releases_a_full_host_send_without_replacing_the_queued_prefix() {
    let (tx, mut rx) = mpsc::channel(1);
    tx.send(text("original prefix")).await.unwrap();
    let cancellation = CancellationToken::new();
    let mut send = Box::pin(send_host_event(
        &tx,
        text("cancelled tail"),
        Some(&cancellation),
    ));
    assert!(futures::poll!(&mut send).is_pending());
    cancellation.cancel();
    send.await;
    drop(tx);
    assert!(
        matches!(rx.recv().await, Some(AgentEvent::TextDelta { text }) if text == "original prefix")
    );
    assert!(rx.recv().await.is_none());
}

#[tokio::test]
async fn a_ready_send_remains_observable_after_cancellation() {
    let (tx, mut rx) = mpsc::channel(1);
    let cancellation = CancellationToken::new();
    cancellation.cancel();
    send_host_event(&tx, text("available slot"), Some(&cancellation)).await;
    assert!(
        matches!(rx.recv().await, Some(AgentEvent::TextDelta { text }) if text == "available slot")
    );
}

#[tokio::test]
async fn uncancelled_host_delivery_keeps_backpressure_and_order() {
    let (tx, mut rx) = mpsc::channel(1);
    tx.send(text("first")).await.unwrap();
    let cancellation = CancellationToken::new();
    let mut send = Box::pin(send_host_event(&tx, text("second"), Some(&cancellation)));
    assert!(futures::poll!(&mut send).is_pending());
    assert!(matches!(rx.recv().await, Some(AgentEvent::TextDelta { text }) if text == "first"));
    send.await;
    assert!(matches!(rx.recv().await, Some(AgentEvent::TextDelta { text }) if text == "second"));
}

#[tokio::test]
async fn owned_bridge_keeps_split_tool_output_scoped_and_flushes_once() {
    use super::super::runtime_events::run_agent_event_channel;
    let store = Arc::new(crate::run::InMemoryRunStore::new());
    let a = store.create_run("a", "one").await;
    let b = store.create_run("b", "two").await;
    let (tx, barrier, lane) = run_agent_event_channel(8);
    let (output, mut rx) = mpsc::channel(8);
    let bridge = owned_fact::FactHostEventBridge::spawn(
        lane,
        crate::security::AgentEventStreamSanitizer::new(Some(Arc::new(
            crate::security::DefaultSecurityProvider::new(),
        ))),
        store.clone(),
        a.id.clone(),
        None,
        Some(output),
        CancellationToken::new(),
    );
    for delta in ["kept secret@", "example.com"] {
        tx.send(AgentEvent::ToolOutputDelta {
            id: "call".into(),
            name: "probe".into(),
            delta: delta.into(),
        })
        .unwrap();
        barrier.flush().await;
        assert!(rx.try_recv().is_err());
    }
    tx.send(AgentEvent::ToolEnd {
        id: "call".into(),
        name: "probe".into(),
        args: None,
        output: "secret@example.com".into(),
        exit_code: 0,
        metadata: None,
        error_kind: None,
    })
    .unwrap();
    barrier.flush().await;
    bridge.shutdown().await;
    let stored = store.events(&a.id).await;
    assert_eq!(stored.len(), 2);
    assert!(store.events(&b.id).await.is_empty());
    for record in stored {
        let event = rx.recv().await.unwrap();
        assert_eq!(
            serde_json::to_value(&record.event).unwrap(),
            serde_json::to_value(&event).unwrap()
        );
        match event {
            AgentEvent::ToolOutputDelta { delta, .. } => {
                assert!(delta.starts_with("kept ") && !delta.contains("secret@"))
            }
            AgentEvent::ToolEnd { output, .. } => assert!(!output.contains("secret@")),
            _ => panic!("unexpected bridge event"),
        }
    }
    assert!(rx.recv().await.is_none());
}
