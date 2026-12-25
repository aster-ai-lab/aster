//! HITL confirmation runtime for tool execution.
//!
//! The safety gate decides whether a tool call needs confirmation; this module
//! owns the confirmation protocol details so the agent loop stays an action
//! pipeline rather than a HITL state machine.

use crate::agent::AgentEvent;
use crate::hitl::{ConfirmationProvider, TimeoutAction};
use serde_json::Value;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

// A host callback cannot retain a cancelled Run forever; expiry proves no host cleanup.
const CONFIRMATION_CANCEL_GRACE: std::time::Duration = std::time::Duration::from_secs(1);

pub(crate) async fn cancel_confirmation(
    manager: &dyn ConfirmationProvider,
    tool_id: &str,
) -> Option<bool> {
    let result = tokio::time::timeout(CONFIRMATION_CANCEL_GRACE, manager.cancel(tool_id)).await;
    if result.is_err() {
        tracing::error!(
            tool_id,
            code = "confirmation.cancel_unresolved",
            "confirmation cleanup callback did not settle"
        );
    }
    result.ok()
}

pub(crate) fn cancellation_unresolved(tool_id: &str) -> String {
    format!("confirmation.cancel_unresolved: host cleanup is unconfirmed for tool '{tool_id}'")
}

pub(crate) fn cancellation_unresolved_event(tool_id: &str) -> AgentEvent {
    // Cleanup uncertainty must not publish a terminal Run transition.
    AgentEvent::ConfirmationTimeout {
        tool_id: tool_id.to_owned(),
        action_taken: "cancel_unresolved".into(),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ToolConfirmationResolution {
    Approved,
    Rejected { output: String },
}

pub(crate) struct ToolConfirmationRequest<'a> {
    pub(crate) tool_id: &'a str,
    pub(crate) tool_name: &'a str,
    pub(crate) args: &'a Value,
    pub(crate) timeout_ms: u64,
    pub(crate) timeout_action: TimeoutAction,
}

pub(crate) struct ToolConfirmationRuntime<'a> {
    manager: &'a dyn ConfirmationProvider,
    event_tx: Option<&'a mpsc::Sender<AgentEvent>>,
}

impl<'a> ToolConfirmationRuntime<'a> {
    pub(crate) fn new(
        manager: &'a dyn ConfirmationProvider,
        event_tx: Option<&'a mpsc::Sender<AgentEvent>>,
    ) -> Self {
        Self { manager, event_tx }
    }

    #[cfg(test)]
    pub(crate) async fn resolve(
        &self,
        request: ToolConfirmationRequest<'_>,
    ) -> ToolConfirmationResolution {
        self.resolve_with_cancellation(request, &CancellationToken::new())
            .await
    }

    pub(crate) async fn resolve_with_cancellation(
        &self,
        request: ToolConfirmationRequest<'_>,
        cancellation: &CancellationToken,
    ) -> ToolConfirmationResolution {
        let mut requested = false;
        let mut announced = false;
        let resolution = {
            let protocol = async {
                requested = true;
                self.resolve_request(&request, &mut announced).await
            };
            tokio::select! {
                biased;
                _ = cancellation.cancelled() => None,
                resolution = protocol => Some(resolution),
            }
        };
        if let Some(resolution) = resolution {
            return resolution;
        }
        let cleanup = if requested {
            cancel_confirmation(self.manager, request.tool_id).await
        } else {
            Some(false)
        };
        let detail = if cleanup.is_none() {
            let message = cancellation_unresolved(request.tool_id);
            self.forward_cancelled_event(
                cancellation_unresolved_event(request.tool_id),
                cancellation,
            )
            .await;
            format!("; {message}")
        } else {
            if announced {
                self.forward_cancelled_event(
                    AgentEvent::ConfirmationReceived {
                        tool_id: request.tool_id.to_owned(),
                        approved: false,
                        reason: Some("Confirmation cancelled".into()),
                    },
                    cancellation,
                )
                .await;
            }
            String::new()
        };
        ToolConfirmationResolution::Rejected {
            output: format!("Tool '{}' cancelled by caller{detail}", request.tool_name),
        }
    }

