#![cfg(test)]

use super::watcher::{normalize_file_changes, snapshot_file_changes};
use super::*;
use notify::{
    event::{ModifyKind, RenameMode},
    Event, EventKind,
};
use std::collections::HashSet;

#[cfg(unix)]
#[test]
fn workspace_wiki_source_discovery_refuses_an_unreadable_subtree() {
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    let denied = root.path().join("unreadable");
    write(
        &denied.join("evidence.md"),
        b"Must not silently disappear\n",
    );
    std::fs::set_permissions(&denied, std::fs::Permissions::from_mode(0o0)).unwrap();
    let enforced = std::fs::read_dir(&denied).is_err();
    let result = scan_workspace_source_files(
        root.path(),
        100,
        std::time::Instant::now() + Duration::from_secs(2),
        &Default::default(),
    );
    std::fs::set_permissions(&denied, std::fs::Permissions::from_mode(0o700)).unwrap();
    if enforced {
        assert!(
            result.is_err(),
            "an unreadable subtree must not look like an empty workspace"
        );
    }
}

#[test]
fn workspace_wiki_source_discovery_enforces_entry_deadline_and_cancellation_bounds() {
    use std::io::ErrorKind;
    use std::time::Instant;
    use tokio_util::sync::CancellationToken;

    let root = tempfile::tempdir().unwrap();
    write(&root.path().join("code.rs"), b"pub fn source() {}\n");
    write(&root.path().join("brief.docx"), b"PK source document");
    write(&root.path().join("ignored/file.md"), b"Build output");
    write(&root.path().join(".gitignore"), b"ignored/\n");
    write(&root.path().join(".git/HEAD"), b"ref: refs/heads/main\n");
    let cancellation = CancellationToken::new();
    let scan =
        |limit, deadline| scan_workspace_source_files(root.path(), limit, deadline, &cancellation);
    let files = scan(100, Instant::now() + Duration::from_secs(2)).unwrap();
    assert!(files.iter().any(|file| file.path == "code.rs"));
    assert!(files
        .iter()
        .any(|file| file.path == "brief.docx" && file.binary));
    assert!(!files.iter().any(|file| file.path.starts_with("ignored/")));
    assert_eq!(
        scan(1, Instant::now() + Duration::from_secs(2))
            .unwrap_err()
            .kind(),
        ErrorKind::InvalidData
    );
    assert_eq!(
        scan(100, Instant::now()).unwrap_err().kind(),
        ErrorKind::TimedOut
    );
    assert_eq!(
        scan(100_001, Instant::now() + Duration::from_secs(2))
            .unwrap_err()
            .kind(),
        ErrorKind::InvalidInput
    );
    assert_eq!(
        scan_workspace_source_files(
            Path::new("/"),
            100,
            Instant::now() + Duration::from_secs(2),
            &cancellation
        )
        .unwrap_err()
        .kind(),
        ErrorKind::InvalidInput
    );
    cancellation.cancel();
    assert_eq!(
        scan(100, Instant::now() + Duration::from_secs(2))
            .unwrap_err()
            .kind(),
        ErrorKind::Interrupted
    );
    #[cfg(unix)]
    {
        let outside = tempfile::tempdir().unwrap();
        write(&outside.path().join("private.unknown"), b"Outside source");
        std::os::unix::fs::symlink(
            outside.path().join("private.unknown"),
            root.path().join("linked.unknown"),
        )
        .unwrap();
        let files = scan_workspace_source_files(
            root.path(),
            100,
            Instant::now() + Duration::from_secs(2),
            &CancellationToken::new(),
        )
        .unwrap();
        assert!(!files.iter().any(|file| file.path == "linked.unknown"));
    }
}

#[test]
fn workspace_wiki_source_discovery_prunes_excluded_trees_before_its_budget() {
    let root = tempfile::tempdir().unwrap();
    write(&root.path().join("source.rs"), b"pub fn source() {}\n");
    write(
        &root.path().join("wiki-sources/reference.md"),
        b"Admitted reference\n",
    );
    let generated = root.path().join("wiki/workspace/history");
    let private = root.path().join("state/private");
    std::fs::create_dir_all(&generated).unwrap();
    std::fs::create_dir_all(&private).unwrap();
    for index in 0..5000 {
        std::fs::write(generated.join(format!("{index}.md")), b"Generated\n").unwrap();
        std::fs::write(private.join(format!("{index}.txt")), b"Private\n").unwrap();
    }
    let started = std::time::Instant::now();
    let files = scan_workspace_source_files_excluding(
        root.path(),
        10,
        std::time::Instant::now() + Duration::from_secs(2),
        &Default::default(),
        &[
            crate::workspace::WorkspacePath::from_normalized("wiki"),
            crate::workspace::WorkspacePath::from_normalized("state"),
        ],
    )
    .unwrap();
    eprintln!(
        "workspace-wiki large-tree: 10000 excluded files, {} admitted files, scan={}ms",
        files.len(),
        started.elapsed().as_millis()
    );
    assert_eq!(
        files
            .iter()
            .map(|file| file.path.as_str())
            .collect::<Vec<_>>(),
        ["source.rs", "wiki-sources/reference.md"]
    );
    assert!(scan_workspace_source_files(
        root.path(),
        10,
        std::time::Instant::now() + Duration::from_secs(2),
        &Default::default()
    )
    .is_err());
}

