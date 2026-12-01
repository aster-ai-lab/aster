use super::admission::{
    AdmissionChunking, AdmissionLedger, AdmissionLimits, AdmissionRejectionRecord, AdmissionStamp,
    AdmittedFileRecord, ADMISSION_SCHEMA_VERSION,
};
use super::chunk::{chunk_file_with_strategy, ChunkFileRequest};
use super::lexical::{search_catalog, LexicalPartition, LexicalSearchRequest, LexicalSearchResult};
use super::types::{
    ChunkCatalogLimits, ChunkingConfig, WorkspaceChunk, WorkspaceIndexError, WorkspaceIndexResult,
    WorkspaceLexicalEngine,
};
use super::WorkspaceChunkingStrategy;
use crate::workspace::{LocalWorkspaceFile, LocalWorkspaceFileStatus, WorkspacePath};
use std::collections::BTreeMap;
use std::path::{Component, Path};
use std::sync::{Arc, RwLock};
use tokio::sync::watch;

/// Already-authorized source data supplied by an owner that retains its own watcher.
#[derive(Clone, Debug)]
pub struct WorkspaceCatalogDocument {
    pub manifest: LocalWorkspaceFile,
    pub text: String,
}

/// Immutable, query-safe view of one catalog revision.
#[derive(Clone)]
pub struct ChunkCatalogSnapshot {
    pub(crate) state: Arc<CatalogState>,
    pub(crate) lexical_engine: WorkspaceLexicalEngine,
}

impl std::fmt::Debug for ChunkCatalogSnapshot {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("ChunkCatalogSnapshot")
            .field("revision", &self.revision())
            .field("source_revision", &self.source_revision())
            .field("lexical_engine", &self.lexical_engine)
            .field("file_count", &self.file_count())
            .field("chunk_count", &self.chunk_count())
            .field("text_bytes", &self.text_bytes())
            .field("estimated_index_bytes", &self.estimated_index_bytes())
            .finish()
    }
}

impl ChunkCatalogSnapshot {
    pub fn revision(&self) -> u64 {
        self.state.revision
    }

    pub fn source_revision(&self) -> u64 {
        self.state.source_revision
    }

    /// Return the lexical engine that produced this immutable snapshot.
    pub fn lexical_engine(&self) -> WorkspaceLexicalEngine {
        self.lexical_engine
    }

    pub fn file_count(&self) -> usize {
        self.state.files.len()
    }

    pub fn chunk_count(&self) -> usize {
        self.state.chunks.len()
    }

    pub fn text_bytes(&self) -> usize {
        self.state.text_bytes
    }

    pub fn estimated_index_bytes(&self) -> usize {
        self.state.estimated_index_bytes
    }

    /// Number of files admitted by the workspace policy for this source
    /// revision, including files whose catalog build failed.
    pub fn eligible_file_count(&self) -> usize {
        self.state.eligible_file_count
    }

    /// Number of admitted files that failed catalog construction for this
    /// source revision.
    pub fn failed_file_count(&self) -> usize {
        self.state.failed_file_count
    }

    pub fn paths(&self) -> Vec<String> {
        self.state.files.keys().cloned().collect()
    }

    pub fn content_digest(&self, path: &WorkspacePath) -> Option<Arc<str>> {
        self.state
            .files
            .get(path.as_str())
            .map(|file| Arc::clone(&file.content_digest))
    }

    /// Reassemble the complete admitted source, including overlapping chunk boundaries.
    pub fn source_text(&self, path: &WorkspacePath) -> WorkspaceIndexResult<Option<String>> {
        let Some(file) = self.state.files.get(path.as_str()) else {
            return Ok(None);
        };
        let mut source = String::new();
        for chunk in file.chunks.iter() {
            if chunk.start_byte > source.len() || chunk.end_byte < source.len() {
                return Err(WorkspaceIndexError::InvalidConfig(
                    "catalog source ranges are inconsistent".into(),
                ));
            }
            let offset = source.len() - chunk.start_byte;
            let tail = chunk.text.get(offset..).ok_or_else(|| {
                WorkspaceIndexError::InvalidConfig("catalog source range is not UTF-8".into())
            })?;
            source.push_str(tail);
        }
        Ok(Some(source))
    }

