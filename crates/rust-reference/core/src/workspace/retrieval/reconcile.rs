use super::admission::{
    known_budget_resource, AdmissionRejectionKind, AdmissionRejectionRecord, LoadedAdmission,
    RestoredAdmission,
};
use super::catalog::{CatalogFile, CatalogUsage, WorkspaceChunkCatalog};
use super::chunk::digest_content;
use super::eligibility::WorkspaceEligibilityPolicy;
use super::tool_io::ToolIoGate;
use super::types::{WorkspaceIndexError, WorkspaceIndexResult};
use crate::workspace::{
    LocalWorkspaceFile, LocalWorkspaceManifestSnapshot, WorkspaceFileChange, WorkspaceFileSystem,
    WorkspacePath,
};
use futures::stream::{self, StreamExt};
use std::collections::{BTreeMap, HashSet};
use std::sync::{Arc, Mutex};

const DEFAULT_READ_CONCURRENCY: usize = 8;

#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd)]
pub(crate) enum CatalogReconcileFailureKind {
    TooManyChunks,
    BudgetExceeded(&'static str),
    ReadFailed,
    Other,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct CatalogReconcileFailure {
    pub path: String,
    pub kind: CatalogReconcileFailureKind,
    pub message: String,
}

impl CatalogReconcileFailure {
    fn new(path: String, error: WorkspaceIndexError) -> Self {
        let kind = match &error {
            WorkspaceIndexError::TooManyChunks { .. } => CatalogReconcileFailureKind::TooManyChunks,
            WorkspaceIndexError::BudgetExceeded { resource, .. } => {
                CatalogReconcileFailureKind::BudgetExceeded(resource)
            }
            WorkspaceIndexError::ReadFailed { .. } => CatalogReconcileFailureKind::ReadFailed,
            _ => CatalogReconcileFailureKind::Other,
        };
        Self {
            path,
            kind,
            message: error.to_string(),
        }
    }
}

fn record_budget_rejection(
    manifest: &LocalWorkspaceFile,
    resource: &'static str,
    requested: usize,
    limit: usize,
    failures: &mut Vec<CatalogReconcileFailure>,
    new_rejections: &mut Vec<(String, RejectedManifestEntry)>,
) {
    let failure = CatalogReconcileFailure::new(
        manifest.path.clone(),
        WorkspaceIndexError::BudgetExceeded {
            resource,
            requested,
            limit,
        },
    );
    if RejectedManifestEntry::is_deterministic(&failure.kind) {
        new_rejections.push((
            manifest.path.clone(),
            RejectedManifestEntry::from_file(manifest, failure.kind.clone()),
        ));
    }
    failures.push(failure);
}

async fn read_catalog_candidate(
    file_system: Arc<dyn WorkspaceFileSystem>,
    manifest: LocalWorkspaceFile,
    previous: Option<Arc<CatalogFile>>,
    chunking: crate::workspace::ChunkingConfig,
    chunking_strategy: crate::workspace::WorkspaceChunkingStrategy,
    lexical_engine: crate::workspace::WorkspaceLexicalEngine,
    source_revision: u64,
) -> (
    LocalWorkspaceFile,
    Result<Arc<CatalogFile>, WorkspaceIndexError>,
) {
    let path = WorkspacePath::from_normalized(manifest.path.clone());
    let read_started = std::time::Instant::now();
    let result = file_system.read_text(&path).await;
    match result {
        Ok(content) => {
            tracing::debug!(
                target: "aster_core::retrieval_phase",
                phase = "catalog_read",
                source_revision,
                read_bytes = content.len(),
                success = true,
                elapsed_ms = read_started.elapsed().as_secs_f64() * 1_000.0,
                "retrieval phase completed"
            );
            if let Some(previous) =
                previous.filter(|previous| previous.content_digest == digest_content(&content))
            {
                return (
                    manifest.clone(),
                    Ok(Arc::new(previous.with_manifest(manifest))),
                );
            }
            let build_manifest = manifest.clone();
            let queued = std::time::Instant::now();
            let span = tracing::Span::current();
            let built = tokio::task::spawn_blocking(move || {
                let _entered = span.enter();
                tracing::debug!(
                    target: "aster_core::retrieval_phase",
                    phase = "catalog_build_queue",
                    source_revision,
                    elapsed_ms = queued.elapsed().as_secs_f64() * 1_000.0,
                    "retrieval phase completed"
                );
                let started = std::time::Instant::now();
                let built = CatalogFile::build(
                    build_manifest,
                    source_revision,
                    &content,
                    chunking,
                    &chunking_strategy,
                    lexical_engine,
                );
                tracing::debug!(
                    target: "aster_core::retrieval_phase",
                    phase = "catalog_build_compute",
                    source_revision,
                    success = built.is_ok(),
                    elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
                    "retrieval phase completed"
                );
                built
            })
            .await;
            let result = match built {
                Ok(result) => result.map(Arc::new),
                Err(error) => Err(WorkspaceIndexError::ReadFailed {
                    path: manifest.path.clone(),
                    message: format!("chunking task failed: {error}"),
                }),
            };
            (manifest, result)
        }
        Err(error) => {
            tracing::debug!(
                target: "aster_core::retrieval_phase",
                phase = "catalog_read",
                source_revision,
                success = false,
                elapsed_ms = read_started.elapsed().as_secs_f64() * 1_000.0,
                "retrieval phase completed"
            );
            let path = manifest.path.clone();
            (
                manifest,
                Err(WorkspaceIndexError::ReadFailed {
                    path,
                    message: error.to_string(),
                }),
            )
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct CatalogReconcileReport {
    pub source_revision: u64,
    pub catalog_revision: u64,
    pub eligible_files: usize,
    pub indexed_files: usize,
    pub indexed_chunks: usize,
    pub read_paths: Vec<String>,
    pub removed_paths: Vec<String>,
    pub failures: Vec<CatalogReconcileFailure>,
    pub full_rebuild: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
struct RejectedManifestEntry {
    size: u64,
    modified_ms: Option<u64>,
    language: Option<String>,
    binary: bool,
    generated: bool,
    kind: CatalogReconcileFailureKind,
}

impl RejectedManifestEntry {
    fn from_file(file: &LocalWorkspaceFile, kind: CatalogReconcileFailureKind) -> Self {
        Self {
            size: file.size,
            modified_ms: file.modified_ms,
            language: file.language.clone(),
            binary: file.binary,
            generated: file.generated,
            kind,
        }
    }

    fn matches_manifest(&self, candidate: &LocalWorkspaceFile) -> bool {
        self.size == candidate.size
            && self.modified_ms == candidate.modified_ms
            && self.language == candidate.language
            && self.binary == candidate.binary
            && self.generated == candidate.generated
    }

    fn is_deterministic(kind: &CatalogReconcileFailureKind) -> bool {
        matches!(
            kind,
            CatalogReconcileFailureKind::TooManyChunks
                | CatalogReconcileFailureKind::BudgetExceeded(_)
        )
    }
}

/// Reconciles immutable manifest snapshots into one bounded chunk catalog.
///
/// Normal snapshots reuse files whose manifest identity has not changed.
/// Explicit change paths are always reread, covering timestamp-resolution
/// collisions. Lag recovery uses [`Self::reconcile_after_lag`] and rereads the
/// full admitted corpus because missing events cannot otherwise be proven safe.
/// Deterministic per-file limit rejections (`TooManyChunks`, `BudgetExceeded`)
/// are negative-cached by manifest identity until the file changes, catalog
/// capacity frees up (for budget rejections), or a full rebuild runs. A file
/// whose proven index-byte lower bound cannot fit is rejected without a read.
/// That rejection does not consume budget, so a later smaller file is still read
/// and may still be admitted.
pub(crate) struct WorkspaceCatalogReconciler {
    catalog: Arc<WorkspaceChunkCatalog>,
    policy: WorkspaceEligibilityPolicy,
    file_system: Arc<dyn WorkspaceFileSystem>,
    read_concurrency: usize,
    tool_io: ToolIoGate,
    rejected: Mutex<BTreeMap<String, RejectedManifestEntry>>,
    pending_admission: Mutex<Option<LoadedAdmission>>,
}

impl WorkspaceCatalogReconciler {
    pub(crate) fn new(
        catalog: Arc<WorkspaceChunkCatalog>,
        policy: WorkspaceEligibilityPolicy,
        file_system: Arc<dyn WorkspaceFileSystem>,
    ) -> Self {
        Self {
            catalog,
            policy,
            file_system,
            read_concurrency: DEFAULT_READ_CONCURRENCY,
            tool_io: ToolIoGate::new(),
            rejected: Mutex::new(BTreeMap::new()),
            pending_admission: Mutex::new(None),
        }
    }

    /// Remember a generation's admission until the first empty reconcile.
    ///
    /// A second offer replaces the first. The seed consumes it once.
    pub(crate) fn offer_admission(&self, admission: LoadedAdmission) {
        *self
            .pending_admission
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(admission);
    }

    pub(crate) fn with_tool_io(mut self, tool_io: ToolIoGate) -> Self {
        self.tool_io = tool_io;
        self
    }

    /// Test hook. Production stays at [`DEFAULT_READ_CONCURRENCY`]. A batch can
    /// still read files whose real estimate will miss, because the lower bound
    /// is checked before any file in that batch updates usage.
    #[cfg(test)]
    pub(crate) fn with_read_concurrency(mut self, read_concurrency: usize) -> Self {
        self.read_concurrency = read_concurrency.max(1);
        self
    }

    pub(crate) fn catalog_snapshot(
        &self,
    ) -> WorkspaceIndexResult<super::catalog::ChunkCatalogSnapshot> {
        self.catalog.snapshot()
    }

    pub(crate) async fn reconcile_snapshot(
        &self,
        snapshot: &LocalWorkspaceManifestSnapshot,
    ) -> WorkspaceIndexResult<CatalogReconcileReport> {
        self.reconcile(snapshot, &HashSet::new(), false).await
    }

    pub(crate) async fn reconcile_changes(
        &self,
        snapshot: &LocalWorkspaceManifestSnapshot,
        changes: &[WorkspaceFileChange],
    ) -> WorkspaceIndexResult<CatalogReconcileReport> {
        let invalidated = changes
            .iter()
            .map(|change| change.path.as_str().to_owned())
            .collect();
        self.reconcile(snapshot, &invalidated, false).await
    }

    pub(crate) async fn reconcile_after_lag(
        &self,
        snapshot: &LocalWorkspaceManifestSnapshot,
    ) -> WorkspaceIndexResult<CatalogReconcileReport> {
        self.reconcile(snapshot, &HashSet::new(), true).await
    }

    /// Install a loaded admission into an empty catalog without publishing a
    /// source revision. A full rebuild discards the ledger: missing change
    /// events cannot be proven from it. Any file that cannot be restored
    /// discards the whole ledger and leaves the catalog empty.
    async fn seed_loaded_admission(&self, full_rebuild: bool) {
        let pending = {
            let mut pending = self
                .pending_admission
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if full_rebuild {
                pending.take();
                return;
            }
            let current = self.catalog.snapshot();
            let Ok(current) = current else {
                return;
            };
            if current.source_revision() != 0 || current.file_count() != 0 {
                return;
            }
            pending.take()
        };
        let Some(pending) = pending else {
            return;
        };
        if !pending.ledger.matches_catalog(&self.catalog) {
            return;
        }
        let restored = tokio::task::spawn_blocking(move || pending.restore())
            .await
            .ok()
            .flatten();
        let Some(restored) = restored else {
            return;
        };
        let mut installed = BTreeMap::new();
        for (path, record) in &restored.rejections {
            let Some(entry) = rejected_from_record(record) else {
                return;
            };
            installed.insert(path.clone(), entry);
        }
        let RestoredAdmission { files, rejections } = restored;
        let eligible = files.len();
        let current = match self.catalog.snapshot() {
            Ok(current) => current,
            Err(_) => return,
        };
        if self
            .catalog
            .publish_reconciliation_with_rejections(
                current.revision(),
                0,
                files,
                eligible,
                0,
                rejections,
            )
            .is_err()
        {
            return;
        }
        *self
            .rejected
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = installed;
    }

    async fn reconcile(
        &self,
        snapshot: &LocalWorkspaceManifestSnapshot,
        invalidated: &HashSet<String>,
        full_rebuild: bool,
    ) -> WorkspaceIndexResult<CatalogReconcileReport> {
        self.seed_loaded_admission(full_rebuild).await;
        let previous = self.catalog.snapshot()?;
        if snapshot.version < previous.source_revision() {
            return Err(WorkspaceIndexError::StaleRevision {
                requested: snapshot.version,
                current: previous.source_revision(),
            });
        }

        let eligible = snapshot
            .files
            .iter()
            .filter(|file| self.policy.admits(file))
            .cloned()
            .map(|file| (file.path.clone(), file))
            .collect::<BTreeMap<_, _>>();
        let eligible_paths = eligible.keys().cloned().collect::<HashSet<_>>();
        let removed_paths = previous
            .state
            .files
            .keys()
            .filter(|path| !eligible_paths.contains(*path))
            .cloned()
            .collect::<Vec<_>>();

        let mut next_files = BTreeMap::new();
        let mut reads = Vec::new();
        let (cached_rejected_count, retained_rejections) = {
            let mut rejected = self
                .rejected
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if full_rebuild {
                rejected.clear();
            } else {
                rejected.retain(|path, entry| {
                    eligible_paths.contains(path)
                        && !invalidated.contains(path)
                        && (removed_paths.is_empty()
                            || !matches!(
                                entry.kind,
                                CatalogReconcileFailureKind::BudgetExceeded(_)
                            ))
                });
            }
            let mut skipped_rejected = 0usize;
            for (path, file) in eligible {
                let existing = previous.state.files.get(&path);
                if !full_rebuild && !invalidated.contains(&path) {
                    if let Some(existing) =
                        existing.filter(|existing| existing.matches_manifest(&file))
                    {
                        next_files.insert(path, Arc::clone(existing));
                        continue;
                    }
                    if rejected
                        .get(&path)
                        .is_some_and(|entry| entry.matches_manifest(&file))
                    {
                        skipped_rejected += 1;
                        continue;
                    }
                    rejected.remove(&path);
                }
                reads.push((file, existing.cloned()));
            }
            (skipped_rejected, rejection_records(&rejected))
        };

        let catalog_changed = !reads.is_empty() || !removed_paths.is_empty();
        if !catalog_changed && snapshot.version == previous.source_revision() {
            return Ok(CatalogReconcileReport {
                source_revision: snapshot.version,
                catalog_revision: previous.revision(),
                eligible_files: eligible_paths.len(),
                indexed_files: previous.file_count(),
                indexed_chunks: previous.chunk_count(),
                read_paths: Vec::new(),
                removed_paths,
                failures: Vec::new(),
                full_rebuild,
            });
        }

        if !catalog_changed {
            let published = self.catalog.publish_reconciliation_with_rejections(
                previous.revision(),
                snapshot.version,
                next_files,
                eligible_paths.len(),
                cached_rejected_count,
                retained_rejections,
            )?;
            return Ok(CatalogReconcileReport {
                source_revision: snapshot.version,
                catalog_revision: published.revision(),
                eligible_files: eligible_paths.len(),
                indexed_files: published.file_count(),
                indexed_chunks: published.chunk_count(),
                read_paths: Vec::new(),
                removed_paths,
                failures: Vec::new(),
                full_rebuild,
            });
        }

        // There is no stale content during the initial build. Keep source
        // revision zero until that build publishes so BM25 can use its
        // compatible query-time scanner meanwhile. Later updates fence stale
        // content before any replacement read or CPU work.
        let publish_revision = if previous.source_revision() == 0 {
            previous.revision()
        } else {
            self.catalog
                .publish_reconciliation_with_rejections(
                    previous.revision(),
                    snapshot.version,
                    next_files.clone(),
                    eligible_paths.len(),
                    0,
                    retained_rejections.clone(),
                )?
                .revision()
        };

        let limits = self.catalog.limits();
        let mut usage = CatalogUsage::from_files(next_files.values(), limits)?;
        let lexical_floor = super::lexical::lexical_estimate_floor(self.catalog.build_engine());
        let mut read_paths = Vec::new();
        let mut failures = Vec::new();
        let mut new_rejections = Vec::new();
        let mut admitted_paths = Vec::new();
        let mut cursor = 0usize;
        while cursor < reads.len() {
            if usage.file_count() >= limits.max_files {
                let mut requested = usage.file_count();
                for (manifest, _) in &reads[cursor..] {
                    requested = requested.saturating_add(1);
                    record_budget_rejection(
                        manifest,
                        "file count",
                        requested,
                        limits.max_files,
                        &mut failures,
                        &mut new_rejections,
                    );
                }
                break;
            }
            let mut batch = Vec::new();
            while cursor < reads.len() && batch.len() < self.read_concurrency {
                if usage
                    .file_count()
                    .saturating_add(batch.len())
                    .saturating_add(1)
                    > limits.max_files
                {
                    break;
                }
                let lower =
                    super::catalog::minimum_index_bytes(&reads[cursor].0.path, lexical_floor);
                let requested = usage.index_bytes().saturating_add(lower);
                if requested > limits.max_index_bytes {
                    record_budget_rejection(
                        &reads[cursor].0,
                        "index byte estimate",
                        requested,
                        limits.max_index_bytes,
                        &mut failures,
                        &mut new_rejections,
                    );
                    cursor += 1;
                    continue;
                }
                batch.push(reads[cursor].clone());
                cursor += 1;
            }
            if batch.is_empty() {
                continue;
            }
            // File-count and lower-bound misses never reach this wait. The
            // batch already in flight is not cancelled when a tool read starts.
            self.tool_io.wait_until_idle().await;
            let calls = batch.into_iter().map(|(manifest, previous)| {
                read_catalog_candidate(
                    Arc::clone(&self.file_system),
                    manifest,
                    previous,
                    self.catalog.chunking(),
                    self.catalog.chunking_strategy(),
                    self.catalog.build_engine(),
                    snapshot.version,
                )
            });
            let mut outcomes = stream::iter(calls).buffered(self.read_concurrency);
            while let Some((manifest, outcome)) = outcomes.next().await {
                read_paths.push(manifest.path.clone());
                match outcome {
                    Ok(built) => {
                        if let Err(error) = usage.try_add(&built, limits) {
                            let failure =
                                CatalogReconcileFailure::new(built.manifest.path.clone(), error);
                            if RejectedManifestEntry::is_deterministic(&failure.kind) {
                                new_rejections.push((
                                    manifest.path.clone(),
                                    RejectedManifestEntry::from_file(
                                        &manifest,
                                        failure.kind.clone(),
                                    ),
                                ));
                            }
                            failures.push(failure);
                        } else {
                            admitted_paths.push(built.manifest.path.clone());
                            next_files.insert(built.manifest.path.clone(), built);
                        }
                    }
                    Err(error) => {
                        let failure = CatalogReconcileFailure::new(manifest.path.clone(), error);
                        if RejectedManifestEntry::is_deterministic(&failure.kind) {
                            new_rejections.push((
                                manifest.path.clone(),
                                RejectedManifestEntry::from_file(&manifest, failure.kind.clone()),
                            ));
                        }
                        failures.push(failure);
                    }
                }
            }
        }
        {
            let mut rejected = self
                .rejected
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            for path in admitted_paths {
                rejected.remove(&path);
            }
            for (path, entry) in new_rejections {
                rejected.insert(path, entry);
            }
        }
        let published_rejections = rejection_records(
            &self
                .rejected
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
        );
        read_paths.sort();
        failures.sort_by(|left, right| left.path.cmp(&right.path));

        let published = self.catalog.publish_reconciliation_with_rejections(
            publish_revision,
            snapshot.version,
            next_files,
            eligible_paths.len(),
            failures.len() + cached_rejected_count,
            published_rejections,
        )?;
        Ok(CatalogReconcileReport {
            source_revision: snapshot.version,
            catalog_revision: published.revision(),
            eligible_files: eligible_paths.len(),
            indexed_files: published.file_count(),
            indexed_chunks: published.chunk_count(),
            read_paths,
            removed_paths,
            failures,
            full_rebuild,
        })
    }
}

fn rejection_records(
    rejected: &BTreeMap<String, RejectedManifestEntry>,
) -> BTreeMap<String, AdmissionRejectionRecord> {
    rejected
        .iter()
        .filter_map(|(path, entry)| {
            let kind = match &entry.kind {
                CatalogReconcileFailureKind::TooManyChunks => AdmissionRejectionKind::TooManyChunks,
                CatalogReconcileFailureKind::BudgetExceeded(resource) => {
                    AdmissionRejectionKind::BudgetExceeded {
                        resource: (*resource).to_owned(),
                    }
                }
                CatalogReconcileFailureKind::ReadFailed | CatalogReconcileFailureKind::Other => {
                    return None;
                }
            };
            Some((
                path.clone(),
                AdmissionRejectionRecord {
                    path: path.clone(),
                    size: entry.size,
                    modified_ms: entry.modified_ms,
                    language: entry.language.clone(),
                    binary: entry.binary,
                    generated: entry.generated,
                    kind,
                },
            ))
        })
        .collect()
}

fn rejected_from_record(record: &AdmissionRejectionRecord) -> Option<RejectedManifestEntry> {
    let kind = match &record.kind {
        AdmissionRejectionKind::TooManyChunks => CatalogReconcileFailureKind::TooManyChunks,
        AdmissionRejectionKind::BudgetExceeded { resource } => {
            CatalogReconcileFailureKind::BudgetExceeded(known_budget_resource(resource)?)
        }
    };
    Some(RejectedManifestEntry {
        size: record.size,
        modified_ms: record.modified_ms,
        language: record.language.clone(),
        binary: record.binary,
        generated: record.generated,
        kind,
    })
}

#[cfg(test)]
#[path = "reconcile_tests.rs"]
mod reconcile_tests;