fn write(path: &Path, body: &[u8]) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).unwrap();
    }
    // Flush to durable storage so FS events fire under a busy test suite.
    use std::io::Write as _;
    let mut file = std::fs::File::create(path).unwrap();
    file.write_all(body).unwrap();
    file.sync_all().unwrap();
}

fn git_available() -> bool {
    let mut command = std::process::Command::new("git");
    crate::tools::process::output_std_child(&mut command)
        .map(|output| output.status.success())
        .unwrap_or(false)
}

fn run_git(root: &Path, args: &[&str]) {
    let mut command = std::process::Command::new("git");
    command.arg("-C").arg(root).args(args);
    let status = crate::tools::process::status_std_child(&mut command).unwrap();
    assert!(
        status.success(),
        "git command failed: git -C {root:?} {args:?}"
    );
}

fn test_file(path: &str) -> LocalWorkspaceFile {
    LocalWorkspaceFile {
        path: path.to_string(),
        size: 0,
        modified_ms: None,
        language: None,
        status: LocalWorkspaceFileStatus::Unknown,
        binary: false,
        generated: false,
    }
}

#[test]
fn startup_reconciliation_reports_same_size_changes_creations_and_deletions() {
    let before = LocalWorkspaceManifestSnapshot {
        version: 1,
        root: PathBuf::from("/workspace"),
        files: vec![
            test_file("same.rs"),
            test_file("deleted.rs"),
            test_file("stable.rs"),
        ],
        scanned_at_ms: 1,
    };
    let mut changed = test_file("same.rs");
    changed.modified_ms = Some(2);
    let next = LocalWorkspaceManifestSnapshot {
        version: 2,
        files: vec![changed, test_file("created.rs"), test_file("stable.rs")],
        ..before.clone()
    };
    let changes = snapshot_file_changes(&before, &next);
    assert_eq!(changes.len(), 3);
    for (path, kind) in [
        ("same.rs", WorkspaceFileChangeKind::Changed),
        ("created.rs", WorkspaceFileChangeKind::Created),
        ("deleted.rs", WorkspaceFileChangeKind::Deleted),
    ] {
        assert!(changes
            .iter()
            .any(|change| change.path.as_str() == path && change.kind == kind));
    }
    assert!(snapshot_file_changes(&next, &next).is_empty());
}

#[test]
fn manifest_classifies_non_text_assets_before_workspace_retrieval() {
    let workspace = tempfile::tempdir().unwrap();
    write(&workspace.path().join("src/lib.rs"), b"pub fn text() {}\n");
    write(
        &workspace.path().join("architecture.pdf"),
        b"%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\n",
    );
    write(
        &workspace.path().join("recording.mp3"),
        &[b'I', b'D', b'3', 0xff, 0xfb, 0x90, 0x64],
    );
    write(
        &workspace.path().join("opaque.asset"),
        &[0x89, b'A', b'S', b'S', b'E', b'T'],
    );
    write(
        &workspace.path().join("payload.bin"),
        b"ASCII_BYTES_STILL_BELONG_TO_A_NON_TEXT_CONTAINER",
    );

    let files = scan_workspace_files(workspace.path());
    let by_path = files
        .iter()
        .map(|file| (file.path.as_str(), file))
        .collect::<HashMap<_, _>>();

    assert!(!by_path["src/lib.rs"].binary);
    for path in [
        "architecture.pdf",
        "recording.mp3",
        "opaque.asset",
        "payload.bin",
    ] {
        assert!(by_path[path].binary, "{path} must not enter text retrieval");
    }
}

#[test]
fn manifest_index_reduces_glob_candidates() {
    let files = vec![
        test_file("src/main.rs"),
        test_file("crates/demo/src/lib.rs"),
        test_file("README.md"),
        test_file("docs/README.md"),
    ];
    let index = ManifestIndex::build(&files);

    let exact = candidate_indices_for_glob(&index, &WorkspacePath::root(), "src/main.rs")
        .iter()
        .collect::<Vec<_>>();
    assert_eq!(exact, vec![0]);

    let basename = candidate_indices_for_glob(&index, &WorkspacePath::root(), "**/README.md")
        .iter()
        .collect::<Vec<_>>();
    assert_eq!(basename, vec![2, 3]);

    let extension = candidate_indices_for_glob(&index, &WorkspacePath::root(), "**/*.rs")
        .iter()
        .collect::<Vec<_>>();
    assert_eq!(extension, vec![0, 1]);
}

#[test]
fn recent_files_are_bounded_and_ranked_by_heat() {
    let mut recent = RecentFiles::default();
    for index in 0..(RECENT_FILE_LIMIT + 5) {
        recent.touch(format!("src/file_{index:03}.rs"), index as u64);
    }
    recent.touch("src/file_000.rs".to_string(), 10_000);
    recent.touch("src/file_000.rs".to_string(), 10_001);

    let entries = recent.entries(None, usize::MAX, 10_001);

    assert_eq!(entries.len(), RECENT_FILE_LIMIT);
    assert_eq!(entries[0].path, "src/file_000.rs");
    assert_eq!(entries[0].touch_count, 2);
}

fn grep_candidate_order(paths: &[&str], recent: &[(&str, usize)], dirty: &[&str]) -> Vec<usize> {
    let files = paths.iter().copied().map(test_file).collect::<Vec<_>>();
    let index = ManifestIndex::build(&files);
    let candidates = CandidateIndices::Indexed(&index.all);
    let recent_ranks = recent
        .iter()
        .map(|(path, rank)| ((*path).to_string(), *rank))
        .collect();
    let dirty = dirty.iter().map(|path| (*path).to_string()).collect();
    order_grep_candidates(&candidates, &index, &recent_ranks, &dirty)
}