    pub fn chunks(&self) -> Arc<[Arc<WorkspaceChunk>]> {
        Arc::clone(&self.state.chunks)
    }

    /// Admission identity for the durable generation, when the chunking
    /// strategy has a stable encoding. Custom strategies return nothing.
    pub(crate) fn admission_ledger(&self) -> Option<AdmissionLedger> {
        let stamp = self.state.admission_stamp.as_ref()?;
        let strategy = stamp.strategy.clone()?;
        let mut files = Vec::with_capacity(self.state.files.len());
        for file in self.state.files.values() {
            files.push(AdmittedFileRecord {
                path: file.manifest.path.clone(),
                size: file.manifest.size,
                modified_ms: file.manifest.modified_ms,
                language: file.manifest.language.clone(),
                binary: file.manifest.binary,
                generated: file.manifest.generated,
                content_digest: file.content_digest.to_string(),
                text_bytes: file.text_bytes,
                estimated_index_bytes: file.estimated_index_bytes,
            });
        }
        let mut rejections = self.state.rejections.values().cloned().collect::<Vec<_>>();
        rejections.sort_by(|left, right| left.path.cmp(&right.path));
        Some(AdmissionLedger {
            schema_version: ADMISSION_SCHEMA_VERSION,
            limits: AdmissionLimits::from_limits(stamp.limits),
            chunking: AdmissionChunking::from_chunking(stamp.chunking),
            strategy,
            lexical_engine: stamp.lexical_engine.clone(),
            build_engine: stamp.build_engine.clone(),
            files,
            rejections,
        })
    }

    pub fn lexical_search(
        &self,
        request: &LexicalSearchRequest,
    ) -> Result<LexicalSearchResult, WorkspaceIndexError> {
        search_catalog(self, request)
    }
}

/// Atomic, bounded, session-owned catalog of workspace source chunks.
pub struct WorkspaceChunkCatalog {
    chunking: ChunkingConfig,
    chunking_strategy: WorkspaceChunkingStrategy,
    limits: ChunkCatalogLimits,
    lexical_engine: WorkspaceLexicalEngine,
    build_engine: WorkspaceLexicalEngine,
    state: RwLock<Arc<CatalogState>>,
    updates: watch::Sender<ChunkCatalogSnapshot>,
}

impl std::fmt::Debug for WorkspaceChunkCatalog {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("WorkspaceChunkCatalog")
            .field("chunking", &self.chunking)
            .field("chunking_strategy", &self.chunking_strategy)
            .field("lexical_engine", &self.lexical_engine)
            .field("limits", &self.limits)
            .field("snapshot", &self.snapshot().ok())
            .finish()
    }
}

