use super::super::admission::LoadedAdmission;
use super::super::catalog::{self, CatalogFile, ChunkCatalogSnapshot, WorkspaceChunkCatalog};
use super::super::chunk::digest_content;
use super::super::eligibility::WorkspaceEligibilityPolicy;
use super::super::lexical::lexical_estimate_floor;
use super::super::tool_io::ToolIoGate;
use super::super::types::{ChunkCatalogLimits, ChunkingConfig, WorkspaceLexicalEngine};
use super::super::WorkspaceChunkingStrategy;
use super::{CatalogReconcileFailureKind, WorkspaceCatalogReconciler};
use crate::workspace::{
    LocalWorkspaceFile, LocalWorkspaceFileStatus, LocalWorkspaceManifestSnapshot,
    WorkspaceDirEntry, WorkspaceError, WorkspaceFileSystem, WorkspacePath, WorkspaceResult,
    WorkspaceWriteOutcome,
};
use async_trait::async_trait;
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

#[test]
fn content_digest_text_matches_the_fixed_lower_bound() {
    for content in ["", "abc"] {
        assert_eq!(
            digest_content(content).len(),
            catalog::CONTENT_DIGEST_TEXT_LEN,
            "{content:?}"
        );
    }
}

#[test]
fn built_index_estimate_covers_the_unread_lower_bound() {
    let samples = [
        ("empty.rs", ""),
        ("dots.rs", "..."),
        ("a.rs", "a"),
        (
            "kept.rs",
            "fn kept() {\n    let value = \"index-bound\";\n    let _ = value;\n}\n",
        ),
    ];
    for (path, content) in samples {
        assert_estimate_covers_floor(WorkspaceLexicalEngine::Portable, path, content);
        #[cfg(feature = "aster-vec-fts")]
        assert_estimate_covers_floor(WorkspaceLexicalEngine::AsterVec, path, content);
    }
}

fn assert_estimate_covers_floor(engine: WorkspaceLexicalEngine, path: &str, content: &str) {
    let built = CatalogFile::build(
        manifest_file(path, content),
        1,
        content,
        ChunkingConfig::default(),
        &WorkspaceChunkingStrategy::Lines,
        engine,
    )
    .unwrap_or_else(|error| panic!("build {path} on {engine:?}: {error}"));
    let minimum = catalog::minimum_index_bytes(path, lexical_estimate_floor(engine));
    assert!(
        built.estimated_index_bytes >= minimum,
        "{engine:?} {path} estimate {} is below the unread bound {minimum}",
        built.estimated_index_bytes
    );
}

#[tokio::test]
async fn exact_index_budget_skips_the_next_file_without_reading_it() {
    let docs = owned(&[("a.rs", "fn a() {}\n"), ("z.rs", "fn z() {}\n")]);
    let measured = measure(WorkspaceLexicalEngine::Portable, &docs).await;
    let limit = *measured.get("a.rs").expect("a.rs estimate");
    let limits = index_limit(limit);
    let (reconciler, files, snapshot) =
        open_reconciler(WorkspaceLexicalEngine::Portable, limits, &docs, Some(1));
    let report = reconciler
        .reconcile_snapshot(&snapshot)
        .await
        .expect("limited reconcile");

    assert_eq!(report.read_paths, vec!["a.rs".to_owned()]);
    assert_eq!(paths_of(&reconciler), vec!["a.rs".to_owned()]);
    assert_eq!(
        budget_failure(&report, "z.rs"),
        "index byte estimate",
        "z.rs must be rejected for the index budget, not dropped"
    );
    assert!(
        !files.take_reads().contains(&"z.rs".to_owned()),
        "z.rs was read after its lower bound already missed the remaining budget"
    );

    let again = reconciler
        .reconcile_snapshot(&snapshot)
        .await
        .expect("cached reconcile");
    assert!(
        again.read_paths.is_empty(),
        "negative cache reread {:?}",
        again.read_paths
    );
    assert_eq!(paths_of(&reconciler), vec!["a.rs".to_owned()]);
}