#[test]
fn recent_files_stay_ahead_of_uncommitted_files() {
    assert_eq!(
        grep_candidate_order(&["a.rs", "b.rs", "c.rs"], &[("a.rs", 0)], &["c.rs"]),
        vec![0, 2, 1]
    );
    assert_eq!(
        grep_candidate_order(&["a.rs", "b.rs", "c.rs"], &[("a.rs", 0)], &["a.rs", "c.rs"]),
        vec![0, 2, 1]
    );
}

#[test]
fn recent_window_empty_puts_uncommitted_files_first() {
    assert_eq!(
        grep_candidate_order(&["a.rs", "b.rs", "c.rs"], &[], &["c.rs", "b.rs"]),
        vec![1, 2, 0]
    );
}

#[test]
fn recent_order_is_unchanged_without_uncommitted_files() {
    assert_eq!(
        grep_candidate_order(&["a.rs", "b.rs", "c.rs"], &[("a.rs", 0)], &[]),
        vec![0, 1, 2]
    );
}

#[test]
fn recent_order_stays_when_git_status_fails() {
    let temp = tempfile::tempdir().unwrap();
    assert!(crate::git::dirty_paths(temp.path()).is_err());
    assert_eq!(
        grep_candidate_order(&["a.rs", "b.rs", "c.rs"], &[("a.rs", 0)], &[]),
        vec![0, 1, 2]
    );
}

fn dirty_order_changes(paths: &[&str], recent: &[&str], allowed: Option<&[&str]>) -> bool {
    let files = paths.iter().copied().map(test_file).collect::<Vec<_>>();
    let index = ManifestIndex::build(&files);
    let candidates = CandidateIndices::Indexed(&index.all);
    let recent_ranks = recent
        .iter()
        .enumerate()
        .map(|(rank, path)| ((*path).to_string(), rank))
        .collect();
    let allowed: Option<std::collections::BTreeSet<String>> =
        allowed.map(|paths| paths.iter().map(|path| (*path).to_string()).collect());
    dirty_order_can_change(&candidates, &files, &recent_ranks, allowed.as_ref())
}

#[test]
fn dirty_order_is_skipped_when_every_candidate_is_recent() {
    assert!(!dirty_order_changes(
        &["a.rs", "b.rs"],
        &["a.rs", "b.rs"],
        None
    ));
}

#[test]
fn dirty_order_runs_when_a_candidate_is_outside_the_recent_window() {
    assert!(dirty_order_changes(&["a.rs", "b.rs"], &["a.rs"], None));
}

#[test]
fn dirty_order_is_skipped_when_the_cold_candidate_is_filtered_out() {
    assert!(!dirty_order_changes(
        &["a.rs", "b.rs"],
        &["a.rs"],
        Some(&["a.rs"])
    ));
}

#[tokio::test]
async fn manifest_search_matches_glob_and_grep() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(
        &temp.path().join("src/main.rs"),
        b"fn main() {\n    println!(\"hello\");\n}\n",
    );
    write(&temp.path().join("README.md"), b"hello from docs\n");

    let backend = ManifestWorkspaceBackend::new(temp.path());
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let glob = backend
        .glob(WorkspaceGlobRequest {
            base: backend.normalize("src").unwrap(),
            pattern: "*.rs".to_string(),
        })
        .await
        .unwrap();
    assert_eq!(glob.matches[0].as_str(), "src/main.rs");

    let grep = backend
        .grep(WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "hello".to_string(),
            glob: Some("*.rs".to_string()),
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 1024,
        })
        .await
        .unwrap();
    assert_eq!(grep.match_count, 1);
    assert_eq!(grep.file_count, 1);
    assert!(grep.output.contains("src/main.rs:2"));

    let metadata_only = backend
        .grep_with_sources(WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "hello".to_string(),
            glob: None,
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 0,
        })
        .await
        .unwrap();
    assert_eq!(metadata_only.result.match_count, 2);
    assert_eq!(metadata_only.result.file_count, 2);
    assert!(metadata_only.result.output.is_empty());
    assert!(!metadata_only.result.truncated);
    assert_eq!(
        metadata_only.matched_paths.unwrap(),
        vec![
            WorkspacePath::from_normalized("README.md"),
            WorkspacePath::from_normalized("src/main.rs")
        ]
    );
}

#[cfg(feature = "grep-trigram")]
#[tokio::test]
async fn manifest_grep_skips_auto_index_for_a_regex_that_cannot_prune() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("README.md"), b"needle\n");
    let backend = ManifestWorkspaceBackend::new(temp.path());
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let grep = backend
        .grep(WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "needle|other".to_string(),
            glob: None,
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 1024,
        })
        .await
        .unwrap();

    assert_eq!(grep.match_count, 1);
    assert!(backend.auto_grep_candidates.lock().unwrap().is_none());
}