impl WorkspaceChunkCatalog {
    /// Replace one admitted generation without creating a scanner, watcher or model runtime.
    pub fn replace_documents(
        &self,
        source_revision: u64,
        documents: Vec<WorkspaceCatalogDocument>,
    ) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        self.replace_documents_cancellable(source_revision, documents, || false)
    }

    /// A host can withdraw a cold generation between bounded per-file builds.
    pub fn replace_documents_cancellable(
        &self,
        source_revision: u64,
        documents: Vec<WorkspaceCatalogDocument>,
        cancelled: impl Fn() -> bool,
    ) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        let expected = self.snapshot()?.revision();
        let count = documents.len();
        check_limit("file count", count, self.limits.max_files)?;
        let source_bytes = documents.iter().fold(0usize, |size, document| {
            size.saturating_add(document.text.len())
        });
        check_limit("text byte", source_bytes, self.limits.max_text_bytes)?;
        let mut files = BTreeMap::new();
        let mut usage = CatalogUsage::default();
        for document in documents {
            if cancelled() {
                return Err(WorkspaceIndexError::Cancelled);
            }
            let path = &document.manifest.path;
            if !safe_relative_path(path)
                || path.len() > 4096
                || path.contains(['\\', '\0'])
                || path.split('/').any(|part| matches!(part, "" | "." | ".."))
                || document.manifest.size != document.text.len() as u64
                || files.contains_key(path)
            {
                return Err(WorkspaceIndexError::InvalidConfig(
                    "catalog document paths must be unique, relative and match their source size"
                        .into(),
                ));
            }
            let path = path.clone();
            let file = Arc::new(CatalogFile::build(
                document.manifest,
                source_revision,
                &document.text,
                self.chunking,
                &self.chunking_strategy,
                self.build_engine,
            )?);
            usage.try_add(&file, self.limits)?;
            files.insert(path, file);
        }
        if cancelled() {
            return Err(WorkspaceIndexError::Cancelled);
        }
        self.publish_reconciliation(expected, source_revision, files, count, 0)
    }

    pub fn new(
        chunking: ChunkingConfig,
        limits: ChunkCatalogLimits,
    ) -> WorkspaceIndexResult<Arc<Self>> {
        Self::new_with_strategy_and_engine(
            WorkspaceChunkingStrategy::Lines,
            chunking,
            limits,
            WorkspaceLexicalEngine::default(),
        )
    }

    /// Construct a catalog with an explicit lexical engine.
    pub fn new_with_engine(
        chunking: ChunkingConfig,
        limits: ChunkCatalogLimits,
        lexical_engine: WorkspaceLexicalEngine,
    ) -> WorkspaceIndexResult<Arc<Self>> {
        Self::new_with_strategy_and_engine(
            WorkspaceChunkingStrategy::Lines,
            chunking,
            limits,
            lexical_engine,
        )
    }

    /// Construct a bounded catalog with an explicit text splitting strategy.
    pub fn new_with_strategy(
        chunking_strategy: WorkspaceChunkingStrategy,
        chunking: ChunkingConfig,
        limits: ChunkCatalogLimits,
    ) -> WorkspaceIndexResult<Arc<Self>> {
        Self::new_with_strategy_and_engine(
            chunking_strategy,
            chunking,
            limits,
            WorkspaceLexicalEngine::default(),
        )
    }

    /// Construct a bounded catalog with explicit chunking and lexical engines.
    pub fn new_with_strategy_and_engine(
        chunking_strategy: WorkspaceChunkingStrategy,
        chunking: ChunkingConfig,
        limits: ChunkCatalogLimits,
        lexical_engine: WorkspaceLexicalEngine,
    ) -> WorkspaceIndexResult<Arc<Self>> {
        let chunking = chunking.validate()?;
        chunking_strategy
            .validate_for(chunking)
            .map_err(|error| super::chunking_strategy::map_strategy_error("<catalog>", error))?;
        let limits = limits.validate()?;
        if lexical_engine == WorkspaceLexicalEngine::AsterVec && !cfg!(feature = "aster-vec-fts") {
            return Err(WorkspaceIndexError::InvalidConfig(
                "WorkspaceLexicalEngine::AsterVec requires the aster-vec-fts feature".to_owned(),
            ));
        }
        let state = Arc::new(CatalogState::default());
        let (updates, _) = watch::channel(ChunkCatalogSnapshot {
            state: Arc::clone(&state),
            lexical_engine,
        });
        Ok(Arc::new(Self {
            chunking,
            chunking_strategy,
            limits,
            lexical_engine,
            build_engine: lexical_engine,
            state: RwLock::new(state),
            updates,
        }))
    }

    pub(crate) fn default_catalog() -> Arc<Self> {
        Self::default_catalog_with_engine(WorkspaceLexicalEngine::default())
    }

    /// Construct the automatic catalog with a caller-selected fallback
    /// engine. The durable workspace projection uses aster-vec for the
    /// corpus-wide index; keeping this admission catalog portable avoids
    /// opening one native collection per source file during a cold scan.
    pub(crate) fn default_catalog_with_engine(engine: WorkspaceLexicalEngine) -> Arc<Self> {
        Self::default_catalog_with_engines(engine, engine)
    }

    /// Construct the automatic catalog with separate reported and admission
    /// engines. The durable aster-vec path reports its native engine to callers,
    /// while its cold admission fallback can build portable partitions.
    pub(crate) fn default_catalog_with_engines(
        lexical_engine: WorkspaceLexicalEngine,
        build_engine: WorkspaceLexicalEngine,
    ) -> Arc<Self> {
        let state = Arc::new(CatalogState::default());
        let (updates, _) = watch::channel(ChunkCatalogSnapshot {
            state: Arc::clone(&state),
            lexical_engine,
        });
        Arc::new(Self {
            chunking: ChunkingConfig::default(),
            chunking_strategy: WorkspaceChunkingStrategy::Lines,
            limits: ChunkCatalogLimits::default(),
            lexical_engine,
            build_engine,
            state: RwLock::new(state),
            updates,
        })
    }

    pub(crate) fn subscribe(&self) -> watch::Receiver<ChunkCatalogSnapshot> {
        self.updates.subscribe()
    }

    pub fn snapshot(&self) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        self.state
            .read()
            .map(|state| ChunkCatalogSnapshot {
                state: Arc::clone(&state),
                lexical_engine: self.lexical_engine,
            })
            .map_err(|_| WorkspaceIndexError::LockPoisoned)
    }

    /// Replace one caller-admitted file and atomically publish a new revision.
    pub fn replace_file(
        &self,
        path: &WorkspacePath,
        language: Option<&str>,
        source_revision: u64,
        content: &str,
    ) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        if path.is_root() || !safe_relative_path(path.as_str()) {
            return Err(WorkspaceIndexError::InvalidConfig(
                "catalog paths must be normalized workspace-relative files".to_owned(),
            ));
        }
        let file = LocalWorkspaceFile {
            path: path.as_str().to_owned(),
            size: content.len() as u64,
            modified_ms: None,
            language: language.map(str::to_owned),
            status: LocalWorkspaceFileStatus::Unknown,
            binary: false,
            generated: false,
        };
        let replacement = Arc::new(CatalogFile::build(
            file,
            source_revision,
            content,
            self.chunking,
            &self.chunking_strategy,
            self.lexical_engine,
        )?);
        let mut state = self
            .state
            .write()
            .map_err(|_| WorkspaceIndexError::LockPoisoned)?;
        let mut files = state.files.clone();
        files.insert(path.as_str().to_owned(), replacement);
        let eligible_file_count = files.len();
        let mut rejections = state.rejections.clone();
        rejections.remove(path.as_str());
        self.publish_locked(
            &mut state,
            source_revision,
            files,
            eligible_file_count,
            0,
            rejections,
        )
    }

    pub fn remove_file(
        &self,
        path: &WorkspacePath,
        source_revision: u64,
    ) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        if path.is_root() || !safe_relative_path(path.as_str()) {
            return Err(WorkspaceIndexError::InvalidConfig(
                "catalog paths must be normalized workspace-relative files".to_owned(),
            ));
        }
        let mut state = self
            .state
            .write()
            .map_err(|_| WorkspaceIndexError::LockPoisoned)?;
        let mut files = state.files.clone();
        files.remove(path.as_str());
        let eligible_file_count = files.len();
        let mut rejections = state.rejections.clone();
        rejections.remove(path.as_str());
        self.publish_locked(
            &mut state,
            source_revision,
            files,
            eligible_file_count,
            0,
            rejections,
        )
    }

    pub fn clear(&self, source_revision: u64) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        let mut state = self
            .state
            .write()
            .map_err(|_| WorkspaceIndexError::LockPoisoned)?;
        self.publish_locked(
            &mut state,
            source_revision,
            BTreeMap::new(),
            0,
            0,
            BTreeMap::new(),
        )
    }

    pub(crate) fn chunking(&self) -> ChunkingConfig {
        self.chunking
    }

    pub(crate) fn chunking_strategy(&self) -> WorkspaceChunkingStrategy {
        self.chunking_strategy.clone()
    }

    pub(crate) fn limits(&self) -> ChunkCatalogLimits {
        self.limits
    }

    /// Return the typed lexical engine selected for this catalog.
    pub fn lexical_engine(&self) -> WorkspaceLexicalEngine {
        self.lexical_engine
    }

    pub(crate) fn build_engine(&self) -> WorkspaceLexicalEngine {
        self.build_engine
    }

    pub(crate) fn publish_reconciliation(
        &self,
        expected_revision: u64,
        source_revision: u64,
        files: BTreeMap<String, Arc<CatalogFile>>,
        eligible_file_count: usize,
        failed_file_count: usize,
    ) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        self.publish_reconciliation_with_rejections(
            expected_revision,
            source_revision,
            files,
            eligible_file_count,
            failed_file_count,
            BTreeMap::new(),
        )
    }

    pub(crate) fn publish_reconciliation_with_rejections(
        &self,
        expected_revision: u64,
        source_revision: u64,
        files: BTreeMap<String, Arc<CatalogFile>>,
        eligible_file_count: usize,
        failed_file_count: usize,
        rejections: BTreeMap<String, AdmissionRejectionRecord>,
    ) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        let mut state = self
            .state
            .write()
            .map_err(|_| WorkspaceIndexError::LockPoisoned)?;
        if state.revision != expected_revision {
            return Err(WorkspaceIndexError::ConcurrentUpdate {
                expected: expected_revision,
                actual: state.revision,
            });
        }
        self.publish_locked(
            &mut state,
            source_revision,
            files,
            eligible_file_count,
            failed_file_count,
            rejections,
        )
    }

    fn publish_locked(
        &self,
        state: &mut Arc<CatalogState>,
        source_revision: u64,
        files: BTreeMap<String, Arc<CatalogFile>>,
        eligible_file_count: usize,
        failed_file_count: usize,
        rejections: BTreeMap<String, AdmissionRejectionRecord>,
    ) -> WorkspaceIndexResult<ChunkCatalogSnapshot> {
        if files.len().saturating_add(failed_file_count) > eligible_file_count {
            return Err(WorkspaceIndexError::InvalidConfig(
                "catalog coverage counts are inconsistent".to_owned(),
            ));
        }
        let usage = CatalogUsage::from_files(files.values(), self.limits)?;
        let chunks = files
            .values()
            .flat_map(|file| file.chunks.iter().cloned())
            .collect::<Vec<_>>();
        if source_revision < state.source_revision {
            return Err(WorkspaceIndexError::StaleRevision {
                requested: source_revision,
                current: state.source_revision,
            });
        }
        let next = Arc::new(CatalogState {
            revision: state.revision.saturating_add(1),
            source_revision,
            files,
            chunks: Arc::from(chunks),
            text_bytes: usage.text_bytes,
            estimated_index_bytes: usage.index_bytes,
            eligible_file_count,
            failed_file_count,
            rejections,
            admission_stamp: Some(AdmissionStamp::from_catalog(self)),
        });
        *state = Arc::clone(&next);
        let snapshot = ChunkCatalogSnapshot {
            state: next,
            lexical_engine: self.lexical_engine,
        };
        self.updates.send_replace(snapshot.clone());
        Ok(snapshot)
    }
}

