//! Bridge a leader IPC connection into an `AcpClientChannel`.
//!
//! Adapts the leader's raw JSON string channels into the typed ACP channel interface.
//! Reuses `ClientSideConnection` from `agent_client_protocol` for JSON-RPC ser/deser.

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::Arc;
use std::thread;

use anyhow::Result;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, simplex};
use tokio::sync::{Mutex as TokioMutex, mpsc};
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};
use tokio_util::sync::CancellationToken;

use agent_client_protocol as acp;
use aster_acp_lib::{
    AcpAgentMessage, AcpClientChannel, AcpGatewayReceiver, AcpGatewaySender, LineBufferedRead,
    acp_channels, acp_internal_error,
};
pub use aster_shell::leader::ConnectionStatus;
use aster_shell::leader::{LeaderConnection, LeaderReconnector, ReconnectPolicy};

const MAX_BUF: usize = 8 * 1024 * 1024;

pub struct LeaderBridge {
    pub channel: AcpClientChannel,
    pub cancel: CancellationToken,
    pub thread_handle: thread::JoinHandle<Result<()>>,
}

/// How [`forward_outbound_line`] resolved one outbound line.
#[cfg(test)]
#[derive(Debug, PartialEq, Eq)]
enum ForwardOutcome {
    Sent,
    /// The connection the line was composed for died and a new one replaced it; the line was dropped.
    DroppedStale,
    Cancelled,
}

/// A failed send means the connection is dead. That duplicates the transcript; the reconnect re-init re-establishes
/// state explicitly instead. Scoping is by FIRST OBSERVED send failure, a best-effort heuristic. A pre-disconnect
/// line whose first send happens after the swap never fails and goes out on the new connection.
#[cfg(test)]
async fn forward_outbound_line(
    leader_tx: &TokioMutex<mpsc::UnboundedSender<String>>,
    cancel: &CancellationToken,
    mut pending: String,
) -> ForwardOutcome {
    let mut failed_on: Option<mpsc::UnboundedSender<String>> = None;
    loop {
        {
            let tx = leader_tx.lock().await;
            if let Some(ref dead) = failed_on
                && !tx.same_channel(dead)
            {
                return ForwardOutcome::DroppedStale;
            }
            pending = match tx.send(pending) {
                Ok(()) => return ForwardOutcome::Sent,
                Err(mpsc::error::SendError(returned)) => returned,
            };
            if failed_on.is_none() {
                failed_on = Some(tx.clone());
            }
        }
        tracing::debug!("Writer send failed; holding line until the reconnect swap");
        tokio::select! {
            biased;
            _ = cancel.cancelled() => return ForwardOutcome::Cancelled,
            _ = tokio::time::sleep(std::time::Duration::from_millis(100)) => {}
        }
    }
}

/// Bridge a `LeaderConnection` into an `AcpClientChannel`.
/// When `reconnector` is `Some`, the bridge automatically attempts to reconnect on leader disconnect using the given `policy`.
/// On reconnection failure (or if `reconnector` is `None`), the cancel token fires so the caller can exit.
pub fn bridge_leader_connection(
    conn: LeaderConnection,
    cancel: CancellationToken,
    reconnector: Option<LeaderReconnector>,
    policy: ReconnectPolicy,
) -> Result<LeaderBridge> {
    let (leader_tx, leader_rx) = conn.into_channels();
    bridge_channels(leader_tx, leader_rx, cancel, reconnector, policy)
}