#[tokio::test(flavor = "current_thread")]
async fn manifest_grep_candidate_selection_does_not_block_the_executor() {
    use std::future::{poll_fn, Future};
    use std::task::Poll;

    struct SlowCandidate;
    impl crate::workspace::GrepCandidateIndex for SlowCandidate {
        fn select_paths(
            &self,
            _pattern: &str,
            _case_insensitive: bool,
        ) -> crate::workspace::GrepCandidateSelection {
            std::thread::sleep(Duration::from_millis(50));
            crate::workspace::GrepCandidateSelection::Unconstrained
        }
    }

    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("README.md"), b"needle\n");
    let backend = ManifestWorkspaceBackend::new(temp.path());
    backend
        .configure_grep_candidate_index(Arc::new(SlowCandidate))
        .unwrap();
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let mut fut = std::pin::pin!(backend.grep(WorkspaceGrepRequest {
        base: WorkspacePath::root(),
        pattern: "needle".to_string(),
        glob: None,
        context_lines: 0,
        case_insensitive: false,
        max_output_size: 1024,
    }));
    let pending = poll_fn(|cx| match fut.as_mut().poll(cx) {
        Poll::Pending => Poll::Ready(true),
        Poll::Ready(_) => Poll::Ready(false),
    })
    .await;
    assert!(pending, "candidate selection blocked the executor");
    assert_eq!(fut.await.unwrap().match_count, 1);
}

#[tokio::test]
async fn deferred_manifest_keeps_fallback_search_ready_until_one_way_activation() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("src/main.rs"), b"fn main() {}\n");

    let backend = ManifestWorkspaceBackend::new_deferred(temp.path());
    let manifest = backend.manifest();
    let mut snapshots = manifest.subscribe();

    assert!(!manifest.is_active());
    assert_eq!(manifest.snapshot().version, 0);
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(manifest.snapshot().version, 0);
    assert!(snapshots.try_recv().is_err());

    // Manifest-backed search deliberately falls back to the local backend
    // while discovery is deferred, so latency-sensitive hosts remain usable.
    let glob = backend
        .glob(WorkspaceGlobRequest {
            base: WorkspacePath::root(),
            pattern: "**/*.rs".to_string(),
        })
        .await
        .unwrap();
    assert_eq!(glob.matches[0].as_str(), "src/main.rs");
    assert_eq!(manifest.snapshot().version, 0);

    assert!(manifest.activate());
    assert!(manifest.is_active());
    assert!(!manifest.activate());
    let ready = tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        snapshots.recv(),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(ready.version > 0);
    assert!(ready.files.iter().any(|file| file.path == "src/main.rs"));
}

#[tokio::test]
async fn deferred_scan_falls_back_then_matches_an_eager_scan() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("visible.rs"), b"fn visible_marker() {}\n");
    if git_available() {
        run_git(temp.path(), &["init"]);
        run_git(temp.path(), &["config", "core.autocrlf", "false"]);
        write(&temp.path().join(".gitignore"), b"hidden.rs\n");
        write(&temp.path().join("hidden.rs"), b"fn hidden_marker() {}\n");
        run_git(temp.path(), &["add", "-f", "hidden.rs", ".gitignore"]);
        run_git(
            temp.path(),
            &[
                "-c",
                "user.email=aster@example.com",
                "-c",
                "user.name=aster",
                "commit",
                "-m",
                "track a gitignored file",
            ],
        );
    }

    let deferred = ManifestWorkspaceBackend::new_deferred(temp.path());
    deferred.defer_initial_manifest_scan();
    assert!(!deferred.manifest().is_active());
    assert_eq!(deferred.manifest().snapshot().version, 0);
    let started = std::time::Instant::now();
    let glob = deferred
        .glob(WorkspaceGlobRequest {
            base: WorkspacePath::root(),
            pattern: "**/*.rs".to_string(),
        })
        .await
        .unwrap();
    let grep = deferred
        .grep(WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "visible_marker".to_string(),
            glob: Some("**/*.rs".to_string()),
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 1024,
        })
        .await
        .unwrap();
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "inactive manifest search waited on the git timeout"
    );
    assert!(glob
        .matches
        .iter()
        .any(|path| path.as_str() == "visible.rs"));
    assert_eq!(grep.match_count, 1);
    assert_eq!(deferred.manifest().snapshot().version, 0);

    deferred.activate_deferred_manifest_scan();
    let eager = ManifestWorkspaceBackend::new(temp.path());
    let deferred_paths = published_paths(&deferred).await;
    let eager_paths = published_paths(&eager).await;
    assert_eq!(deferred_paths, eager_paths);
    assert!(deferred_paths.contains("visible.rs"));
    if git_available() {
        assert!(
            deferred_paths.contains("hidden.rs"),
            "git-added path missing from deferred scan: {deferred_paths:?}"
        );
    }
}

#[tokio::test]
async fn dropping_the_manifest_hold_activates_the_scan() {
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("src/main.rs"), b"fn main() {}\n");
    let backend = ManifestWorkspaceBackend::new_deferred(temp.path());
    backend.defer_initial_manifest_scan();
    let manifest = backend.manifest();
    assert!(!manifest.is_active());
    drop(backend);
    assert!(manifest.is_active());
}