#[tokio::test]
async fn filled_batch_does_not_read_a_later_file_that_cannot_fit() {
    let mut docs = (0..8)
        .map(|index| (format!("f{index}.rs"), "fn kept() {}\n".to_owned()))
        .collect::<Vec<_>>();
    docs.push(("z.rs".to_owned(), "fn kept() {}\n".to_owned()));
    let measured = measure(WorkspaceLexicalEngine::Portable, &docs).await;
    let admitted = (0..8)
        .map(|index| format!("f{index}.rs"))
        .collect::<Vec<_>>();
    let limit = admitted
        .iter()
        .map(|path| *measured.get(path).expect("measured file"))
        .fold(0usize, usize::saturating_add);
    let (reconciler, files, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        index_limit(limit),
        &docs,
        None,
    );
    let report = reconciler
        .reconcile_snapshot(&snapshot)
        .await
        .expect("batch reconcile");

    assert_eq!(report.read_paths, admitted);
    assert_eq!(paths_of(&reconciler), admitted);
    assert_eq!(budget_failure(&report, "z.rs"), "index byte estimate");
    assert!(!files.take_reads().iter().any(|path| path == "z.rs"));
}

#[tokio::test]
async fn later_smaller_file_is_indexed_after_a_larger_file_misses() {
    let large = "fn m() {}\n".repeat(6_400);
    let docs = owned(&[
        ("a.rs", "fn a() {}\n"),
        ("m.rs", large.as_str()),
        ("z.rs", "fn z() {}\n"),
    ]);
    let measured = measure(WorkspaceLexicalEngine::Portable, &docs).await;
    let estimate_a = *measured.get("a.rs").expect("a.rs");
    let estimate_m = *measured.get("m.rs").expect("m.rs");
    let estimate_z = *measured.get("z.rs").expect("z.rs");
    assert!(
        estimate_m > estimate_z,
        "m.rs estimate {estimate_m} must exceed z.rs estimate {estimate_z}"
    );
    let (reconciler, files, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        index_limit(estimate_a.saturating_add(estimate_z)),
        &docs,
        None,
    );
    let report = reconciler
        .reconcile_snapshot(&snapshot)
        .await
        .expect("ordered reconcile");

    assert_eq!(
        paths_of(&reconciler),
        vec!["a.rs".to_owned(), "z.rs".to_owned()]
    );
    assert_eq!(budget_failure(&report, "m.rs"), "index byte estimate");
    let reads = files.take_reads();
    assert!(reads.contains(&"a.rs".to_owned()));
    assert!(reads.contains(&"z.rs".to_owned()));
}

#[tokio::test]
async fn budget_rejection_is_retried_when_removed_files_free_capacity() {
    let large = "fn m() {}\n".repeat(6_400);
    let docs = owned(&[("a.rs", "fn a() {}\n"), ("m.rs", large.as_str())]);
    let measured = measure(WorkspaceLexicalEngine::Portable, &docs).await;
    let estimate_a = *measured.get("a.rs").expect("a.rs");
    let estimate_m = *measured.get("m.rs").expect("m.rs");
    assert!(estimate_a < estimate_m);
    let limits = index_limit(estimate_m);
    let (reconciler, files, snapshot) =
        open_reconciler(WorkspaceLexicalEngine::Portable, limits, &docs, None);
    let first = reconciler
        .reconcile_snapshot(&snapshot)
        .await
        .expect("first reconcile");
    assert_eq!(paths_of(&reconciler), vec!["a.rs".to_owned()]);
    assert_eq!(budget_failure(&first, "m.rs"), "index byte estimate");
    files.take_reads();

    let only_large = owned(&[("m.rs", large.as_str())]);
    let next = manifest_snapshot(2, &only_large);
    let second = reconciler
        .reconcile_snapshot(&next)
        .await
        .expect("retry after capacity returns");
    assert_eq!(second.read_paths, vec!["m.rs".to_owned()]);
    assert!(second.failures.is_empty(), "{:?}", second.failures);
    assert_eq!(paths_of(&reconciler), vec!["m.rs".to_owned()]);
}

