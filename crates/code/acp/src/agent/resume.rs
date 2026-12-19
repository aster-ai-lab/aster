//! Recovery admission precedes model, MCP, document and filesystem activation.

use std::path::{Path, PathBuf};
use std::time::Duration;

use agent_client_protocol as acp;
use aster_core::error::CodeError;
use aster_core::session_folder::{resolve_workspace_session, InvalidSessionFacts};

use super::{workspace_scope::canonical_workspace, AsterCodeAgent};

pub(super) const RESUME_ADMISSION_WAIT: Duration = Duration::from_secs(10);

impl AsterCodeAgent {
    pub(super) async fn resume_snapshot_store(
        directory: &Path,
        session_id: &str,
        workspace: &Path,
    ) -> acp::Result<std::sync::Arc<dyn aster_core::store::SessionStore>> {
        use aster_core::store::{FileSessionStore, SessionStore};
        let failed = |error: anyhow::Error| {
            acp::Error::internal_error().data(format!("session snapshot recovery: {error}"))
        };
        if !directory
            .try_exists()
            .map_err(|error: std::io::Error| failed(error.into()))?
        {
            return Err(acp::Error::internal_error()
                .data("session snapshot recovery: snapshot store is missing"));
        }
        let store = std::sync::Arc::new(
            FileSessionStore::new_recovering_corrupt_wal(directory)
                .await
                .map_err(failed)?,
        );
        let snapshot = store
            .load_snapshot(session_id)
            .await
            .map_err(failed)?
            .ok_or_else(|| {
                acp::Error::internal_error().data(format!(
                    "session snapshot recovery: snapshot is missing for session {session_id}"
                ))
            })?;
        snapshot.validate_for_session(session_id).map_err(failed)?;
        canonical_workspace(
            workspace,
            Some(Path::new(&snapshot.session.config.workspace)),
        )
        .map_err(|_| {
            acp::Error::invalid_params().data("session snapshot recovery: foreign workspace")
        })?;
        Ok(store)
    }

    pub(super) async fn admit_resume(
        &self,
        session_id: &str,
        cwd: &Path,
    ) -> acp::Result<(PathBuf, Option<String>)> {
        if session_id.is_empty() || session_id.len() > 4096 {
            return Err(acp::Error::invalid_params().data("invalid session identity"));
        }
        let session_id = session_id.to_owned();
        let bound = self
            .sessions
            .lock()
            .await
            .get(&session_id)
            .map(|live| live.session.workspace().to_owned());
        let launch = self.launch.workspace.clone();
        let cwd = cwd.to_owned();
        // Distinct session loads can overlap. Serialize their bounded fact reads
        // while leaving later replay and activation independent of the permit.
        let permit = tokio::time::timeout(
            RESUME_ADMISSION_WAIT,
            self.catalog_queries.clone().acquire_owned(),
        )
        .await
        .map_err(|_| {
            acp::Error::invalid_params().data("session catalog query already in progress")
        })?
        .map_err(|_| acp::Error::internal_error().data("session catalog admission closed"))?;
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let workspace = if let Some(bound) = bound {
                let actual = cwd
                    .canonicalize()
                    .map_err(|_| acp::Error::resource_not_found(None))?;
                // Core stores canonical Windows paths without the extended-length prefix.
                // Re-resolving the saved path would admit a retargeted directory.
                let matches_bound = actual == bound;
                #[cfg(windows)]
                let matches_bound = matches_bound
                    || actual.as_os_str().as_encoded_bytes().strip_prefix(br"\\?\")
                        == Some(bound.as_os_str().as_encoded_bytes());
                if !matches_bound {
                    return Err(acp::Error::resource_not_found(None));
                }
                actual
            } else {
                canonical_workspace(&launch, Some(&cwd))?
            };
            match resolve_workspace_session(&workspace, &session_id) {
                Ok(Some(_)) => {
                    let title = aster_core::session_folder::read_automatic_title(
                        &workspace,
                        &session_id,
                    )
                    .inspect_err(
                        |error| tracing::debug!(%error, "could not read automatic session title"),
                    )
                    .ok()
                    .flatten();
                    Ok((workspace, title))
                }
                Err(CodeError::Io(error))
                    if error
                        .get_ref()
                        .is_some_and(|source| source.is::<InvalidSessionFacts>()) =>
                {
                    Err(acp::Error::new(
                        acp::ErrorCode::InvalidParams.into(),
                        "Session fact record is invalid. Automatic recovery stopped.",
                    ))
                }
                _ => Err(acp::Error::resource_not_found(None)),
            }
        })
        .await
        .map_err(|_| acp::Error::internal_error().data("session recovery admission failed"))?
    }
}