async fn published_paths(backend: &ManifestWorkspaceBackend) -> HashSet<String> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
    loop {
        let snapshot = backend.manifest().snapshot();
        if snapshot.version > 0 {
            return snapshot.files.into_iter().map(|file| file.path).collect();
        }
        if tokio::time::Instant::now() >= deadline {
            panic!("manifest scan did not publish");
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

#[cfg(feature = "aster-vec-fts")]
#[tokio::test]
async fn automatic_persistent_retrieval_uses_portable_cold_admission() {
    let temp = tempfile::tempdir().unwrap();
    write(
        &temp.path().join("src/main.rs"),
        b"fn main() {\n    acceptance();\n}\n",
    );

    let backend = ManifestWorkspaceBackend::new_deferred(temp.path());
    backend
        .configure_persistent_index(temp.path().join(".aster/index"))
        .unwrap();
    let catalog = backend.chunk_catalog();
    assert_eq!(catalog.lexical_engine(), WorkspaceLexicalEngine::AsterVec);
    assert!(backend.persistent_index().is_some());

    backend.manifest().activate();
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if catalog.snapshot().unwrap().file_count() == 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn eager_manifest_is_active_at_construction() {
    let temp = tempfile::tempdir().unwrap();
    let manifest = LocalWorkspaceManifest::start(temp.path());

    assert!(manifest.is_active());
    assert!(!manifest.activate());
}

#[tokio::test]
async fn manifest_grep_reports_a_file_it_skipped_for_size() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    let mut big = vec![b'a'; 16 * 1024 * 1024];
    big.extend_from_slice(b"\nNEEDLE\n");
    write(&temp.path().join("logs/big.log"), &big);
    write(&temp.path().join("README.md"), b"hello\n");

    let backend = ManifestWorkspaceBackend::new(temp.path());
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let outcome = backend
        .grep_with_sources(WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "NEEDLE".to_string(),
            glob: None,
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 1024,
        })
        .await
        .unwrap();
    assert_eq!(outcome.result.match_count, 0);
    assert_eq!(
        outcome.skipped_oversize,
        vec![WorkspacePath::from_normalized("logs/big.log")]
    );
}

#[tokio::test]
async fn manifest_credential_boundary_filters_sensitive_grep_candidates() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(
        &temp.path().join("src/lib.rs"),
        b"pub const BOUNDARY_TOKEN_NAME: &str = \"external\";\n",
    );
    write(
        &temp.path().join("apps/api/.env.local"),
        b"BOUNDARY_TOKEN_NAME=secret\n",
    );

    let backend = ManifestWorkspaceBackend::new_with_access_policy(
        temp.path(),
        LocalWorkspaceAccessPolicy::CredentialBoundary,
    );
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let grep = backend
        .grep(WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "BOUNDARY_TOKEN_NAME".to_string(),
            glob: None,
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 1024,
        })
        .await
        .unwrap();

    assert_eq!(grep.match_count, 1);
    assert_eq!(grep.file_count, 1);
    assert!(grep.output.contains("src/lib.rs"));
    assert!(!grep.output.contains("secret"));
    assert!(!grep.output.contains(".env"));
}

#[cfg(any(unix, windows))]
#[tokio::test]
async fn source_egress_catalog_does_not_change_ordinary_workspace_reads() {
    let temp = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(temp.path().join("src")).unwrap();
    write(&temp.path().join(".env"), b"TOKEN=tool-governed\n");
    std::fs::hard_link(
        temp.path().join(".env"),
        temp.path().join("src/apparently-safe.rs"),
    )
    .unwrap();
    write(&temp.path().join("src/safe.rs"), b"pub fn safe() {}\n");

    let backend = ManifestWorkspaceBackend::new(temp.path());
    let secret = backend.normalize(".env").unwrap();

    assert_eq!(
        backend.read_text(&secret).await.unwrap(),
        "TOKEN=tool-governed\n"
    );
    assert_eq!(
        backend
            .read_text(&backend.normalize("src/apparently-safe.rs").unwrap())
            .await
            .unwrap(),
        "TOKEN=tool-governed\n"
    );

    let catalog = backend.chunk_catalog();
    let snapshot = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let snapshot = catalog.snapshot().unwrap();
            if snapshot.source_revision() > 0 && snapshot.failed_file_count() == 1 {
                break snapshot;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(snapshot.paths(), vec!["src/safe.rs".to_owned()]);
}

#[tokio::test]
async fn host_can_configure_the_manifest_catalog_exactly_once_before_services_attach() {
    let temp = tempfile::tempdir().unwrap();
    let backend = ManifestWorkspaceBackend::new(temp.path());
    let strategy = WorkspaceChunkingStrategy::FixedWindow(
        crate::FixedWindowChunkingOptions::new(512, 64).unwrap(),
    );

    let catalog = backend
        .configure_chunk_catalog(
            strategy.clone(),
            ChunkingConfig::default(),
            ChunkCatalogLimits::default(),
        )
        .unwrap();

    assert!(Arc::ptr_eq(&catalog, &backend.chunk_catalog()));
    let debug = format!("{catalog:?}");
    assert!(debug.contains("FixedWindow"), "{debug}");
    assert!(debug.contains("target_bytes: 512"), "{debug}");
    assert!(backend
        .configure_chunk_catalog(
            strategy,
            ChunkingConfig::default(),
            ChunkCatalogLimits::default(),
        )
        .is_err());
}

#[tokio::test]
async fn configuring_chunk_catalog_does_not_open_durable_aster_vec() {
    let temp = tempfile::tempdir().unwrap();
    let backend = ManifestWorkspaceBackend::new(temp.path());
    backend
        .configure_chunk_catalog(
            WorkspaceChunkingStrategy::Lines,
            ChunkingConfig::default(),
            ChunkCatalogLimits::default(),
        )
        .unwrap();
    let _ = backend.chunk_catalog();
    assert!(
        backend.persistent_index().is_none(),
        "catalog enable must not attach durable FTS"
    );
    assert!(
        !temp.path().join(".aster").join("index").exists(),
        "catalog enable must not create the durable index directory"
    );
}

#[tokio::test]
async fn manifest_backend_read_write_touch_recent_files() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("src/main.rs"), b"fn main() {}\n");

    let backend = ManifestWorkspaceBackend::new(temp.path());
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let path = backend.normalize("src/main.rs").unwrap();
    backend.read_text(&path).await.unwrap();
    assert_eq!(
        backend.manifest().recent_file_paths(4),
        vec!["src/main.rs".to_string()]
    );

    backend
        .write_text(&path, "fn main() { println!(\"hi\"); }\n")
        .await
        .unwrap();
    let entries = backend.manifest().recent_file_entries(4);
    assert_eq!(entries[0].path, "src/main.rs");
    assert_eq!(entries[0].touch_count, 2);
}