fn safe_relative_path(path: &str) -> bool {
    !path.is_empty()
        && Path::new(path)
            .components()
            .all(|component| matches!(component, Component::Normal(_) | Component::CurDir))
}

#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct CatalogUsage {
    files: usize,
    chunks: usize,
    text_bytes: usize,
    index_bytes: usize,
}

impl CatalogUsage {
    pub(crate) fn from_files<'a>(
        files: impl IntoIterator<Item = &'a Arc<CatalogFile>>,
        limits: ChunkCatalogLimits,
    ) -> WorkspaceIndexResult<Self> {
        let mut usage = Self::default();
        for file in files {
            usage.try_add(file, limits)?;
        }
        Ok(usage)
    }

    pub(crate) fn try_add(
        &mut self,
        file: &CatalogFile,
        limits: ChunkCatalogLimits,
    ) -> WorkspaceIndexResult<()> {
        let requested_files = self.files.saturating_add(1);
        let requested_chunks = self.chunks.saturating_add(file.chunks.len());
        let requested_text = self.text_bytes.saturating_add(file.text_bytes);
        let requested_index = self.index_bytes.saturating_add(file.estimated_index_bytes);
        check_limit("file count", requested_files, limits.max_files)?;
        check_limit("chunk count", requested_chunks, limits.max_chunks)?;
        check_limit("text byte", requested_text, limits.max_text_bytes)?;
        check_limit(
            "index byte estimate",
            requested_index,
            limits.max_index_bytes,
        )?;
        self.files = requested_files;
        self.chunks = requested_chunks;
        self.text_bytes = requested_text;
        self.index_bytes = requested_index;
        Ok(())
    }

    pub(crate) fn file_count(&self) -> usize {
        self.files
    }

    pub(crate) fn index_bytes(&self) -> usize {
        self.index_bytes
    }
}