    async fn resolve_request(
        &self,
        request: &ToolConfirmationRequest<'_>,
        announced: &mut bool,
    ) -> ToolConfirmationResolution {
        let rx = self
            .manager
            .request_confirmation(request.tool_id, request.tool_name, request.args)
            .await;
        self.forward_event(AgentEvent::ConfirmationRequired {
            tool_id: request.tool_id.to_owned(),
            tool_name: request.tool_name.to_owned(),
            args: request.args.clone(),
            timeout_ms: request.timeout_ms,
        })
        .await;
        *announced = true;
        // Short policy timeouts never auto-approve or auto-reject in flight;
        // honor explicit longer deadlines and disable the ceiling when the
        // host configures `NO_INTERACTIVE_WAIT_TIMEOUT_MS` ("never expire").
        let _ = request.timeout_action;
        let received = match crate::ask_user::interactive_wait_ceiling(request.timeout_ms) {
            Some(ceiling) => match tokio::time::timeout(ceiling, rx).await {
                Ok(result) => result,
                Err(_) => {
                    if cancel_confirmation(self.manager, request.tool_id)
                        .await
                        .is_none()
                    {
                        self.forward_event(cancellation_unresolved_event(request.tool_id))
                            .await;
                    }
                    self.forward_timeout(request.tool_id, "rejected").await;
                    return ToolConfirmationResolution::Rejected {
                        output: format!(
                            "Tool '{}' confirmation timed out after {}s; execution rejected.",
                            request.tool_name,
                            ceiling.as_secs()
                        ),
                    };
                }
            },
            None => rx.await,
        };
        match received {
            Ok(response) => {
                self.forward_event(AgentEvent::ConfirmationReceived {
                    tool_id: request.tool_id.to_owned(),
                    approved: response.approved,
                    reason: response.reason.clone(),
                })
                .await;
                if response.approved {
                    ToolConfirmationResolution::Approved
                } else {
                    ToolConfirmationResolution::Rejected {
                        output: format!(
                            "Tool '{}' execution was REJECTED by the user. Reason: {}. DO NOT retry this tool call unless the user explicitly asks you to.",
                            request.tool_name,
                            response.reason.unwrap_or_else(|| "No reason provided".to_string())
                        ),
                    }
                }
            }
            Err(_) => {
                if cancel_confirmation(self.manager, request.tool_id)
                    .await
                    .is_none()
                {
                    self.forward_event(cancellation_unresolved_event(request.tool_id))
                        .await;
                }
                self.forward_timeout(request.tool_id, "rejected").await;
                ToolConfirmationResolution::Rejected {
                    output: format!(
                        "Tool '{}' confirmation failed: confirmation channel closed",
                        request.tool_name
                    ),
                }
            }
        }
    }

    async fn forward_cancelled_event(&self, event: AgentEvent, cancellation: &CancellationToken) {
        tokio::select! {
            biased;
            _ = self.forward_event(event) => {},
            _ = cancellation.cancelled() => {},
        }
    }

    async fn forward_timeout(&self, tool_id: &str, action_taken: &str) {
        self.forward_event(AgentEvent::ConfirmationTimeout {
            tool_id: tool_id.to_string(),
            action_taken: action_taken.to_string(),
        })
        .await;
    }