#[tokio::test]
async fn manifest_glob_prioritizes_recent_matching_files() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("src/a.rs"), b"pub fn a() {}\n");
    write(&temp.path().join("src/z.rs"), b"pub fn z() {}\n");

    let backend = ManifestWorkspaceBackend::new(temp.path());
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    backend.manifest().touch_file("src/z.rs");
    let glob = backend
        .glob(WorkspaceGlobRequest {
            base: WorkspacePath::root(),
            pattern: "**/*.rs".to_string(),
        })
        .await
        .unwrap();

    assert_eq!(glob.matches[0].as_str(), "src/z.rs");
    assert_eq!(glob.matches[1].as_str(), "src/a.rs");
}

#[tokio::test]
async fn manifest_grep_prioritizes_recent_matches_when_truncated() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(
        &temp.path().join("src/a.rs"),
        b"pub const HIT: &str = \"a\";\n",
    );
    write(
        &temp.path().join("src/z.rs"),
        b"pub const HIT: &str = \"z\";\n",
    );

    let backend = ManifestWorkspaceBackend::new(temp.path());
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    backend.manifest().touch_file("src/z.rs");
    let grep = backend
        .grep(WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "HIT".to_string(),
            glob: Some("**/*.rs".to_string()),
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 1,
        })
        .await
        .unwrap();

    assert!(grep.truncated);
    assert!(grep.output.starts_with(">src/z.rs:"), "{}", grep.output);
}

#[tokio::test]
async fn manifest_grep_prioritizes_a_cold_dirty_file_when_truncated() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    if !git_available() {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    run_git(temp.path(), &["init"]);
    run_git(temp.path(), &["config", "core.autocrlf", "false"]);
    write(
        &temp.path().join("src/a.rs"),
        b"pub const HIT: &str = \"a\";\n",
    );
    write(
        &temp.path().join("src/z.rs"),
        b"pub const HIT: &str = \"z\";\n",
    );
    run_git(temp.path(), &["add", "src/a.rs", "src/z.rs"]);
    run_git(
        temp.path(),
        &[
            "-c",
            "user.email=aster@example.com",
            "-c",
            "user.name=aster",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-m",
            "add both",
        ],
    );
    write(
        &temp.path().join("src/z.rs"),
        b"pub const HIT: &str = \"dirty\";\n",
    );

    let backend = ManifestWorkspaceBackend::new(temp.path());
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let grep = backend
        .grep(WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "HIT".to_string(),
            glob: Some("**/*.rs".to_string()),
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 1,
        })
        .await
        .unwrap();

    assert!(grep.truncated);
    assert!(grep.output.starts_with(">src/z.rs:"), "{}", grep.output);
}

#[tokio::test]
async fn manifest_refreshes_after_file_event() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("README.md"), b"# hello\n");
    let manifest = LocalWorkspaceManifest::start(temp.path());
    let mut rx = manifest.subscribe();
    let initial = tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(initial.files.iter().any(|file| file.path == "README.md"));

    write(&temp.path().join("src/lib.rs"), b"pub fn lib() {}\n");
    let updated = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let snapshot = rx.recv().await.unwrap();
            if snapshot.files.iter().any(|file| file.path == "src/lib.rs") {
                break snapshot;
            }
        }
    })
    .await
    .unwrap();

    assert!(updated.version > initial.version);
}

#[test]
fn file_change_batch_normalizes_and_merges_duplicate_events() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let created = root.join("src/new.rs");
    let changed = root.join("src/lib.rs");
    let ephemeral = root.join("src/ephemeral.rs");
    let events = vec![
        Event::new(EventKind::Create(notify::event::CreateKind::File)).add_path(created.clone()),
        Event::new(EventKind::Modify(ModifyKind::Any)).add_path(created.clone()),
        Event::new(EventKind::Modify(ModifyKind::Any)).add_path(changed.clone()),
        Event::new(EventKind::Modify(ModifyKind::Any)).add_path(changed),
        Event::new(EventKind::Create(notify::event::CreateKind::File)).add_path(ephemeral.clone()),
        Event::new(EventKind::Remove(notify::event::RemoveKind::File)).add_path(ephemeral),
    ];

    let changes = normalize_file_changes(&root, &events, &HashSet::new());

    assert_eq!(
        changes,
        vec![
            WorkspaceFileChange {
                path: WorkspacePath::from_normalized("src/new.rs"),
                kind: WorkspaceFileChangeKind::Created,
            },
            WorkspaceFileChange {
                path: WorkspacePath::from_normalized("src/lib.rs"),
                kind: WorkspaceFileChangeKind::Changed,
            },
        ]
    );
}

#[test]
fn file_change_batch_treats_create_for_known_file_as_change() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let existing = root.join("src/lib.rs");
    let events =
        vec![Event::new(EventKind::Create(notify::event::CreateKind::File)).add_path(existing)];
    let known_paths = HashSet::from(["src/lib.rs".to_string()]);

    assert_eq!(
        normalize_file_changes(&root, &events, &known_paths),
        vec![WorkspaceFileChange {
            path: WorkspacePath::from_normalized("src/lib.rs"),
            kind: WorkspaceFileChangeKind::Changed,
        }]
    );
}