/// `sha256:` plus 64 hexadecimal digits. [`crate::workspace::retrieval::chunk::digest_content`]
/// always formats a content digest this way.
pub(crate) const CONTENT_DIGEST_TEXT_LEN: usize = 7 + 64;

/// Proven lower bound of [`CatalogFile::estimated_index_bytes`] before a read.
///
/// The build always adds the path length (capacity is at least that), the fixed
/// digest text, and the engine's lexical floor. Chunk storage and real lexical
/// bytes are extra. A file at or under this bound can still be admitted, so
/// callers must read it.
pub(crate) fn minimum_index_bytes(path: &str, lexical_floor: usize) -> usize {
    path.len()
        .saturating_add(CONTENT_DIGEST_TEXT_LEN)
        .saturating_add(lexical_floor)
}

fn check_limit(resource: &'static str, requested: usize, limit: usize) -> WorkspaceIndexResult<()> {
    if requested > limit {
        return Err(WorkspaceIndexError::BudgetExceeded {
            resource,
            requested,
            limit,
        });
    }
    Ok(())
}

#[derive(Default)]
pub(crate) struct CatalogState {
    pub(crate) revision: u64,
    pub(crate) source_revision: u64,
    pub(crate) files: BTreeMap<String, Arc<CatalogFile>>,
    pub(crate) chunks: Arc<[Arc<WorkspaceChunk>]>,
    pub(crate) text_bytes: usize,
    pub(crate) estimated_index_bytes: usize,
    pub(crate) eligible_file_count: usize,
    pub(crate) failed_file_count: usize,
    pub(crate) rejections: BTreeMap<String, AdmissionRejectionRecord>,
    pub(crate) admission_stamp: Option<AdmissionStamp>,
}

