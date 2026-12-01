//! Host-facing session save control.
//!
//! Persistence snapshots are owned by `session_persistence`; this module keeps
//! the public `save()` entrypoint thin without exposing snapshot construction to
//! the facade.

use super::{
    execution_coordinator::ExecutionCoordinator, session_persistence::SessionPersistenceContext,
    AgentSession,
};
use crate::error::Result;

pub(super) async fn save(session: &AgentSession) -> Result<()> {
    // A manual save must not sample history, usage, tasks, and artifacts from
    // different points in an active conversation. Auto-save runs inside the
    // admitted run lifecycle and calls `SessionPersistenceContext` directly.
    let admit_started = std::time::Instant::now();
    let _lease = ExecutionCoordinator::admit(session, "save").await?;
    tracing::info!(
        target: "aster_core::retrieval_phase",
        phase = "session_save_admit",
        elapsed_ms = admit_started.elapsed().as_secs_f64() * 1_000.0,
        "retrieval phase completed"
    );
    let write_started = std::time::Instant::now();
    let saved = SessionPersistenceContext::from_session(session)
        .save()
        .await;
    tracing::info!(
        target: "aster_core::retrieval_phase",
        phase = "session_save_write",
        success = saved.is_ok(),
        elapsed_ms = write_started.elapsed().as_secs_f64() * 1_000.0,
        "retrieval phase completed"
    );
    saved
}