#[test]
fn file_change_batch_reports_create_delete_and_rename_in_order() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let created = root.join("src/created.rs");
    let deleted = root.join("src/deleted.rs");
    let rename_from = root.join("src/old.rs");
    let rename_to = root.join("src/new.rs");
    let events = vec![
        Event::new(EventKind::Create(notify::event::CreateKind::File)).add_path(created),
        Event::new(EventKind::Remove(notify::event::RemoveKind::File)).add_path(deleted),
        Event::new(EventKind::Modify(ModifyKind::Name(RenameMode::Both)))
            .add_path(rename_from)
            .add_path(rename_to),
    ];

    let known_paths = HashSet::from(["src/new.rs".to_string()]);
    let changes = normalize_file_changes(&root, &events, &known_paths);

    assert_eq!(
        changes,
        vec![
            WorkspaceFileChange {
                path: WorkspacePath::from_normalized("src/created.rs"),
                kind: WorkspaceFileChangeKind::Created,
            },
            WorkspaceFileChange {
                path: WorkspacePath::from_normalized("src/deleted.rs"),
                kind: WorkspaceFileChangeKind::Deleted,
            },
            WorkspaceFileChange {
                path: WorkspacePath::from_normalized("src/old.rs"),
                kind: WorkspaceFileChangeKind::Deleted,
            },
            WorkspaceFileChange {
                path: WorkspacePath::from_normalized("src/new.rs"),
                kind: WorkspaceFileChangeKind::Created,
            },
        ]
    );
}

#[test]
fn file_change_batch_ignores_external_and_invalid_paths() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let outside = root.parent().unwrap().join("outside.rs");
    let invalid = root.join("../escape.rs");
    let ignored = root.join("node_modules/package/index.js");
    let control_plane = root.join(".aster/index/CURRENT");
    let events = vec![
        Event::new(EventKind::Modify(ModifyKind::Any)).add_path(outside),
        Event::new(EventKind::Modify(ModifyKind::Any)).add_path(invalid),
        Event::new(EventKind::Modify(ModifyKind::Any)).add_path(ignored),
        Event::new(EventKind::Modify(ModifyKind::Any)).add_path(control_plane),
        Event::new(EventKind::Modify(ModifyKind::Any)).add_path(root.clone()),
    ];

    assert!(normalize_file_changes(&root, &events, &HashSet::new()).is_empty());
}

#[tokio::test]
async fn manifest_change_subscription_reports_same_size_content_changes() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("src/lib.rs");
    write(&path, b"aaaa\n");
    let manifest = LocalWorkspaceManifest::start(temp.path());
    let mut snapshots = manifest.subscribe();
    let mut changes = manifest.subscribe_changes();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        snapshots.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let received = tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(30)),
        async {
            let contents = [b"bbbb\n".as_slice(), b"cccc\n".as_slice()];
            let mut attempt = 0;
            loop {
                assert!(attempt < 60, "no content change was observed");
                write(&path, contents[attempt % contents.len()]);
                attempt += 1;
                match tokio::time::timeout(Duration::from_millis(750), changes.recv()).await {
                    Ok(Ok(change)) if change.path.as_str() == "src/lib.rs" => break change,
                    Ok(Ok(_)) | Ok(Err(_)) | Err(_) => {}
                }
            }
        },
    )
    .await
    .unwrap_or_else(|error| {
        panic!(
            "source-change subscription failed: {error}; manifest={:?}; watcher_task_finished={}",
            manifest.snapshot(),
            manifest.task.is_finished()
        )
    });

    assert_eq!(received.kind, WorkspaceFileChangeKind::Changed);
}

#[tokio::test]
async fn manifest_search_falls_back_before_initial_scan() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(&temp.path().join("src/main.rs"), b"fn main() {}\n");
    let backend = ManifestWorkspaceBackend::new(temp.path());
    let glob = backend
        .glob(WorkspaceGlobRequest {
            base: backend.normalize("src").unwrap(),
            pattern: "*.rs".to_string(),
        })
        .await
        .unwrap();
    assert!(glob
        .matches
        .iter()
        .any(|path| path.as_str() == "src/main.rs"));
}

#[tokio::test(flavor = "current_thread")]
async fn manifest_grep_poll_yields_before_the_walk_finishes() {
    use std::future::{poll_fn, Future};
    use std::task::Poll;

    let temp = tempfile::tempdir().unwrap();
    std::fs::write(temp.path().join("big.txt"), vec![b'x'; 8 * 1024 * 1024]).unwrap();
    let backend = ManifestWorkspaceBackend::new(temp.path());
    let request = WorkspaceGrepRequest {
        base: WorkspacePath::root(),
        pattern: "needle-not-in-file".to_string(),
        glob: None,
        context_lines: 0,
        case_insensitive: false,
        max_output_size: 1024,
    };
    let mut fut = std::pin::pin!(backend.grep_with_sources(request));
    let pending = poll_fn(|cx| match fut.as_mut().poll(cx) {
        Poll::Pending => Poll::Ready(true),
        Poll::Ready(_) => Poll::Ready(false),
    })
    .await;
    assert!(
        pending,
        "manifest grep held the current-thread runtime for the whole walk"
    );
}