pub(crate) struct CatalogFile {
    pub(crate) manifest: LocalWorkspaceFile,
    pub(crate) content_digest: Arc<str>,
    pub(crate) chunks: Arc<[Arc<WorkspaceChunk>]>,
    pub(crate) lexical: Arc<LexicalPartition>,
    pub(crate) text_bytes: usize,
    pub(crate) estimated_index_bytes: usize,
}

impl CatalogFile {
    pub(crate) fn build(
        manifest: LocalWorkspaceFile,
        source_revision: u64,
        content: &str,
        chunking: ChunkingConfig,
        chunking_strategy: &WorkspaceChunkingStrategy,
        lexical_engine: WorkspaceLexicalEngine,
    ) -> WorkspaceIndexResult<Self> {
        let chunked = chunk_file_with_strategy(
            ChunkFileRequest {
                path: &manifest.path,
                language: manifest.language.as_deref(),
                source_revision,
                content,
            },
            chunking,
            chunking_strategy,
        )?;
        let chunks: Arc<[Arc<WorkspaceChunk>]> = Arc::from(chunked.chunks);
        let lexical = Arc::new(LexicalPartition::build(
            Arc::clone(&chunks),
            lexical_engine,
        )?);
        let estimated_index_bytes = lexical
            .estimated_bytes()
            .saturating_add(
                chunks
                    .len()
                    .saturating_mul(std::mem::size_of::<WorkspaceChunk>()),
            )
            .saturating_add(manifest.path.capacity())
            .saturating_add(chunked.content_digest.len());
        debug_assert!(
            estimated_index_bytes
                >= minimum_index_bytes(
                    &manifest.path,
                    super::lexical::lexical_estimate_floor(lexical_engine)
                ),
            "index byte lower bound exceeded the built estimate"
        );
        Ok(Self {
            manifest,
            content_digest: chunked.content_digest,
            chunks,
            lexical,
            text_bytes: chunked.text_bytes,
            estimated_index_bytes,
        })
    }

    pub(crate) fn matches_manifest(&self, candidate: &LocalWorkspaceFile) -> bool {
        self.manifest.path == candidate.path
            && self.manifest.size == candidate.size
            && self.manifest.modified_ms == candidate.modified_ms
            && self.manifest.language == candidate.language
            && self.manifest.binary == candidate.binary
            && self.manifest.generated == candidate.generated
    }

    pub(crate) fn with_manifest(&self, manifest: LocalWorkspaceFile) -> Self {
        Self {
            manifest,
            content_digest: Arc::clone(&self.content_digest),
            chunks: Arc::clone(&self.chunks),
            lexical: Arc::clone(&self.lexical),
            text_bytes: self.text_bytes,
            estimated_index_bytes: self.estimated_index_bytes,
        }
    }
}