#[tokio::test]
async fn warm_admission_reuses_unchanged_files_without_reading() {
    let docs = owned(&[("a.rs", "fn a() {}\n"), ("b.rs", "fn b() {}\n")]);
    let (first, files, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    first
        .reconcile_snapshot(&snapshot)
        .await
        .expect("cold reconcile");
    files.take_reads();
    let loaded = loaded_admission(&first);
    let (second, second_files, _) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    second.offer_admission(loaded);
    second.seed_loaded_admission(false).await;
    let seeded = second.catalog_snapshot().expect("seeded snapshot");
    assert_eq!(
        seeded.source_revision(),
        0,
        "seed must not publish a source revision"
    );
    assert_eq!(seeded.paths(), vec!["a.rs".to_owned(), "b.rs".to_owned()]);

    let report = second
        .reconcile_snapshot(&snapshot)
        .await
        .expect("warm reconcile");
    assert!(
        report.read_paths.is_empty(),
        "unchanged files were reread: {:?}",
        report.read_paths
    );
    assert!(second_files.take_reads().is_empty());
    assert_eq!(paths_of(&second), paths_of_docs(&docs));
    assert!(report.source_revision > 0);
}

#[tokio::test]
async fn warm_admission_rereads_only_the_file_whose_identity_changed() {
    let docs = owned(&[("a.rs", "fn a() {}\n"), ("b.rs", "fn b() {}\n")]);
    let (first, _, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    first
        .reconcile_snapshot(&snapshot)
        .await
        .expect("cold reconcile");
    let loaded = loaded_admission(&first);
    let mut changed = snapshot.clone();
    changed.version = 2;
    changed.files[0].modified_ms = Some(9);

    let (cold, _, _) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    cold.reconcile_snapshot(&changed)
        .await
        .expect("cold reconcile of the changed manifest");

    let (warm, _, _) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    warm.offer_admission(loaded);
    let report = warm
        .reconcile_snapshot(&changed)
        .await
        .expect("warm reconcile");
    assert_eq!(report.read_paths, vec!["a.rs".to_owned()]);
    assert_eq!(paths_of(&warm), paths_of(&cold));
}

#[tokio::test]
async fn warm_admission_retries_a_budget_rejection_after_a_file_is_removed() {
    let large = "fn m() {}\n".repeat(6_400);
    let docs = owned(&[("a.rs", "fn a() {}\n"), ("m.rs", large.as_str())]);
    let measured = measure(WorkspaceLexicalEngine::Portable, &docs).await;
    let estimate_m = *measured.get("m.rs").expect("m.rs");
    let (first, _, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        index_limit(estimate_m),
        &docs,
        None,
    );
    let cold = first
        .reconcile_snapshot(&snapshot)
        .await
        .expect("cold reconcile");
    assert_eq!(paths_of(&first), vec!["a.rs".to_owned()]);
    assert_eq!(budget_failure(&cold, "m.rs"), "index byte estimate");
    let loaded = loaded_admission(&first);

    let only_large = owned(&[("m.rs", large.as_str())]);
    let (warm, _, _) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        index_limit(estimate_m),
        &only_large,
        None,
    );
    warm.offer_admission(loaded);
    let report = warm
        .reconcile_snapshot(&manifest_snapshot(2, &only_large))
        .await
        .expect("warm retry");
    assert_eq!(report.read_paths, vec!["m.rs".to_owned()]);
    assert!(report.failures.is_empty(), "{:?}", report.failures);
    assert_eq!(paths_of(&warm), vec!["m.rs".to_owned()]);
}

#[tokio::test]
async fn warm_admission_ignores_a_ledger_for_different_limits_or_engine() {
    let docs = owned(&[("a.rs", "fn a() {}\n")]);
    let (first, _, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    first
        .reconcile_snapshot(&snapshot)
        .await
        .expect("cold reconcile");
    let mut wrong_limits = loaded_admission(&first);
    wrong_limits.ledger.limits.max_index_bytes = 1;
    let (limits, limit_files, _) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    limits.offer_admission(wrong_limits);
    let report = limits
        .reconcile_snapshot(&snapshot)
        .await
        .expect("mismatched limits");
    assert_eq!(report.read_paths, vec!["a.rs".to_owned()]);
    assert!(!limit_files.take_reads().is_empty());

    let mut wrong_engine = loaded_admission(&first);
    wrong_engine.ledger.build_engine = "not-an-engine".to_owned();
    let (engine, _, _) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    engine.offer_admission(wrong_engine);
    let report = engine
        .reconcile_snapshot(&snapshot)
        .await
        .expect("mismatched engine");
    assert_eq!(report.read_paths, vec!["a.rs".to_owned()]);
}

#[tokio::test]
async fn full_rebuild_discards_a_loaded_admission() {
    let docs = owned(&[("a.rs", "fn a() {}\n")]);
    let (first, _, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    first
        .reconcile_snapshot(&snapshot)
        .await
        .expect("cold reconcile");
    let loaded = loaded_admission(&first);
    let (second, _, _) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        None,
    );
    second.offer_admission(loaded);
    let report = second
        .reconcile_after_lag(&snapshot)
        .await
        .expect("lag rebuild");
    assert_eq!(report.read_paths, vec!["a.rs".to_owned()]);
    assert!(report.full_rebuild);
}

fn loaded_admission(reconciler: &WorkspaceCatalogReconciler) -> LoadedAdmission {
    let snapshot = reconciler.catalog_snapshot().expect("snapshot");
    LoadedAdmission {
        ledger: snapshot
            .admission_ledger()
            .expect("published catalog exports an admission ledger"),
        chunks: snapshot.chunks(),
    }
}

fn paths_of_docs(docs: &[(String, String)]) -> Vec<String> {
    let mut paths = docs
        .iter()
        .map(|(path, _)| path.clone())
        .collect::<Vec<_>>();
    paths.sort();
    paths
}

#[tokio::test]
async fn exhausted_file_count_rejects_the_remainder_without_reading() {
    let docs = owned(&[("a.rs", "fn a() {}\n"), ("z.rs", "fn z() {}\n")]);
    let limits = ChunkCatalogLimits {
        max_files: 1,
        ..ChunkCatalogLimits::default()
    };
    let (reconciler, files, snapshot) =
        open_reconciler(WorkspaceLexicalEngine::Portable, limits, &docs, None);
    let report = reconciler
        .reconcile_snapshot(&snapshot)
        .await
        .expect("file-count reconcile");
    assert_eq!(report.read_paths, vec!["a.rs".to_owned()]);
    assert_eq!(paths_of(&reconciler), vec!["a.rs".to_owned()]);
    assert_eq!(budget_failure(&report, "z.rs"), "file count");
    assert!(!files.take_reads().iter().any(|path| path == "z.rs"));
}

#[tokio::test]
async fn held_catalog_stays_at_revision_zero_until_release() {
    let temp = tempfile::tempdir().expect("tempdir");
    std::fs::write(temp.path().join("a.rs"), "fn a() {}\n").expect("write a.rs");
    std::fs::write(temp.path().join("kept.rs"), "fn kept() {}\n").expect("write kept.rs");
    let backend = crate::workspace::ManifestWorkspaceBackend::new(temp.path());
    backend.defer_initial_catalog_reconcile();
    let catalog = backend.chunk_catalog();
    wait_for_manifest(&backend).await;
    assert_eq!(catalog.snapshot().expect("snapshot").source_revision(), 0);
    tokio::time::sleep(std::time::Duration::from_millis(400)).await;
    assert_eq!(
        catalog.snapshot().expect("snapshot").source_revision(),
        0,
        "catalog reconcile ran while the gate was held"
    );
    backend.release_deferred_catalog_reconcile();
    wait_for_indexed(&catalog).await;
}

#[tokio::test]
async fn released_catalog_publishes_without_an_explicit_release() {
    let temp = tempfile::tempdir().expect("tempdir");
    std::fs::write(temp.path().join("a.rs"), "fn a() {}\n").expect("write a.rs");
    let backend = crate::workspace::ManifestWorkspaceBackend::new(temp.path());
    let catalog = backend.chunk_catalog();
    wait_for_indexed(&catalog).await;
}

#[tokio::test]
async fn tool_io_holds_the_next_read_batch_without_changing_admission() {
    let docs = owned(&[("a.rs", "fn a() {}\n"), ("b.rs", "fn b() {}\n")]);
    let (idle, _idle_files, idle_snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        Some(1),
    );
    let idle_report = idle
        .reconcile_snapshot(&idle_snapshot)
        .await
        .expect("idle reconcile");
    let expected = paths_of(&idle);

    let gate = ToolIoGate::new();
    let guard = gate.enter();
    let (held, files, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        ChunkCatalogLimits::default(),
        &docs,
        Some(1),
    );
    let held = held.with_tool_io(gate);
    let held = Arc::new(held);
    let task_held = Arc::clone(&held);
    let task = tokio::spawn(async move { task_held.reconcile_snapshot(&snapshot).await });
    tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    assert!(
        files.take_reads().is_empty(),
        "catalog read a file while tool IO was held"
    );
    drop(guard);
    let report = tokio::time::timeout(std::time::Duration::from_secs(2), task)
        .await
        .expect("tool io release timed out")
        .expect("reconcile task")
        .expect("held reconcile");
    assert_eq!(paths_of(&held), expected);
    assert_eq!(report.read_paths, idle_report.read_paths);
}

#[tokio::test]
async fn file_count_exhaustion_does_not_wait_for_tool_io() {
    let seeded = owned(&[("a.rs", "fn a() {}\n")]);
    let limits = ChunkCatalogLimits {
        max_files: 1,
        ..ChunkCatalogLimits::default()
    };
    let gate = ToolIoGate::new();
    let (reconciler, files, snapshot) =
        open_reconciler(WorkspaceLexicalEngine::Portable, limits, &seeded, None);
    let reconciler = reconciler.with_tool_io(gate.clone());
    reconciler
        .reconcile_snapshot(&snapshot)
        .await
        .expect("seed reconcile");
    files.take_reads();

    let _guard = gate.enter();
    let both = owned(&[("a.rs", "fn a() {}\n"), ("z.rs", "fn z() {}\n")]);
    let next = manifest_snapshot(2, &both);
    let report = tokio::time::timeout(
        std::time::Duration::from_secs(1),
        reconciler.reconcile_snapshot(&next),
    )
    .await
    .expect("file-count rejection waited on tool IO")
    .expect("file-count reconcile");
    assert!(
        !files.take_reads().iter().any(|path| path == "z.rs"),
        "exhausted file count read a file while tool IO was held"
    );
    assert_eq!(budget_failure(&report, "z.rs"), "file count");
    assert_eq!(paths_of(&reconciler), vec!["a.rs".to_owned()]);
}

#[tokio::test]
async fn lower_bound_miss_does_not_wait_for_tool_io() {
    let docs = owned(&[("wide.rs", "fn wide() {}\n")]);
    let gate = ToolIoGate::new();
    let _guard = gate.enter();
    let (reconciler, files, snapshot) = open_reconciler(
        WorkspaceLexicalEngine::Portable,
        index_limit(1),
        &docs,
        None,
    );
    let reconciler = reconciler.with_tool_io(gate);
    let report = tokio::time::timeout(
        std::time::Duration::from_secs(1),
        reconciler.reconcile_snapshot(&snapshot),
    )
    .await
    .expect("lower-bound rejection waited on tool IO")
    .expect("lower-bound reconcile");
    assert!(files.take_reads().is_empty());
    assert_eq!(budget_failure(&report, "wide.rs"), "index byte estimate");
}

#[tokio::test]
async fn deferred_manifest_admits_the_same_files_after_release() {
    let temp = tempfile::tempdir().expect("tempdir");
    std::fs::write(temp.path().join("a.rs"), "fn a() {}\n").expect("write a.rs");
    std::fs::write(temp.path().join("kept.rs"), "fn kept() {}\n").expect("write kept.rs");

    let eager = crate::workspace::ManifestWorkspaceBackend::new(temp.path());
    let eager_catalog = eager.chunk_catalog();
    wait_for_indexed(&eager_catalog).await;
    let mut eager_paths = eager_catalog.snapshot().expect("eager snapshot").paths();
    eager_paths.sort();

    let deferred = crate::workspace::ManifestWorkspaceBackend::new_deferred(temp.path());
    deferred.defer_initial_manifest_scan();
    deferred.defer_initial_catalog_reconcile();
    let catalog = deferred.chunk_catalog();
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    assert_eq!(deferred.manifest().snapshot().version, 0);
    assert_eq!(
        catalog.snapshot().expect("held snapshot").source_revision(),
        0,
        "catalog read while the manifest and catalog holds were armed"
    );

    deferred.activate_deferred_manifest_scan();
    deferred.release_deferred_catalog_reconcile();
    wait_for_indexed(&catalog).await;
    let mut paths = catalog.snapshot().expect("released snapshot").paths();
    paths.sort();
    assert_eq!(paths, eager_paths);
}

#[tokio::test]
async fn dropping_a_deferred_backend_activates_the_manifest_and_releases_the_catalog() {
    let temp = tempfile::tempdir().expect("tempdir");
    std::fs::write(temp.path().join("a.rs"), "fn a() {}\n").expect("write a.rs");
    let backend = crate::workspace::ManifestWorkspaceBackend::new_deferred(temp.path());
    backend.defer_initial_manifest_scan();
    backend.defer_initial_catalog_reconcile();
    let manifest = backend.manifest();
    let catalog = backend.chunk_catalog();
    assert!(!manifest.is_active());
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert_eq!(catalog.snapshot().expect("snapshot").source_revision(), 0);
    drop(backend);
    assert!(
        manifest.is_active(),
        "dropping the manifest hold must activate the scan"
    );
}

fn budget_failure(report: &super::CatalogReconcileReport, path: &str) -> &'static str {
    let failure = report
        .failures
        .iter()
        .find(|failure| failure.path == path)
        .unwrap_or_else(|| panic!("{path} was not rejected: {:?}", report.failures));
    match failure.kind {
        CatalogReconcileFailureKind::BudgetExceeded(resource) => resource,
        _ => panic!("{path} rejection was {:?}, not a budget miss", failure.kind),
    }
}

fn paths_of(reconciler: &WorkspaceCatalogReconciler) -> Vec<String> {
    reconciler.catalog_snapshot().expect("snapshot").paths()
}

async fn measure(
    engine: WorkspaceLexicalEngine,
    docs: &[(String, String)],
) -> BTreeMap<String, usize> {
    let (reconciler, _files, snapshot) =
        open_reconciler(engine, ChunkCatalogLimits::default(), docs, None);
    let report = reconciler
        .reconcile_snapshot(&snapshot)
        .await
        .expect("measurement reconcile");
    assert!(
        report.failures.is_empty(),
        "measurement must admit every sample: {:?}",
        report.failures
    );
    let published = reconciler.catalog_snapshot().expect("snapshot");
    estimates(&published)
}

fn estimates(snapshot: &ChunkCatalogSnapshot) -> BTreeMap<String, usize> {
    snapshot
        .state
        .files
        .iter()
        .map(|(path, file)| (path.clone(), file.estimated_index_bytes))
        .collect()
}

fn index_limit(max_index_bytes: usize) -> ChunkCatalogLimits {
    ChunkCatalogLimits {
        max_index_bytes,
        ..ChunkCatalogLimits::default()
    }
}

fn open_reconciler(
    engine: WorkspaceLexicalEngine,
    limits: ChunkCatalogLimits,
    docs: &[(String, String)],
    read_concurrency: Option<usize>,
) -> (
    WorkspaceCatalogReconciler,
    Arc<MemoryFiles>,
    LocalWorkspaceManifestSnapshot,
) {
    let catalog = WorkspaceChunkCatalog::new_with_engine(ChunkingConfig::default(), limits, engine)
        .expect("catalog");
    let files = Arc::new(MemoryFiles::from_docs(docs));
    let mut reconciler = WorkspaceCatalogReconciler::new(
        catalog,
        WorkspaceEligibilityPolicy::default(),
        files.clone() as Arc<dyn WorkspaceFileSystem>,
    );
    if let Some(read_concurrency) = read_concurrency {
        reconciler = reconciler.with_read_concurrency(read_concurrency);
    }
    let snapshot = manifest_snapshot(1, docs);
    (reconciler, files, snapshot)
}

fn owned(docs: &[(&str, &str)]) -> Vec<(String, String)> {
    docs.iter()
        .map(|(path, content)| ((*path).to_owned(), (*content).to_owned()))
        .collect()
}

fn manifest_snapshot(version: u64, docs: &[(String, String)]) -> LocalWorkspaceManifestSnapshot {
    LocalWorkspaceManifestSnapshot {
        version,
        root: std::path::PathBuf::from("fixture"),
        files: docs
            .iter()
            .map(|(path, content)| manifest_file(path, content))
            .collect(),
        scanned_at_ms: version,
    }
}

fn manifest_file(path: &str, content: &str) -> LocalWorkspaceFile {
    LocalWorkspaceFile {
        path: path.to_owned(),
        size: content.len() as u64,
        modified_ms: Some(1),
        language: Some("rust".to_owned()),
        status: LocalWorkspaceFileStatus::Untracked,
        binary: false,
        generated: false,
    }
}

async fn wait_for_manifest(backend: &crate::workspace::ManifestWorkspaceBackend) {
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
    while backend.manifest().snapshot().version == 0 {
        if tokio::time::Instant::now() >= deadline {
            panic!("manifest scan did not publish");
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
}

async fn wait_for_indexed(catalog: &WorkspaceChunkCatalog) {
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(8);
    loop {
        let snapshot = catalog.snapshot().expect("snapshot");
        if snapshot.file_count() >= 1 && snapshot.source_revision() > 0 {
            return;
        }
        if tokio::time::Instant::now() >= deadline {
            panic!(
                "catalog did not publish indexed files: revision {} files {}",
                snapshot.source_revision(),
                snapshot.file_count()
            );
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
}

#[derive(Default)]
struct MemoryFiles {
    files: Mutex<BTreeMap<String, String>>,
    reads: Mutex<Vec<String>>,
}

impl MemoryFiles {
    fn from_docs(docs: &[(String, String)]) -> Self {
        Self {
            files: Mutex::new(docs.iter().cloned().collect()),
            reads: Mutex::new(Vec::new()),
        }
    }

    fn take_reads(&self) -> Vec<String> {
        let mut reads = self.reads.lock().expect("reads");
        reads.sort();
        std::mem::take(&mut *reads)
    }
}

#[async_trait]
impl WorkspaceFileSystem for MemoryFiles {
    async fn read_text(&self, path: &WorkspacePath) -> WorkspaceResult<String> {
        self.reads
            .lock()
            .expect("reads")
            .push(path.as_str().to_owned());
        self.files
            .lock()
            .expect("files")
            .get(path.as_str())
            .cloned()
            .ok_or_else(|| WorkspaceError::NotFound {
                path: path.as_str().to_owned(),
            })
    }

    async fn write_text(
        &self,
        path: &WorkspacePath,
        content: &str,
    ) -> WorkspaceResult<WorkspaceWriteOutcome> {
        self.files
            .lock()
            .expect("files")
            .insert(path.as_str().to_owned(), content.to_owned());
        Ok(WorkspaceWriteOutcome {
            bytes: content.len(),
            lines: content.lines().count(),
        })
    }

    async fn list_dir(&self, _path: &WorkspacePath) -> WorkspaceResult<Vec<WorkspaceDirEntry>> {
        Ok(Vec::new())
    }
}