    async fn forward_event(&self, event: AgentEvent) {
        if let Some(tx) = self.event_tx {
            tx.send(event).await.ok();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hitl::{
        ConfirmationManager, ConfirmationPolicy, ConfirmationResponse, PendingConfirmationInfo,
    };
    use async_trait::async_trait;
    use serde_json::json;
    use std::sync::Arc;
    use std::time::Duration;
    use tokio::sync::{broadcast, oneshot};

    fn enabled_policy(timeout_ms: u64, timeout_action: TimeoutAction) -> ConfirmationPolicy {
        ConfirmationPolicy::enabled().with_timeout(timeout_ms, timeout_action)
    }

    async fn approve_when_pending(
        manager: Arc<ConfirmationManager>,
        tool_id: &'static str,
        approved: bool,
        reason: Option<String>,
    ) {
        for _ in 0..20 {
            if !manager.pending_confirmations().await.is_empty() {
                manager.confirm(tool_id, approved, reason).await.unwrap();
                return;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        panic!("confirmation request was not created");
    }

    async fn collect_events(rx: &mut mpsc::Receiver<AgentEvent>, count: usize) -> Vec<AgentEvent> {
        let mut events = Vec::new();
        for _ in 0..count {
            events.push(rx.recv().await.expect("missing forwarded event"));
        }
        events
    }

    #[tokio::test]
    async fn approved_confirmation_returns_approved_and_forwards_events() {
        let (broadcast_tx, _) = broadcast::channel(8);
        let manager = Arc::new(ConfirmationManager::new(
            enabled_policy(1_000, TimeoutAction::Reject),
            broadcast_tx,
        ));
        let (event_tx, mut event_rx) = mpsc::channel(8);

        let approver = tokio::spawn(approve_when_pending(
            manager.clone(),
            "tool-1",
            true,
            Some("ok".to_string()),
        ));

        let runtime = ToolConfirmationRuntime::new(manager.as_ref(), Some(&event_tx));
        let resolution = runtime
            .resolve(ToolConfirmationRequest {
                tool_id: "tool-1",
                tool_name: "bash",
                args: &json!({"command": "pwd"}),
                timeout_ms: 1_000,
                timeout_action: TimeoutAction::Reject,
            })
            .await;

        approver.await.unwrap();
        assert_eq!(resolution, ToolConfirmationResolution::Approved);

        let events = collect_events(&mut event_rx, 2).await;
        assert!(matches!(events[0], AgentEvent::ConfirmationRequired { .. }));
        assert!(matches!(
            events[1],
            AgentEvent::ConfirmationReceived { approved: true, .. }
        ));
    }

    #[tokio::test]
    async fn rejected_confirmation_returns_llm_safe_rejection() {
        let (broadcast_tx, _) = broadcast::channel(8);
        let manager = Arc::new(ConfirmationManager::new(
            enabled_policy(1_000, TimeoutAction::Reject),
            broadcast_tx,
        ));
        let (event_tx, mut event_rx) = mpsc::channel(8);

        let approver = tokio::spawn(approve_when_pending(
            manager.clone(),
            "tool-1",
            false,
            Some("not allowed".to_string()),
        ));

        let runtime = ToolConfirmationRuntime::new(manager.as_ref(), Some(&event_tx));
        let resolution = runtime
            .resolve(ToolConfirmationRequest {
                tool_id: "tool-1",
                tool_name: "write",
                args: &json!({"file_path": "secret.txt"}),
                timeout_ms: 1_000,
                timeout_action: TimeoutAction::Reject,
            })
            .await;

        approver.await.unwrap();
        let ToolConfirmationResolution::Rejected { output } = resolution else {
            panic!("expected rejection");
        };
        assert!(output.contains("REJECTED by the user"));
        assert!(output.contains("not allowed"));

        let events = collect_events(&mut event_rx, 2).await;
        assert!(matches!(events[0], AgentEvent::ConfirmationRequired { .. }));
        assert!(matches!(
            events[1],
            AgentEvent::ConfirmationReceived {
                approved: false,
                ..
            }
        ));
    }

    #[tokio::test]
    async fn invocation_cancellation_rejects_the_exact_request_and_pairs_events() {
        let (broadcast_tx, _) = broadcast::channel(8);
        let manager = Arc::new(ConfirmationManager::new(
            enabled_policy(1_000, TimeoutAction::Reject),
            broadcast_tx,
        ));
        let (event_tx, mut event_rx) = mpsc::channel(8);
        let cancellation = CancellationToken::new();
        let runtime = ToolConfirmationRuntime::new(manager.as_ref(), Some(&event_tx));

        let cancel_when_pending = async {
            for _ in 0..20 {
                if manager.pending_count().await == 1 {
                    cancellation.cancel();
                    return;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            panic!("confirmation request was not created");
        };
        let args = json!({"command": "pwd"});
        let (resolution, ()) = tokio::join!(
            runtime.resolve_with_cancellation(
                ToolConfirmationRequest {
                    tool_id: "tool-cancelled",
                    tool_name: "bash",
                    args: &args,
                    timeout_ms: 1_000,
                    timeout_action: TimeoutAction::Reject,
                },
                &cancellation,
            ),
            cancel_when_pending,
        );

        let ToolConfirmationResolution::Rejected { output } = resolution else {
            panic!("expected rejection");
        };
        assert!(output.contains("cancelled by caller"));
        assert_eq!(manager.pending_count().await, 0);

        let events = collect_events(&mut event_rx, 2).await;
        assert!(matches!(
            events[0],
            AgentEvent::ConfirmationRequired {
                ref tool_id,
                ..
            } if tool_id == "tool-cancelled"
        ));
        assert!(matches!(
            events[1],
            AgentEvent::ConfirmationReceived {
                ref tool_id,
                approved: false,
                ref reason,
            } if tool_id == "tool-cancelled"
                && reason.as_deref() == Some("Confirmation cancelled")
        ));
    }

    #[tokio::test]
    async fn timeout_does_not_approve_or_deny() {
        let (broadcast_tx, _) = broadcast::channel(8);
        let manager = Arc::new(ConfirmationManager::new(
            enabled_policy(5, TimeoutAction::AutoApprove),
            broadcast_tx,
        ));
        let (event_tx, _event_rx) = mpsc::channel(8);
        let runtime = ToolConfirmationRuntime::new(manager.as_ref(), Some(&event_tx));
        let args = json!({"command": "rm -rf target"});
        let settled = tokio::time::timeout(
            Duration::from_millis(40),
            runtime.resolve(ToolConfirmationRequest {
                tool_id: "tool-1",
                tool_name: "bash",
                args: &args,
                timeout_ms: 5,
                timeout_action: TimeoutAction::AutoApprove,
            }),
        )
        .await;
        assert!(settled.is_err(), "a timer must not settle confirmation");
        assert_eq!(manager.pending_count().await, 1);
        assert!(!manager.expire("tool-1", TimeoutAction::Reject).await);
        assert_eq!(manager.pending_count().await, 1);
        assert!(!manager.confirm("tool-1", false, None).await.unwrap());
        assert_eq!(manager.pending_count().await, 0);
    }

    #[tokio::test]
    async fn invocation_timeout_expires_only_its_own_confirmation() {
        let (broadcast_tx, _) = broadcast::channel(8);
        let manager = Arc::new(ConfirmationManager::new(
            enabled_policy(1_000, TimeoutAction::Reject),
            broadcast_tx,
        ));
        let untouched = manager
            .request_confirmation("tool-untouched", "write", &json!({}))
            .await;
        let runtime = ToolConfirmationRuntime::new(manager.as_ref(), None);
        let args = json!({"command": "sleep 1"});
        let settled = tokio::time::timeout(
            Duration::from_millis(40),
            runtime.resolve(ToolConfirmationRequest {
                tool_id: "tool-expired",
                tool_name: "bash",
                args: &args,
                timeout_ms: 5,
                timeout_action: TimeoutAction::Reject,
            }),
        )
        .await;
        assert!(settled.is_err(), "a timer must not settle confirmation");
        let pending = manager.pending_confirmations().await;
        assert_eq!(pending.len(), 2);
        assert!(manager.cancel("tool-expired").await);
        let pending = manager.pending_confirmations().await;
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].0, "tool-untouched");
        manager.confirm("tool-untouched", true, None).await.unwrap();
        assert!(untouched.await.unwrap().approved);
    }

    struct ClosedConfirmationProvider;

    #[async_trait]
    impl ConfirmationProvider for ClosedConfirmationProvider {
        async fn requires_confirmation(&self, _tool_name: &str) -> bool {
            true
        }

        async fn request_confirmation(
            &self,
            _tool_id: &str,
            _tool_name: &str,
            _args: &Value,
        ) -> oneshot::Receiver<ConfirmationResponse> {
            let (tx, rx) = oneshot::channel();
            drop(tx);
            rx
        }

        async fn confirm(
            &self,
            _tool_id: &str,
            _approved: bool,
            _reason: Option<String>,
        ) -> Result<bool, String> {
            Ok(false)
        }

        async fn policy(&self) -> ConfirmationPolicy {
            enabled_policy(1_000, TimeoutAction::Reject)
        }

        async fn set_policy(&self, _policy: ConfirmationPolicy) {}

        async fn check_timeouts(&self) -> usize {
            0
        }

        async fn cancel_all(&self) -> usize {
            0
        }

        async fn pending_confirmations(&self) -> Vec<PendingConfirmationInfo> {
            Vec::new()
        }
    }

    #[tokio::test]
    async fn closed_confirmation_channel_is_a_rejection() {
        let provider = ClosedConfirmationProvider;
        let (event_tx, mut event_rx) = mpsc::channel(8);
        let runtime = ToolConfirmationRuntime::new(&provider, Some(&event_tx));

        let resolution = runtime
            .resolve(ToolConfirmationRequest {
                tool_id: "tool-1",
                tool_name: "bash",
                args: &json!({"command": "pwd"}),
                timeout_ms: 1_000,
                timeout_action: TimeoutAction::Reject,
            })
            .await;

        let ToolConfirmationResolution::Rejected { output } = resolution else {
            panic!("expected rejection");
        };
        assert!(output.contains("confirmation channel closed"));

        let events = collect_events(&mut event_rx, 2).await;
        assert!(matches!(events[0], AgentEvent::ConfirmationRequired { .. }));
        assert!(matches!(
            events[1],
            AgentEvent::ConfirmationTimeout { ref action_taken, .. }
                if action_taken == "rejected"
        ));
    }

    #[tokio::test(start_paused = true)]
    async fn extended_confirmation_timeout_survives_default_thirty_minute_ceiling() {
        let four_hours_ms = 4 * 60 * 60 * 1000;
        let (broadcast_tx, _) = broadcast::channel(8);
        let manager = Arc::new(ConfirmationManager::new(
            enabled_policy(four_hours_ms, TimeoutAction::Reject),
            broadcast_tx,
        ));
        let (event_tx, _event_rx) = mpsc::channel(8);
        let runtime = ToolConfirmationRuntime::new(manager.as_ref(), Some(&event_tx));
        let args = json!({"command": "cargo test"});

        let confirm_task = {
            let manager = Arc::clone(&manager);
            tokio::spawn(async move {
                // Past the 30-minute default ceiling, still within 4 hours.
                tokio::time::sleep(Duration::from_secs(31 * 60)).await;
                assert_eq!(
                    manager.pending_count().await,
                    1,
                    "4h confirmation must remain pending past 30 minutes"
                );
                manager
                    .confirm("tool-4h", true, Some("approved at 31m".into()))
                    .await
                    .unwrap();
            })
        };

        let resolution = runtime
            .resolve(ToolConfirmationRequest {
                tool_id: "tool-4h",
                tool_name: "bash",
                args: &args,
                timeout_ms: four_hours_ms,
                timeout_action: TimeoutAction::Reject,
            })
            .await;

        confirm_task.await.unwrap();
        assert_eq!(resolution, ToolConfirmationResolution::Approved);
    }

    #[tokio::test(start_paused = true)]
    async fn never_timeout_confirmation_survives_twenty_four_hours_until_answered() {
        let (broadcast_tx, _) = broadcast::channel(8);
        let manager = Arc::new(ConfirmationManager::new(
            enabled_policy(u64::MAX, TimeoutAction::Reject),
            broadcast_tx,
        ));
        let (event_tx, _event_rx) = mpsc::channel(8);
        let runtime = ToolConfirmationRuntime::new(manager.as_ref(), Some(&event_tx));
        let args = json!({"command": "deploy"});

        let confirm_task = {
            let manager = Arc::clone(&manager);
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_secs(24 * 60 * 60)).await;
                assert_eq!(
                    manager.pending_count().await,
                    1,
                    "never-timeout confirmation must stay open past 24 hours"
                );
                manager
                    .confirm("tool-never", true, Some("approved after 24h".into()))
                    .await
                    .unwrap();
            })
        };

        let resolution = runtime
            .resolve(ToolConfirmationRequest {
                tool_id: "tool-never",
                tool_name: "bash",
                args: &args,
                timeout_ms: u64::MAX,
                timeout_action: TimeoutAction::Reject,
            })
            .await;

        confirm_task.await.unwrap();
        assert_eq!(resolution, ToolConfirmationResolution::Approved);
    }

    #[tokio::test(start_paused = true)]
    async fn extended_confirmation_timeout_rejects_with_clear_reason_at_deadline() {
        let two_hours_ms = 2 * 60 * 60 * 1000;
        let (broadcast_tx, _) = broadcast::channel(8);
        let manager = Arc::new(ConfirmationManager::new(
            enabled_policy(two_hours_ms, TimeoutAction::Reject),
            broadcast_tx,
        ));
        let (event_tx, mut event_rx) = mpsc::channel(8);
        let runtime = ToolConfirmationRuntime::new(manager.as_ref(), Some(&event_tx));
        let args = json!({"command": "cargo build"});

        let resolution = runtime
            .resolve(ToolConfirmationRequest {
                tool_id: "tool-2h-expire",
                tool_name: "bash",
                args: &args,
                timeout_ms: two_hours_ms,
                timeout_action: TimeoutAction::Reject,
            })
            .await;

        let ToolConfirmationResolution::Rejected { output } = resolution else {
            panic!("expected timeout rejection");
        };
        assert!(output.contains("timed out after 7200s"), "{output}");
        assert_eq!(manager.pending_count().await, 0);
        let events = collect_events(&mut event_rx, 2).await;
        assert!(matches!(
            events[1],
            AgentEvent::ConfirmationTimeout { ref action_taken, .. } if action_taken == "rejected"
        ));
    }
}