#[test]
fn manifest_grep_honors_the_time_limit() {
    let temp = tempfile::tempdir().unwrap();
    std::fs::write(temp.path().join("a.txt"), "needle\n").unwrap();
    let mut snapshot = LocalWorkspaceManifestSnapshot::empty(temp.path().to_path_buf());
    snapshot.files.push(test_file("a.txt"));
    let search_snapshot = ManifestSearchSnapshot {
        snapshot: Arc::new(snapshot.clone()),
        index: Arc::new(ManifestIndex::build(&snapshot.files)),
    };
    let outcome = grep_manifest_snapshot(
        Arc::new(LocalWorkspaceBackend::new(temp.path().to_path_buf())),
        search_snapshot,
        WorkspaceGrepRequest {
            base: WorkspacePath::root(),
            pattern: "needle".to_string(),
            glob: None,
            context_lines: 0,
            case_insensitive: false,
            max_output_size: 1024,
        },
        HashMap::new(),
        None,
        &AtomicBool::new(false),
        crate::workspace::local::GrepScanLimits {
            deadline: std::time::Instant::now(),
            file_limit: 10,
        },
    )
    .unwrap();

    assert!(outcome.result.truncated);
    assert_eq!(outcome.result.match_count, 0);
}

#[test]
fn scan_includes_files_inside_nested_git_workspaces() {
    if !git_available() {
        return;
    }

    let temp = tempfile::tempdir().unwrap();
    run_git(temp.path(), &["init"]);
    write(&temp.path().join("README.md"), b"# root\n");

    let nested = temp.path().join("vendor/child");
    std::fs::create_dir_all(&nested).unwrap();
    run_git(&nested, &["init"]);
    write(&nested.join("src/lib.rs"), b"pub fn child() {}\n");

    let files = scan_workspace_files(temp.path());
    assert!(files.iter().any(|file| file.path == "README.md"));
    assert!(files
        .iter()
        .any(|file| file.path == "vendor/child/src/lib.rs"));
}

#[tokio::test]
async fn navigation_snapshot_shares_original_generation_and_filters_deleted_recent_paths() {
    let root = tempfile::tempdir().unwrap();
    let manifest = LocalWorkspaceManifest::start_deferred(root.path());
    update_state(
        &manifest.state,
        vec![test_file("old/main.rs"), test_file("keep/lib.rs")],
    );
    manifest.touch_file("old/main.rs");
    manifest.touch_file("keep/lib.rs");
    let (before, recent) = manifest.navigation_snapshot(12).unwrap();
    let (same, _) = manifest.navigation_snapshot(12).unwrap();
    assert!(Arc::ptr_eq(&before, &same), "no full-tree snapshot clone");
    assert_eq!(recent.len(), 2);
    update_state(&manifest.state, vec![test_file("keep/lib.rs")]);
    let (after, recent) = manifest.navigation_snapshot(12).unwrap();
    assert!(after.version > before.version);
    assert_eq!(
        before.files.len(),
        2,
        "previous immutable generation remains valid"
    );
    assert_eq!(after.files.len(), 1);
    assert_eq!(recent.len(), 1);
    assert_eq!(recent[0].path, "keep/lib.rs");
    assert_eq!(manifest.recent_file_paths(12), vec!["keep/lib.rs"]);
    assert!(!manifest.is_active());
}

#[tokio::test]
async fn manifest_grep_single_file_base_matches_filename_and_path_include_globs() {
    let _permit = crate::test_support::resource_intensive_test_permit().await;
    let temp = tempfile::tempdir().unwrap();
    write(
        &temp.path().join("lexical/a.txt"),
        b"alpha needle\nbeta needle\n",
    );
    write(&temp.path().join("lexical/b.md"), b"needle in markdown\n");

    let backend = ManifestWorkspaceBackend::new(temp.path());
    let mut rx = backend.manifest().subscribe();
    tokio::time::timeout(
        crate::test_support::external_resource_start_timeout(Duration::from_secs(5)),
        rx.recv(),
    )
    .await
    .unwrap()
    .unwrap();

    let run = |base: &'static str, glob: Option<&'static str>| {
        let backend = &backend;
        async move {
            backend
                .grep(WorkspaceGrepRequest {
                    base: WorkspacePath::from_normalized(base),
                    pattern: "needle".to_string(),
                    glob: glob.map(str::to_string),
                    context_lines: 0,
                    case_insensitive: false,
                    max_output_size: 4096,
                })
                .await
                .unwrap()
        }
    };

    let by_ext = run("lexical/a.txt", Some("*.txt")).await;
    assert_eq!(by_ext.match_count, 2);
    assert_eq!(by_ext.file_count, 1);

    let by_name = run("lexical/a.txt", Some("a.txt")).await;
    assert_eq!(by_name.match_count, 2);
    assert_eq!(by_name.file_count, 1);

    let by_path = run("lexical/a.txt", Some("lexical/*.txt")).await;
    assert_eq!(by_path.match_count, 2);
    assert_eq!(by_path.file_count, 1);

    let mismatch = run("lexical/a.txt", Some("*.md")).await;
    assert_eq!(mismatch.match_count, 0);
    assert_eq!(mismatch.file_count, 0);

    let no_include = run("lexical/a.txt", None).await;
    assert_eq!(no_include.match_count, 2);
    assert_eq!(no_include.file_count, 1);

    let dir_scoped = run("lexical", Some("a.txt")).await;
    assert_eq!(dir_scoped.match_count, 2);
    assert_eq!(dir_scoped.file_count, 1);
}