fn fail_leader_request(msg: AcpAgentMessage, detail: &str) {
    let err = acp_internal_error(detail);
    match msg {
        AcpAgentMessage::Initialize(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::Authenticate(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::NewSession(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::LoadSession(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::Prompt(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::Cancel(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::SetSessionMode(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::ExtMethod(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::ExtNotification(args) => {
            let _ = args.response_tx.send(Err(err));
        }
        AcpAgentMessage::SetSessionModel(args) => {
            let _ = args.response_tx.send(Err(err));
        }
    }
}

/// Bridge raw IPC channels into an `AcpClientChannel`.
/// Spawns a dedicated thread with a `LocalSet` because `ClientSideConnection` uses `spawn_local` internally.
/// Rebuilds `ClientSideConnection` per leader generation so reconnects fail stale in-flight RPCs
/// cleanly instead of hanging forever or silently dropping outbound messages.
pub(crate) fn bridge_channels(
    leader_tx: mpsc::UnboundedSender<String>,
    leader_rx: mpsc::UnboundedReceiver<String>,
    cancel: CancellationToken,
    reconnector: Option<LeaderReconnector>,
    policy: ReconnectPolicy,
) -> Result<LeaderBridge> {
    let (client_channel, agent_channel) = acp_channels();

    let bridge_cancel = cancel.clone();
    let thread_handle = thread::Builder::new()
        .name("pager-leader-bridge".into())
        .spawn(move || -> Result<()> {
            let mut builder = tokio::runtime::Builder::new_current_thread();
            let rt = aster_tty_utils::runtime::apply_blocking_pool(builder.enable_all()).build()?;
            let local = tokio::task::LocalSet::new();
            local.block_on(&rt, async move {
                let outbound_tx = agent_channel.tx;
                let mut client_rx = agent_channel.rx;
                let active_gen_tx: Rc<RefCell<Option<mpsc::UnboundedSender<AcpAgentMessage>>>> =
                    Rc::new(RefCell::new(None));

                let dispatch_slot = Rc::clone(&active_gen_tx);
                let dispatch_cancel = bridge_cancel.clone();
                let dispatch_task = tokio::task::spawn_local(async move {
                    loop {
                        tokio::select! {
                            biased;
                            _ = dispatch_cancel.cancelled() => break,
                            msg = client_rx.recv() => {
                                let Some(msg) = msg else { break; };
                                let sender = dispatch_slot.borrow().clone();
                                if let Some(tx) = sender {
                                    if let Err(mpsc::error::SendError(returned)) = tx.send(msg) {
                                        fail_leader_request(
                                            returned,
                                            "leader connection generation retired",
                                        );
                                    }
                                } else {
                                    fail_leader_request(
                                        msg,
                                        "leader connection is reconnecting",
                                    );
                                }
                            }
                        }
                    }
                });

                let mut current_leader_tx = leader_tx;
                let mut current_leader_rx = leader_rx;
                let mut reconnected = false;

                loop {
                    if bridge_cancel.is_cancelled() {
                        break;
                    }
                    let gen_cancel = bridge_cancel.child_token();
                    let (incoming_read, mut incoming_write) = simplex(MAX_BUF);
                    let (outgoing_read, outgoing_write) = simplex(MAX_BUF);
                    let (gen_tx, gen_rx) = mpsc::unbounded_channel::<AcpAgentMessage>();
                    let gen_tasks: Rc<RefCell<Vec<tokio::task::AbortHandle>>> =
                        Rc::new(RefCell::new(Vec::new()));

                    let gw_tx = AcpGatewaySender::new(outbound_tx.clone()).with_tracing(true);
                    let incoming = LineBufferedRead::spawn_local(
                        aster_acp_lib::RetryTransientRead::new(incoming_read.compat()),
                    );
                    let conn_tasks = Rc::clone(&gen_tasks);
                    let (conn, handle_io) = acp::ClientSideConnection::new(
                        gw_tx,
                        aster_acp_lib::RetryTransientWrite::new(outgoing_write.compat_write()),
                        incoming,
                        move |fut| {
                            let mut tasks = conn_tasks.borrow_mut();
                            if tasks.len() >= 128 {
                                tasks.retain(|h| !h.is_finished());
                            }
                            tasks.push(tokio::task::spawn_local(fut).abort_handle());
                        },
                    );
                    let gw_tasks = Rc::clone(&gen_tasks);
                    let gw_rx = AcpGatewayReceiver::new(gen_rx, conn)
                        .with_tracing(true)
                        .with_spawn_fn(move |fut| {
                            let mut tasks = gw_tasks.borrow_mut();
                            if tasks.len() >= 128 {
                                tasks.retain(|h| !h.is_finished());
                            }
                            tasks.push(tokio::task::spawn_local(fut).abort_handle());
                        });

                    let mut io_task = tokio::task::spawn_local(handle_io);
                    let gateway_task = tokio::task::spawn_local(gw_rx.run());

                    let writer_cancel = gen_cancel.clone();
                    let writer_leader_tx = current_leader_tx;
                    let writer_task = tokio::task::spawn_local(async move {
                        let mut reader = BufReader::new(outgoing_read);
                        let mut line = String::new();
                        loop {
                            line.clear();
                            tokio::select! {
                                biased;
                                _ = writer_cancel.cancelled() => break,
                                result = reader.read_line(&mut line) => {
                                    match result {
                                        Ok(0) | Err(_) => break,
                                        Ok(_) => {
                                            let pending = line.trim_end();
                                            if pending.is_empty() {
                                                continue;
                                            }
                                            if writer_leader_tx.send(pending.to_string()).is_err() {
                                                // Keep the simplex pipe intact until the reader
                                                // observes the leader disconnect and retires this
                                                // generation cleanly.
                                                tracing::debug!("Leader outbound send failed; waiting for generation teardown");
                                                writer_cancel.cancelled().await;
                                                break;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    });

                    let reader_cancel = gen_cancel.clone();
                    let mut reader_leader_rx = current_leader_rx;
                    let mut reader_task = tokio::task::spawn_local(async move {
                        loop {
                            tokio::select! {
                                biased;
                                _ = reader_cancel.cancelled() => break,
                                msg = reader_leader_rx.recv() => {
                                    match msg {
                                        Some(json_line) => {
                                            if incoming_write.write_all(json_line.as_bytes()).await.is_err()
                                                || incoming_write.write_all(b"\n").await.is_err()
                                            {
                                                break;
                                            }
                                        }
                                        None => {
                                            tracing::warn!("Leader connection closed");
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                    });

                    *active_gen_tx.borrow_mut() = Some(gen_tx);
                    if std::mem::take(&mut reconnected)
                        && let Some(ref reconnector) = reconnector
                    {
                        // Install the fresh ClientSideConnection first, notify second.
                        reconnector.notify_connected();
                    }
                    tokio::task::yield_now().await;

                    let cancelled = tokio::select! {
                        biased;
                        _ = bridge_cancel.cancelled() => true,
                        _ = &mut reader_task => false,
                        io_result = &mut io_task => {
                            if let Ok(Err(err)) = io_result {
                                tracing::warn!(%err, "Leader ClientSideConnection handle_io exited with error");
                            }
                            false
                        }
                    };

                    // Tear down this generation cleanly so every in-flight RPC fails immediately
                    // with a closed response channel instead of hanging across reconnect.
                    *active_gen_tx.borrow_mut() = None;
                    gen_cancel.cancel();
                    reader_task.abort();
                    writer_task.abort();
                    gateway_task.abort();
                    for handle in gen_tasks.borrow_mut().drain(..) {
                        handle.abort();
                    }
                    if !io_task.is_finished() {
                        io_task.abort();
                        let _ = io_task.await;
                    }

                    if cancelled {
                        break;
                    }
                    if let Some(ref reconnector) = reconnector {
                        tracing::info!("Attempting to reconnect to leader...");
                        match reconnector.reconnect(policy, &bridge_cancel).await {
                            Ok((new_tx, new_rx, _disconnect_rx)) => {
                                tracing::info!("Reconnected to leader IPC");
                                current_leader_tx = new_tx;
                                current_leader_rx = new_rx;
                                reconnected = true;
                                continue;
                            }
                            Err(e) => {
                                tracing::error!(error = %e, "Failed to reconnect to leader");
                                bridge_cancel.cancel();
                                break;
                            }
                        }
                    } else {
                        bridge_cancel.cancel();
                        break;
                    }
                }

                dispatch_task.abort();
                Ok(())
            })
        })?;

    Ok(LeaderBridge {
        channel: client_channel,
        cancel,
        thread_handle,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use aster_acp_lib::acp_send;

    #[tokio::test]
    async fn forward_outbound_line_delivers_on_live_channel() {
        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
        let shared = TokioMutex::new(tx);
        let cancel = CancellationToken::new();

        assert_eq!(
            forward_outbound_line(&shared, &cancel, "hello".into()).await,
            ForwardOutcome::Sent
        );
        assert_eq!(rx.recv().await.as_deref(), Some("hello"));
    }

    /// A line whose send failed is HELD (blocking later lines) until the reader swaps in a fresh tx, then DROPPED. It
    /// is neither discarded at first failure (silent outbound loss) nor replayed onto the new connection. Replaying a
    /// stale `session/load` would double-replay the transcript.
    #[tokio::test]
    async fn forward_outbound_line_drops_stale_line_after_swap_and_sends_next() {
        let (dead_tx, dead_rx) = mpsc::unbounded_channel::<String>();
        drop(dead_rx);
        let shared = Arc::new(TokioMutex::new(dead_tx));
        let cancel = CancellationToken::new();

        let (new_tx, mut new_rx) = mpsc::unbounded_channel::<String>();
        let swapped = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let swapper_shared = shared.clone();
        let swapper_swapped = swapped.clone();
        let swapper = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(250)).await;
            // Flag BEFORE the swap: a `DroppedStale` return implies the new tx was observed, which happens-after this store
            swapper_swapped.store(true, std::sync::atomic::Ordering::SeqCst);
            *swapper_shared.lock().await = new_tx;
        });

        assert_eq!(
            forward_outbound_line(&shared, &cancel, "stale request".into()).await,
            ForwardOutcome::DroppedStale
        );
        assert!(
            swapped.load(std::sync::atomic::Ordering::SeqCst),
            "the line must be HELD until the swap, not dropped on first failure"
        );
        swapper.await.unwrap();

        assert_eq!(
            forward_outbound_line(&shared, &cancel, "fresh request".into()).await,
            ForwardOutcome::Sent
        );
        assert_eq!(
            new_rx.recv().await.as_deref(),
            Some("fresh request"),
            "the first line on the new connection is the post-swap one"
        );
        assert!(
            new_rx.try_recv().is_err(),
            "the stale line must not be re-delivered onto the new connection"
        );
    }

    #[tokio::test]
    async fn forward_outbound_line_cancellation_exits_retry() {
        let (dead_tx, dead_rx) = mpsc::unbounded_channel::<String>();
        drop(dead_rx);
        let shared = TokioMutex::new(dead_tx);
        let cancel = CancellationToken::new();
        cancel.cancel();

        assert_eq!(
            forward_outbound_line(&shared, &cancel, "x".into()).await,
            ForwardOutcome::Cancelled
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn bridge_passes_initialize_round_trip() {
        let cancel = CancellationToken::new();

        let (fake_leader_tx, bridge_leader_rx) = mpsc::unbounded_channel::<String>();
        let (bridge_leader_tx, mut fake_leader_rx) = mpsc::unbounded_channel::<String>();

        let bridge = bridge_channels(
            bridge_leader_tx,
            bridge_leader_rx,
            cancel.clone(),
            None,
            ReconnectPolicy::bounded(),
        )
        .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;

        let fake_leader = tokio::spawn(async move {
            let msg = fake_leader_rx.recv().await.expect("expected a message");
            let req: serde_json::Value =
                serde_json::from_str(&msg).expect("invalid JSON from bridge");
            let id = req.get("id").expect("missing id").clone();

            let response = serde_json::json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": "1",
                    "serverCapabilities": {},
                    "authMethods": []
                }
            });
            fake_leader_tx
                .send(serde_json::to_string(&response).unwrap())
                .unwrap();
        });

        let _resp: acp::InitializeResponse = acp_send(
            acp::InitializeRequest::new(acp::ProtocolVersion::V1).client_capabilities(
                acp::ClientCapabilities::new()
                    .fs(acp::FileSystemCapabilities::new())
                    .terminal(false),
            ),
            &bridge.channel.tx,
        )
        .await
        .expect("initialize should succeed through bridge");

        fake_leader.await.unwrap();
        cancel.cancel();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn bridge_cancels_on_leader_disconnect_without_reconnector() {
        let cancel = CancellationToken::new();

        let (leader_inbound_tx, bridge_leader_rx) = mpsc::unbounded_channel::<String>();
        let (bridge_leader_tx, _leader_outbound_rx) = mpsc::unbounded_channel::<String>();

        let bridge = bridge_channels(
            bridge_leader_tx,
            bridge_leader_rx,
            cancel.clone(),
            None,
            ReconnectPolicy::bounded(),
        )
        .unwrap();

        drop(leader_inbound_tx);

        tokio::time::timeout(std::time::Duration::from_secs(5), bridge.cancel.cancelled())
            .await
            .expect("bridge should cancel after leader disconnect");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn writer_does_not_break_pipe_on_send_failure() {
        let cancel = CancellationToken::new();

        let (leader_inbound_tx, bridge_leader_rx) = mpsc::unbounded_channel::<String>();
        let (bridge_leader_tx, leader_outbound_rx) = mpsc::unbounded_channel::<String>();

        let bridge = bridge_channels(
            bridge_leader_tx,
            bridge_leader_rx,
            cancel.clone(),
            None,
            ReconnectPolicy::bounded(),
        )
        .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;

        // Drop the outbound receiver so leader_tx.send() will fail in the writer.
        drop(leader_outbound_rx);

        // Spawn a background task that pushes an outbound ACP request.
        // acp_send blocks for a response that will never arrive (the outbound receiver is dropped)
        // The writer task should survive the failed send rather than breaking the simplex pipe
        let tx = bridge.channel.tx.clone();
        tokio::spawn(async move {
            let _ = acp_send(
                acp::InitializeRequest::new(acp::ProtocolVersion::V1).client_capabilities(
                    acp::ClientCapabilities::new()
                        .fs(acp::FileSystemCapabilities::new())
                        .terminal(false),
                ),
                &tx,
            )
            .await;
        });

        // Give the writer time to hit the send failure and sleep/retry.
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;

        // The bridge should still be alive; the writer must not have broken the pipe by exiting
        assert!(
            !cancel.is_cancelled(),
            "writer should survive send failures (reader not disconnected yet)"
        );

        // Now disconnect the leader fully so the reader triggers cancel.
        drop(leader_inbound_tx);
        tokio::time::timeout(std::time::Duration::from_secs(5), bridge.cancel.cancelled())
            .await
            .expect("bridge should eventually cancel after full disconnect");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn disconnect_fails_in_flight_rpc_promptly() {
        let cancel = CancellationToken::new();
        let (leader_inbound_tx, bridge_leader_rx) = mpsc::unbounded_channel::<String>();
        let (bridge_leader_tx, mut leader_outbound_rx) = mpsc::unbounded_channel::<String>();

        let bridge = bridge_channels(
            bridge_leader_tx,
            bridge_leader_rx,
            cancel.clone(),
            None,
            ReconnectPolicy::bounded(),
        )
        .unwrap();

        let tx = bridge.channel.tx.clone();
        let rpc = tokio::spawn(async move {
            acp_send(
                acp::InitializeRequest::new(acp::ProtocolVersion::V1).client_capabilities(
                    acp::ClientCapabilities::new()
                        .fs(acp::FileSystemCapabilities::new())
                        .terminal(false),
                ),
                &tx,
            )
            .await
        });

        // Confirm the request reached the leader, then drop the leader connection without replying.
        let _ = tokio::time::timeout(std::time::Duration::from_secs(2), leader_outbound_rx.recv())
            .await
            .expect("outbound request")
            .expect("outbound json");
        drop(leader_inbound_tx);

        let err = tokio::time::timeout(std::time::Duration::from_secs(5), rpc)
            .await
            .expect("in-flight RPC must fail instead of hanging")
            .unwrap()
            .unwrap_err();
        assert_eq!(err.code, acp::ErrorCode::InternalError);
    }
}
