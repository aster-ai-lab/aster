//! Cross-process record of one catalog admission.
//!
//! The in-memory reconciler already reuses a file whose manifest identity has
//! not changed. This ledger is that identity, plus the budget estimate from the
//! admission that produced the durable chunks, so the next process can reuse
//! those chunks instead of reading the source again.

use super::catalog::{self, CatalogFile};
use super::lexical::{self, LexicalPartition};
use super::types::{ChunkCatalogLimits, ChunkingConfig, WorkspaceLexicalEngine};
use super::WorkspaceChunkingStrategy;
use crate::workspace::{LocalWorkspaceFile, LocalWorkspaceFileStatus, WorkspaceChunk};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

pub(crate) const ADMISSION_SCHEMA_VERSION: u32 = 1;
pub(crate) const ADMISSION_FILE: &str = "admission.json";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AdmissionLedger {
    pub schema_version: u32,
    pub limits: AdmissionLimits,
    pub chunking: AdmissionChunking,
    pub strategy: AdmissionStrategy,
    pub lexical_engine: String,
    pub build_engine: String,
    pub files: Vec<AdmittedFileRecord>,
    pub rejections: Vec<AdmissionRejectionRecord>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AdmissionLimits {
    pub max_files: usize,
    pub max_chunks: usize,
    pub max_text_bytes: usize,
    pub max_index_bytes: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AdmissionChunking {
    pub max_lines: usize,
    pub max_bytes: usize,
    pub max_chunks_per_file: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum AdmissionStrategy {
    Lines,
    FixedWindow {
        target_bytes: usize,
        overlap_bytes: usize,
    },
    Recursive {
        target_bytes: usize,
        overlap_bytes: usize,
        separators: Vec<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AdmittedFileRecord {
    pub path: String,
    pub size: u64,
    pub modified_ms: Option<u64>,
    pub language: Option<String>,
    pub binary: bool,
    pub generated: bool,
    pub content_digest: String,
    pub text_bytes: usize,
    pub estimated_index_bytes: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AdmissionRejectionRecord {
    pub path: String,
    pub size: u64,
    pub modified_ms: Option<u64>,
    pub language: Option<String>,
    pub binary: bool,
    pub generated: bool,
    pub kind: AdmissionRejectionKind,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum AdmissionRejectionKind {
    TooManyChunks,
    BudgetExceeded { resource: String },
}

#[derive(Clone, Debug)]
pub(crate) struct AdmissionStamp {
    pub limits: ChunkCatalogLimits,
    pub chunking: ChunkingConfig,
    pub strategy: Option<AdmissionStrategy>,
    pub lexical_engine: String,
    pub build_engine: String,
}

/// Chunks already loaded from a generation, paired with the admission ledger
/// that says which manifest identity those chunks belong to.
#[derive(Clone, Debug)]
pub(crate) struct LoadedAdmission {
    pub ledger: AdmissionLedger,
    pub chunks: Arc<[Arc<WorkspaceChunk>]>,
}

impl AdmissionLimits {
    pub(crate) fn from_limits(limits: ChunkCatalogLimits) -> Self {
        Self {
            max_files: limits.max_files,
            max_chunks: limits.max_chunks,
            max_text_bytes: limits.max_text_bytes,
            max_index_bytes: limits.max_index_bytes,
        }
    }

    pub(crate) fn to_limits(self) -> ChunkCatalogLimits {
        ChunkCatalogLimits {
            max_files: self.max_files,
            max_chunks: self.max_chunks,
            max_text_bytes: self.max_text_bytes,
            max_index_bytes: self.max_index_bytes,
        }
    }
}

impl AdmissionChunking {
    pub(crate) fn from_chunking(chunking: ChunkingConfig) -> Self {
        Self {
            max_lines: chunking.max_lines,
            max_bytes: chunking.max_bytes,
            max_chunks_per_file: chunking.max_chunks_per_file,
        }
    }

    pub(crate) fn to_chunking(self) -> ChunkingConfig {
        ChunkingConfig {
            max_lines: self.max_lines,
            max_bytes: self.max_bytes,
            max_chunks_per_file: self.max_chunks_per_file,
        }
    }
}

impl AdmissionStamp {
    pub(crate) fn from_catalog(catalog: &super::catalog::WorkspaceChunkCatalog) -> Self {
        Self {
            limits: catalog.limits(),
            chunking: catalog.chunking(),
            strategy: catalog.chunking_strategy().admission_strategy(),
            lexical_engine: catalog.lexical_engine().stable_id().to_owned(),
            build_engine: catalog.build_engine().stable_id().to_owned(),
        }
    }
}

impl WorkspaceChunkingStrategy {
    pub(crate) fn admission_strategy(&self) -> Option<AdmissionStrategy> {
        match self {
            Self::Lines => Some(AdmissionStrategy::Lines),
            Self::FixedWindow(options) => Some(AdmissionStrategy::FixedWindow {
                target_bytes: options.target_bytes,
                overlap_bytes: options.overlap_bytes,
            }),
            Self::Recursive(options) => Some(AdmissionStrategy::Recursive {
                target_bytes: options.target_bytes,
                overlap_bytes: options.overlap_bytes,
                separators: options
                    .separators()
                    .iter()
                    .map(|separator| separator.to_string())
                    .collect(),
            }),
            Self::Custom(_) => None,
        }
    }
}

pub(crate) fn engine_from_stable_id(id: &str) -> Option<WorkspaceLexicalEngine> {
    match id {
        "aster_vec_fts_v1" => Some(WorkspaceLexicalEngine::AsterVec),
        "portable_bm25_v1" => Some(WorkspaceLexicalEngine::Portable),
        _ => None,
    }
}

pub(crate) fn known_budget_resource(resource: &str) -> Option<&'static str> {
    match resource {
        "file count" => Some("file count"),
        "chunk count" => Some("chunk count"),
        "text byte" => Some("text byte"),
        "index byte estimate" => Some("index byte estimate"),
        _ => None,
    }
}

impl AdmissionLedger {
    pub(crate) fn matches_catalog(&self, catalog: &super::catalog::WorkspaceChunkCatalog) -> bool {
        self.schema_version == ADMISSION_SCHEMA_VERSION
            && self.limits.to_limits() == catalog.limits()
            && self.chunking.to_chunking() == catalog.chunking()
            && catalog.chunking_strategy().admission_strategy().as_ref() == Some(&self.strategy)
            && self.lexical_engine == catalog.lexical_engine().stable_id()
            && self.build_engine == catalog.build_engine().stable_id()
    }
}

impl LoadedAdmission {
    /// Structural check used while opening a generation.
    ///
    /// It does not rebuild lexical partitions. [`Self::restore`] does that
    /// once, on the catalog task.
    pub(crate) fn is_consistent(&self) -> bool {
        let Some(build_engine) = engine_from_stable_id(&self.ledger.build_engine) else {
            return false;
        };
        if self.ledger.schema_version != ADMISSION_SCHEMA_VERSION {
            return false;
        }
        let grouped = group_chunks(&self.chunks);
        let mut admitted = BTreeSet::new();
        for record in &self.ledger.files {
            if !admitted.insert(record.path.as_str()) {
                return false;
            }
            let Some(chunks) = grouped.get(&record.path) else {
                return false;
            };
            if !chunks_match_record(record, chunks, build_engine) {
                return false;
            }
        }
        for record in &self.ledger.rejections {
            if admitted.contains(record.path.as_str()) {
                return false;
            }
            if let AdmissionRejectionKind::BudgetExceeded { resource } = &record.kind {
                if known_budget_resource(resource).is_none() {
                    return false;
                }
            }
        }
        true
    }

    /// Rebuild admitted files from chunks already in memory.
    ///
    /// Returns nothing when any admitted file is missing, internally
    /// inconsistent, or below the unread index-byte floor. The caller then
    /// reads sources the same way a cold catalog does.
    pub(crate) fn restore(&self) -> Option<RestoredAdmission> {
        if !self.is_consistent() {
            return None;
        }
        let build_engine = engine_from_stable_id(&self.ledger.build_engine)?;
        let by_path = group_chunks(&self.chunks);
        let mut files = BTreeMap::new();
        for record in &self.ledger.files {
            let restored = restore_file(record, by_path.get(&record.path)?, build_engine)?;
            files.insert(record.path.clone(), Arc::new(restored));
        }
        let mut rejections = BTreeMap::new();
        for record in &self.ledger.rejections {
            if files.contains_key(&record.path) {
                return None;
            }
            let kind = match &record.kind {
                AdmissionRejectionKind::TooManyChunks => AdmissionRejectionKind::TooManyChunks,
                AdmissionRejectionKind::BudgetExceeded { resource } => {
                    let resource = known_budget_resource(resource)?;
                    AdmissionRejectionKind::BudgetExceeded {
                        resource: resource.to_owned(),
                    }
                }
            };
            rejections.insert(record.path.clone(), record.clone_with_kind(kind));
        }
        Some(RestoredAdmission { files, rejections })
    }
}

#[derive(Clone)]
pub(crate) struct RestoredAdmission {
    pub files: BTreeMap<String, Arc<CatalogFile>>,
    pub rejections: BTreeMap<String, AdmissionRejectionRecord>,
}

impl AdmissionRejectionRecord {
    fn clone_with_kind(&self, kind: AdmissionRejectionKind) -> Self {
        Self {
            path: self.path.clone(),
            size: self.size,
            modified_ms: self.modified_ms,
            language: self.language.clone(),
            binary: self.binary,
            generated: self.generated,
            kind,
        }
    }
}

fn group_chunks(chunks: &[Arc<WorkspaceChunk>]) -> BTreeMap<String, Vec<Arc<WorkspaceChunk>>> {
    let mut by_path: BTreeMap<String, Vec<Arc<WorkspaceChunk>>> = BTreeMap::new();
    for chunk in chunks {
        by_path
            .entry(chunk.path.to_string())
            .or_default()
            .push(Arc::clone(chunk));
    }
    by_path
}

fn chunks_match_record(
    record: &AdmittedFileRecord,
    chunks: &[Arc<WorkspaceChunk>],
    build_engine: WorkspaceLexicalEngine,
) -> bool {
    !chunks.is_empty()
        && record.estimated_index_bytes
            >= catalog::minimum_index_bytes(
                &record.path,
                lexical::lexical_estimate_floor(build_engine),
            )
        && chunks.iter().all(|chunk| {
            chunk.path.as_ref() == record.path
                && chunk.content_digest.as_ref() == record.content_digest
        })
}

fn restore_file(
    record: &AdmittedFileRecord,
    chunks: &[Arc<WorkspaceChunk>],
    build_engine: WorkspaceLexicalEngine,
) -> Option<CatalogFile> {
    if !chunks_match_record(record, chunks, build_engine) {
        return None;
    }
    let mut ordered = chunks.to_vec();
    ordered.sort_by(|left, right| {
        left.start_byte
            .cmp(&right.start_byte)
            .then(left.end_byte.cmp(&right.end_byte))
            .then(left.id.as_str().cmp(right.id.as_str()))
    });
    let chunks: Arc<[Arc<WorkspaceChunk>]> = Arc::from(ordered);
    let lexical = LexicalPartition::build(Arc::clone(&chunks), build_engine).ok()?;
    Some(CatalogFile {
        manifest: LocalWorkspaceFile {
            path: record.path.clone(),
            size: record.size,
            modified_ms: record.modified_ms,
            language: record.language.clone(),
            status: LocalWorkspaceFileStatus::Unknown,
            binary: record.binary,
            generated: record.generated,
        },
        content_digest: Arc::from(record.content_digest.as_str()),
        chunks,
        lexical: Arc::new(lexical),
        text_bytes: record.text_bytes,
        estimated_index_bytes: record.estimated_index_bytes,
    })
}
