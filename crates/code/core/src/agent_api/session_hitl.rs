//! Host-facing HITL control.
//!
//! Tool execution uses the lower-level confirmation runtime; this module owns
//! the public session control surface for listing, resolving, and cancelling
//! pending confirmations.

use super::AgentSession;
use crate::hitl::PendingConfirmationInfo;

pub(super) struct HitlControl<'a> {
    session: &'a AgentSession,
}

impl<'a> HitlControl<'a> {
    pub(super) fn from_session(session: &'a AgentSession) -> Self {
        Self { session }
    }

    pub(super) async fn pending_confirmations(&self) -> Vec<PendingConfirmationInfo> {
        match &self.session.config.confirmation_manager {
            Some(manager) => manager.pending_confirmations().await,
            None => Vec::new(),
        }
    }

    pub(super) async fn cancel_confirmations(&self) -> usize {
        match &self.session.config.confirmation_manager {
            Some(manager) => manager.cancel_all().await,
            None => 0,
        }
    }

    pub(super) async fn confirmation_policy(&self) -> Option<crate::hitl::ConfirmationPolicy> {
        match &self.session.config.confirmation_manager {
            Some(manager) => Some(manager.policy().await),
            None => None,
        }
    }

    pub(super) async fn set_confirmation_timeout_ms(&self, timeout_ms: u64) -> bool {
        let Some(manager) = &self.session.config.confirmation_manager else {
            return false;
        };
        let mut policy = manager.policy().await;
        policy.default_timeout_ms = timeout_ms;
        manager.set_policy(policy).await;
        true
    }
}
