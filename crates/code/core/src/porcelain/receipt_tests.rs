#![cfg(test)]

use super::*;
#[cfg(unix)]
use std::fs::{self, File, FileTimes};
use std::io;

#[cfg(unix)]
fn fixture_git(root: &Path, arguments: &[&str]) -> Vec<u8> {
    let output = std::process::Command::new("git")
        .args(["-c", "commit.gpgsign=false"])
        .args(arguments)
        .current_dir(root)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git {arguments:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    output.stdout
}

#[cfg(unix)]
fn fixture_repository(root: &Path) {
    fixture_git(root, &["init"]);
    fixture_git(root, &["config", "user.email", "observer@example.invalid"]);
    fixture_git(root, &["config", "user.name", "Observer Test"]);
    fs::write(root.join("outside.txt"), "outside base\n").unwrap();
    fixture_git(root, &["add", "outside.txt"]);
    fixture_git(root, &["commit", "-m", "baseline"]);
}

#[tokio::test]
#[cfg(unix)]
async fn receipt_preimages_bind_known_nongit_and_dirty_git_bytes_without_rewrite_progress() {
    use aster_effect::ToolObservationCompleteness;
    for git_backed in [false, true] {
        let root = tempfile::tempdir().unwrap();
        if git_backed {
            fixture_repository(root.path());
        }
        let path = "outside.txt";
        fs::write(root.path().join(path), b"dirty before\n").unwrap();
        let watch = Watch::start(root.path()).await;
        fs::write(root.path().join(path), b"actual after\n").unwrap();
        let effects = watch.finish_effects_with_revision(root.path(), false).await;
        assert_eq!(effects.completeness, ToolObservationCompleteness::Complete);
        let changed = effects
            .changes
            .iter()
            .find(|change| change.path == path)
            .unwrap();
        assert_eq!(
            changed.before.as_ref().unwrap().content_digest,
            Some(format!("sha256:{:x}", Sha256::digest(b"dirty before\n")))
        );
        assert_eq!(
            changed.after.content_digest,
            Some(format!("sha256:{:x}", Sha256::digest(b"actual after\n")))
        );
        assert_ne!(changed.before.as_ref().unwrap(), &changed.after);

        let watch = Watch::start(root.path()).await;
        overwrite_preserving_mtime(&root.path().join(path), b"actual after\n");
        let unchanged = watch.finish_effects_with_revision(root.path(), false).await;
        assert_eq!(
            unchanged.completeness,
            ToolObservationCompleteness::Complete
        );
        for change in &unchanged.changes {
            assert_eq!(change.path, path);
            assert_eq!(
                change.before.as_ref(),
                Some(&change.after),
                "mtime/ctime-only rewrites do not establish byte or mode changes"
            );
        }
    }
}

#[tokio::test]
#[cfg(unix)]
async fn receipt_preimages_do_not_invent_the_first_clean_git_file_baseline() {
    let root = tempfile::tempdir().unwrap();
    fixture_repository(root.path());
    let watch = Watch::start(root.path()).await;
    assert!(watch.snapshot.stamps.is_empty());
    fs::write(root.path().join("outside.txt"), b"first dirty bytes\n").unwrap();
    let effects = watch.finish_effects_with_revision(root.path(), false).await;
    assert_eq!(
        effects.completeness,
        aster_effect::ToolObservationCompleteness::Complete
    );
    let changed = effects
        .changes
        .iter()
        .find(|change| change.path == "outside.txt")
        .unwrap();
    assert!(
        changed.before.is_none(),
        "HEAD/index is not the actual pre-image"
    );
    assert!(changed.after.content_digest.is_some());
}

#[tokio::test]
#[cfg(unix)]
async fn receipt_preimages_use_complete_nongit_absence_for_creation_and_known_bytes_for_deletion() {
    use aster_effect::{ToolFileKind, ToolObservationCompleteness};
    let root = tempfile::tempdir().unwrap();
    let watch = Watch::start(root.path()).await;
    fs::write(root.path().join("created.txt"), b"created bytes\n").unwrap();
    let effects = watch.finish_effects_with_revision(root.path(), false).await;
    assert_eq!(effects.completeness, ToolObservationCompleteness::Complete);
    let created = effects
        .changes
        .iter()
        .find(|change| change.path == "created.txt")
        .unwrap();
    assert_eq!(created.before.as_ref().unwrap().kind, ToolFileKind::Missing);
    assert_eq!(created.after.kind, ToolFileKind::File);

    let watch = Watch::start(root.path()).await;
    fs::remove_file(root.path().join("created.txt")).unwrap();
    let effects = watch.finish_effects_with_revision(root.path(), false).await;
    assert_eq!(effects.completeness, ToolObservationCompleteness::Complete);
    let deleted = effects
        .changes
        .iter()
        .find(|change| change.path == "created.txt")
        .unwrap();
    assert_eq!(deleted.before.as_ref().unwrap().kind, ToolFileKind::File);
    assert_eq!(deleted.after.kind, ToolFileKind::Missing);
}

#[tokio::test]
#[cfg(unix)]
async fn receipt_preimages_keep_uncaptured_existing_bytes_unknown_after_baseline_budget_failure() {
    let root = tempfile::tempdir().unwrap();
    File::create(root.path().join("oversized.bin"))
        .unwrap()
        .set_len(OBSERVATION_BYTE_CAP + 1)
        .unwrap();
    fs::write(root.path().join("state.txt"), b"before\n").unwrap();
    let watch = Watch::start(root.path()).await;
    let files = watch.files.as_ref().unwrap();
    assert!(!files.incomplete);
    assert!(files.content.is_none());
    fs::write(root.path().join("state.txt"), b"after\n").unwrap();
    let effects = watch.finish_effects_with_revision(root.path(), false).await;
    assert_eq!(
        effects.completeness,
        aster_effect::ToolObservationCompleteness::Complete
    );
    let changed = effects
        .changes
        .iter()
        .find(|change| change.path == "state.txt")
        .unwrap();
    assert!(
        changed.before.is_none(),
        "stat presence without byte identity is not Missing"
    );
    assert_eq!(
        changed.after.content_digest,
        Some(format!("sha256:{:x}", Sha256::digest(b"after\n")))
    );
}

#[tokio::test]
#[cfg(unix)]
async fn a_nested_git_workspace_observes_only_its_exact_relative_bytes() {
    use aster_effect::{ToolFileKind, ToolObservationCompleteness};
    let repository = tempfile::tempdir().unwrap();
    fixture_repository(repository.path());
    let workspace = repository.path().join("run spaced/workspace");
    fs::create_dir_all(&workspace).unwrap();
    let watch = Watch::start(&workspace).await;
    fs::write(repository.path().join("executions.counter"), "1\n").unwrap();
    fs::create_dir_all(repository.path().join("sessions")).unwrap();
    fs::write(repository.path().join("sessions/checkpoint"), "host state").unwrap();
    let expected = b"actual durable tool effect bytes\n";
    fs::write(workspace.join("effect.txt"), expected).unwrap();
    assert_eq!(fs::read(workspace.join("effect.txt")).unwrap(), expected);
    // Independent unscoped Git output reproduces the repo-relative bug.
    let raw = fixture_git(&workspace, &["status", "--porcelain", "-z", "-u"]);
    let raw = String::from_utf8(raw).unwrap();
    assert!(raw.contains("executions.counter"));
    assert!(raw.contains("sessions/checkpoint"));
    assert!(raw.contains("run spaced/workspace/effect.txt"));
    let observed = watch.finish_observed_with_revision(&workspace, false).await;
    assert!(!observed.incomplete);
    assert_eq!(observed.paths, vec!["effect.txt"]);
    let effects = observe_path_effects(&workspace, observed);
    assert_eq!(effects.completeness, ToolObservationCompleteness::Complete);
    assert!(effects.validate().is_ok());
    assert_eq!(effects.changes.len(), 1);
    assert_eq!(effects.changes[0].path, "effect.txt");
    assert_eq!(effects.changes[0].after.kind, ToolFileKind::File);
    // This independent known-byte oracle is the real-live fixture's digest.
    assert_eq!(
        effects.changes[0].after.content_digest.as_deref(),
        Some("sha256:fc9948b06be6945266030ae8f302a97504ae22b60e7be9af03952c2ff3097f76")
    );
    assert!(effects.changes[0].after.mode.is_some());
}

#[tokio::test]
#[cfg(unix)]
async fn an_ignored_nested_workspace_observes_its_actual_bytes_and_no_parent_paths() {
    use aster_effect::{ToolFileKind, ToolObservationCompleteness};
    for force_tracked in [false, true] {
        let repository = tempfile::tempdir().unwrap();
        fixture_repository(repository.path());
        fs::write(repository.path().join(".gitignore"), "scratch space/\n").unwrap();
        let workspace = repository.path().join("scratch space/workspace");
        fs::create_dir_all(&workspace).unwrap();
        fs::write(workspace.join("changed.txt"), b"before\n").unwrap();
        fs::write(workspace.join("deleted.txt"), b"deleted\n").unwrap();
        if force_tracked {
            fixture_git(
                repository.path(),
                &["add", "--force", "scratch space/workspace"],
            );
            fixture_git(
                repository.path(),
                &["commit", "-m", "tracked ignored contents"],
            );
        }
        let watch = Watch::start(&workspace).await;
        let run = RunWatch::start(&workspace).await;
        fs::write(
            repository.path().join("outside.txt"),
            b"foreign parent edit\n",
        )
        .unwrap();
        overwrite_preserving_mtime(&workspace.join("changed.txt"), b"after!\n");
        fs::write(workspace.join("created.txt"), b"created\n").unwrap();
        fs::remove_file(workspace.join("deleted.txt")).unwrap();

        let effects = watch.finish_effects_with_revision(&workspace, true).await;
        assert_eq!(effects.completeness, ToolObservationCompleteness::Complete);
        assert!(!effects.budget_exceeded);
        assert_eq!(
            effects
                .changes
                .iter()
                .map(|change| change.path.as_str())
                .collect::<Vec<_>>(),
            vec!["changed.txt", "created.txt", "deleted.txt"]
        );
        let changed = &effects.changes[0];
        assert_eq!(
            changed.before.as_ref().unwrap().content_digest,
            Some(format!("sha256:{:x}", Sha256::digest(b"before\n")))
        );
        assert_eq!(
            changed.after.content_digest,
            Some(format!("sha256:{:x}", Sha256::digest(b"after!\n")))
        );
        assert_eq!(
            effects.changes[1].before.as_ref().unwrap().kind,
            ToolFileKind::Missing
        );
        assert_eq!(effects.changes[1].after.kind, ToolFileKind::File);
        assert_eq!(
            effects.changes[2].before.as_ref().unwrap().kind,
            ToolFileKind::File
        );
        assert_eq!(effects.changes[2].after.kind, ToolFileKind::Missing);
        let run_changes = run.file_changes(&workspace);
        assert!(!run_changes.incomplete && !run_changes.budget_exceeded);
        assert_eq!(
            run_changes.paths,
            vec!["changed.txt", "created.txt", "deleted.txt"]
        );
        let git_changes = run.baseline_changes(&workspace).await;
        assert!(!git_changes.incomplete && !git_changes.budget_exceeded);
        assert!(
            git_changes.paths.is_empty(),
            "the complete file index must supply every path together"
        );
    }
}

#[tokio::test]
#[cfg(unix)]
async fn an_ignored_nested_workspace_child_retains_its_live_file_baseline() {
    for reserved in [false, true] {
        let repository = tempfile::tempdir().unwrap();
        fixture_repository(repository.path());
        fs::write(repository.path().join(".git/info/exclude"), "scratch/\n").unwrap();
        let workspace = repository.path().join("scratch/workspace");
        fs::create_dir_all(&workspace).unwrap();
        let id = format!("ignored-child-{}", uuid::Uuid::new_v4());
        if reserved {
            reserve_workspace_child(&id);
            begin_workspace_child(&id, &workspace).await;
        } else {
            install_workspace_child(&id, Watch::start(&workspace).await);
        }
        let marker = child_marker(&id).unwrap();
        assert!(marker.nongit);
        assert!(
            marker.porcelain.is_none() && marker.head.is_none(),
            "Git fields cannot stand in for a lost file index"
        );
        fs::write(workspace.join("child.txt"), b"owned child effect\n").unwrap();
        settle_workspace_child(&id, &workspace).await;
        assert_eq!(
            take_settled_workspace_child(&id).unwrap(),
            vec!["child.txt"]
        );
        assert!(!workspace_child_pending(&id));
    }
}

#[tokio::test]
#[cfg(unix)]
async fn an_ignored_nested_workspace_boundary_change_or_lost_baseline_stays_unknown() {
    for ignored in [false, true] {
        let repository = tempfile::tempdir().unwrap();
        fixture_repository(repository.path());
        let ignore = repository.path().join(".gitignore");
        fs::write(&ignore, if ignored { "scratch/\n" } else { "" }).unwrap();
        let workspace = repository.path().join("scratch/workspace");
        fs::create_dir_all(&workspace).unwrap();
        assert_eq!(workspace_ignored(&workspace).await, Some(ignored));
        assert_eq!(workspace_ignored(&workspace.join("absent")).await, None);
        let watch = Watch::start(&workspace).await;
        fs::write(&ignore, if ignored { "" } else { "scratch/\n" }).unwrap();
        fs::write(workspace.join("changed.txt"), b"current bytes\n").unwrap();
        let effects = watch.finish_effects_with_revision(&workspace, false).await;
        assert_eq!(
            effects.completeness,
            aster_effect::ToolObservationCompleteness::Incomplete
        );
        assert!(effects
            .changes
            .iter()
            .all(|change| !change.path.contains(".gitignore")));
        if !ignored {
            let recovered = baseline_delta(&workspace, Some(Vec::new()), None, Vec::new()).await;
            assert!(
                recovered.incomplete,
                "a Git-only old baseline cannot reconstruct ignored bytes"
            );
        }
    }
}

#[tokio::test]
#[cfg(unix)]
async fn harness_directory_components_do_not_hide_literal_unix_backslash_files() {
    use aster_effect::{ToolFileKind, ToolObservationCompleteness};
    // On Unix a backslash is a literal filename byte, not a separator, so these
    // are ordinary files — not the `.aster` / `.git` / `.kbox` harness trees.
    let names = [
        ".aster\\effect.txt",
        ".git\\effect.txt",
        ".kbox\\effect.txt",
    ];
    let payload = b"literal backslash file bytes\n";
    let expected_digest = format!("sha256:{:x}", Sha256::digest(payload));
    for git_backed in [false, true] {
        let root = tempfile::tempdir().unwrap();
        if git_backed {
            fixture_repository(root.path());
        }
        let watch = Watch::start(root.path()).await;
        let run_watch = RunWatch::start(root.path()).await;
        for name in names {
            fs::write(root.path().join(name), payload).unwrap();
            assert!(!is_harness_path(name));
        }
        for metadata in [".aster", ".kbox"] {
            fs::create_dir(root.path().join(metadata)).unwrap();
            fs::write(root.path().join(metadata).join("internal"), "harness state").unwrap();
            assert!(is_harness_path(&format!("{metadata}/internal")));
        }
        fs::write(
            root.path().join(".aster-agent-retrievals"),
            "host retrieval paths",
        )
        .unwrap();
        assert!(is_harness_path(".aster-agent-retrievals"));
        let observed = watch
            .finish_observed_with_revision(root.path(), false)
            .await;
        assert!(!observed.incomplete);
        let effects = observe_path_effects(root.path(), observed);
        assert_eq!(effects.completeness, ToolObservationCompleteness::Complete);
        assert!(effects.validate().is_ok());
        assert_eq!(effects.changes.len(), names.len());
        for name in names {
            let change = effects
                .changes
                .iter()
                .find(|change| change.path == name)
                .unwrap();
            assert_eq!(change.after.kind, ToolFileKind::File);
            assert_eq!(change.after.content_digest.as_ref(), Some(&expected_digest));
        }
        if !git_backed {
            let changes = run_watch.file_changes(root.path());
            assert!(!changes.incomplete);
            assert_eq!(changes.paths.len(), names.len());
            assert!(names
                .iter()
                .all(|name| changes.paths.iter().any(|path| path == name)));
        }
    }
}

#[tokio::test]
#[cfg(unix)]
async fn nested_hidden_index_identity_stays_in_workspace_and_detects_preserved_mtime() {
    let repository = tempfile::tempdir().unwrap();
    fixture_repository(repository.path());
    let workspace = repository.path().join("nested/workspace");
    fs::create_dir_all(&workspace).unwrap();
    fs::write(workspace.join("inside.txt"), b"first\n").unwrap();
    fixture_git(repository.path(), &["add", "nested/workspace/inside.txt"]);
    fixture_git(repository.path(), &["commit", "-m", "inside"]);
    fixture_git(
        repository.path(),
        &[
            "update-index",
            "--skip-worktree",
            "outside.txt",
            "nested/workspace/inside.txt",
        ],
    );
    let watch = Watch::start(&workspace).await;
    assert!(!watch.snapshot.stamps_incomplete);
    assert_eq!(watch.snapshot.stamps.len(), 1);
    assert_eq!(watch.snapshot.stamps[0].path, "inside.txt");
    overwrite_preserving_mtime(&workspace.join("inside.txt"), b"other\n");
    fs::write(repository.path().join("outside.txt"), "outside changed\n").unwrap();
    assert!(lines(&workspace).await.unwrap().is_empty());
    let observed = watch.finish_observed_with_revision(&workspace, false).await;
    assert!(!observed.incomplete);
    assert_eq!(observed.paths, vec!["inside.txt"]);
    let effects = observe_path_effects(&workspace, observed);
    assert!(effects.validate().is_ok());
    assert_eq!(
        effects.changes[0].after.content_digest,
        Some(format!(
            "sha256:{:x}",
            Sha256::digest(fs::read(workspace.join("inside.txt")).unwrap())
        ))
    );
}

#[tokio::test]
#[cfg(unix)]
async fn nested_revision_deltas_exclude_outside_commits_and_keep_inside_relative_paths() {
    let repository = tempfile::tempdir().unwrap();
    fixture_repository(repository.path());
    let workspace = repository.path().join("nested/workspace");
    fs::create_dir_all(&workspace).unwrap();
    fs::write(workspace.join("inside.txt"), "base\n").unwrap();
    fixture_git(repository.path(), &["add", "nested/workspace/inside.txt"]);
    fixture_git(repository.path(), &["commit", "-m", "inside"]);
    let watch = Watch::start(&workspace).await;
    fs::write(repository.path().join("outside.txt"), "foreign commit\n").unwrap();
    fixture_git(repository.path(), &["add", "outside.txt"]);
    fixture_git(repository.path(), &["commit", "-m", "outside"]);
    let observed = watch.finish_observed_with_revision(&workspace, true).await;
    assert!(!observed.incomplete);
    assert!(observed.paths.is_empty());
    let watch = Watch::start(&workspace).await;
    fs::write(workspace.join("inside.txt"), "local commit\n").unwrap();
    fixture_git(repository.path(), &["add", "nested/workspace/inside.txt"]);
    fixture_git(repository.path(), &["commit", "-m", "local"]);
    let observed = watch.finish_observed_with_revision(&workspace, true).await;
    assert!(!observed.incomplete);
    assert_eq!(observed.paths, vec!["inside.txt"]);
}

#[test]
#[cfg(unix)]
fn typed_path_observation_keeps_missing_unknown_and_contract_bounds_distinct() {
    use aster_effect::{ToolFileKind, ToolObservationCompleteness};
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("not-a-directory"), "data").unwrap();
    let missing = observe_path_effects(
        root.path(),
        PathDelta {
            paths: vec!["absent".into()],
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    assert!(missing.validate().is_ok());
    assert_eq!(missing.completeness, ToolObservationCompleteness::Complete);
    assert_eq!(missing.changes[0].after.kind, ToolFileKind::Missing);
    let unknown = observe_path_effects(
        root.path(),
        PathDelta {
            paths: vec![
                "not-a-directory/child".into(),
                "../escape".into(),
                "../.aster/outside".into(),
                "/.aster/outside".into(),
            ],
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    assert!(unknown.validate().is_ok());
    assert_eq!(
        unknown.completeness,
        ToolObservationCompleteness::Incomplete
    );
    assert_eq!(unknown.changes.len(), 1);
    assert_eq!(unknown.changes[0].path, "not-a-directory/child");
    assert!(unknown
        .changes
        .iter()
        .all(|change| change.after.kind == ToolFileKind::Unknown));
    let escaped_metadata = observe_path_effects(
        root.path(),
        PathDelta {
            paths: vec![
                "../.aster/outside".into(),
                "/.aster/outside".into(),
                "nul\0path".into(),
            ],
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    assert!(escaped_metadata.validate().is_ok());
    assert_eq!(
        escaped_metadata.completeness,
        ToolObservationCompleteness::Incomplete
    );
    assert!(escaped_metadata.changes.is_empty());
    let invalid = observe_path_effects(
        root.path(),
        PathDelta {
            paths: vec!["x".repeat(OBSERVATION_PATH_BYTE_CAP + 1)],
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    assert!(invalid.validate().is_ok());
    assert_eq!(
        invalid.completeness,
        ToolObservationCompleteness::Incomplete
    );
    assert!(invalid.changes.is_empty());
    let too_many = observe_path_effects(
        root.path(),
        PathDelta {
            paths: (0..=FILE_WALK_CAP)
                .map(|index| format!("absent-{index}"))
                .collect(),
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    assert!(too_many.validate().is_ok());
    assert_eq!(
        too_many.completeness,
        ToolObservationCompleteness::Incomplete
    );
    assert!(too_many.budget_exceeded);
    assert!(too_many.changes.is_empty());
    // A leaf longer than NAME_MAX is ENAMETOOLONG, a failed read, and must
    // not be settled as a byte budget. These leaves stay under that limit.
    // The joined paths stay under the path cap and over the 1 MiB fact.
    let leaf = "n".repeat(200);
    let wide = observe_path_effects(
        root.path(),
        PathDelta {
            paths: (0..700)
                .map(|index| {
                    format!("{index:04}/{leaf}/{leaf}/{leaf}/{leaf}/{leaf}/{leaf}/{leaf}/{leaf}")
                })
                .collect(),
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    assert!(wide.validate().is_ok());
    assert!(wide.budget_exceeded);
    assert!(wide.changes.is_empty());
}

#[tokio::test]
async fn git_output_stops_at_its_byte_bound_and_never_returns_a_prefix_as_success() {
    let exact = vec![b'x'; GIT_OUTPUT_BYTE_CAP as usize];
    match read_git_output(exact.as_slice()).await {
        GitCapture::Bytes(bytes) => assert_eq!(bytes.len(), exact.len()),
        other => panic!("exact output was {other:?}"),
    }
    assert!(matches!(
        tokio::time::timeout(
            Duration::from_secs(1),
            read_git_output(tokio::io::repeat(b'x'))
        )
        .await
        .unwrap(),
        GitCapture::OverCap
    ));
}

#[tokio::test]
async fn git_output_read_failure_cannot_become_an_empty_success() {
    struct Fails;
    impl tokio::io::AsyncRead for Fails {
        fn poll_read(
            self: std::pin::Pin<&mut Self>,
            _context: &mut std::task::Context<'_>,
            _buffer: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<io::Result<()>> {
            std::task::Poll::Ready(Err(io::Error::other("injected git read failure")))
        }
    }
    assert!(matches!(read_git_output(Fails).await, GitCapture::Failed));
}

#[test]
fn git_parsers_bound_paths_and_do_not_accept_overflow_as_complete() {
    let within_stamp_cap = (0..=FILE_WALK_CAP)
        .map(|index| format!("?? f{index:04}\0"))
        .collect::<String>();
    let parsed = porcelain_records(within_stamp_cap.as_bytes());
    assert!(
        !parsed.budget && !parsed.rejected,
        "a status list past the stamp cap is still a complete read"
    );
    assert_eq!(parsed.records.len(), FILE_WALK_CAP + 1);
    let exact = (0..STATUS_RECORD_CAP)
        .map(|index| format!("?? f{index:05}\0"))
        .collect::<String>();
    let parsed = porcelain_records(exact.as_bytes());
    assert!(!parsed.budget && !parsed.rejected);
    assert_eq!(parsed.records.len(), STATUS_RECORD_CAP);
    let status = (0..=STATUS_RECORD_CAP)
        .map(|index| format!("?? f{index:05}\0"))
        .collect::<String>();
    let parsed = porcelain_records(status.as_bytes());
    assert!(parsed.budget);
    assert!(!parsed.rejected);
    assert_eq!(parsed.records.len(), STATUS_RECORD_CAP);
    let hidden = (0..=FILE_WALK_CAP)
        .map(|index| format!("S f{index:04}\0"))
        .collect::<String>();
    let (paths, incomplete) = parse_hidden_index_paths(hidden.as_bytes());
    assert!(incomplete);
    assert_eq!(paths.len(), FILE_WALK_CAP);
    let oversized = "x".repeat(OBSERVATION_PATH_BYTE_CAP + 1);
    let parsed = porcelain_records(format!("?? {oversized}\0").as_bytes());
    assert!(parsed.rejected);
    assert!(!parsed.budget);
    assert!(parsed.records.is_empty());
    let (paths, incomplete) = parse_hidden_index_paths(format!("S {oversized}\0").as_bytes());
    assert!(incomplete);
    assert!(paths.is_empty());
}

#[test]
fn a_rename_cannot_cross_the_path_bound_and_malformed_status_cannot_panic() {
    let mut status = (0..STATUS_RECORD_CAP - 1)
        .map(|index| format!("?? f{index:05}\0"))
        .collect::<String>();
    status.push_str("R  new\0old\0");
    let parsed = porcelain_records(status.as_bytes());
    assert!(parsed.budget);
    assert!(!parsed.rejected);
    assert_eq!(parsed.records.len(), STATUS_RECORD_CAP - 1);
    let parsed = porcelain_records("说 x\0".as_bytes());
    assert!(parsed.rejected);
    assert!(parsed.records.is_empty());
    assert!(paths_of("说 x").is_none());
}

#[tokio::test]
#[cfg(unix)]
async fn real_git_nul_names_are_exact_before_hashing_even_with_quotes_spaces_and_arrows() {
    let root = tempfile::tempdir().unwrap();
    let initialized = std::process::Command::new("git")
        .arg("init")
        .current_dir(root.path())
        .output()
        .unwrap();
    assert!(initialized.status.success());
    let names = [
        "  padded  ",
        "\"literal\"",
        "箭头 -> 文件",
        "tab\tname",
        "back\\slash",
    ];
    for name in names {
        fs::write(root.path().join(name), b"data").unwrap();
    }
    let records = lines(root.path()).await.unwrap();
    let paths = porcelain_paths(&records).unwrap();
    assert_eq!(paths.len(), names.len());
    for name in names {
        assert!(paths.iter().any(|path| path == name), "{name:?}");
    }
    let mut byte_budget = OBSERVATION_BYTE_CAP;
    let mut path_budget = FILE_WALK_CAP;
    let (stamps, incomplete, _) =
        stamp_lines(root.path(), &records, &mut byte_budget, &mut path_budget);
    assert!(!incomplete);
    assert!(stamps
        .iter()
        .all(|stamp| stamp.present && stamp.content_digest.is_some()));
    assert_eq!(byte_budget, OBSERVATION_BYTE_CAP - (4 * names.len()) as u64);
}

#[test]
fn nul_rename_fields_and_legacy_unicode_renames_keep_exact_paths_without_panicking() {
    let parsed = porcelain_records("R  新 -> 名\0\"老\"\0".as_bytes());
    assert!(!parsed.budget && !parsed.rejected);
    let paths = porcelain_paths(&parsed.records).unwrap();
    assert_eq!(paths.len(), 2);
    assert!(paths.iter().any(|path| path == "新 -> 名"));
    assert!(paths.iter().any(|path| path == "\"老\""));
    assert_eq!(paths_of("R  老 -> 新").unwrap(), vec!["老", "新"]);
    let (hidden, incomplete) = parse_hidden_index_paths(b"S   padded  \0");
    assert!(!incomplete);
    assert_eq!(hidden, vec!["  padded  "]);
}

#[cfg(unix)]
fn overwrite_preserving_mtime(path: &Path, bytes: &[u8]) {
    let modified = fs::metadata(path).unwrap().modified().unwrap();
    fs::write(path, bytes).unwrap();
    File::open(path)
        .unwrap()
        .set_times(FileTimes::new().set_modified(modified))
        .unwrap();
}

#[test]
#[cfg(unix)]
fn same_length_and_preserved_mtime_still_change_the_content_identity() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("source.rs");
    fs::write(&path, b"before\n").unwrap();
    let mut budget = OBSERVATION_BYTE_CAP;
    let before = observe_file_identity(root.path(), "source.rs", &mut budget).unwrap();
    overwrite_preserving_mtime(&path, b"after!\n");
    let after = observe_file_identity(root.path(), "source.rs", &mut budget).unwrap();
    assert_eq!(before.len, after.len);
    assert_eq!(before.modified, after.modified);
    assert_eq!(before.mode, after.mode);
    assert_eq!(before.kind, after.kind);
    assert_ne!(before.content_digest, after.content_digest);
    assert_eq!(content_changes(&[before], &[after]), vec!["source.rs"]);
}

#[test]
#[cfg(unix)]
fn stable_porcelain_lines_do_not_hide_preserved_metadata_writes() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("dirty.txt");
    fs::write(&path, "first\n").unwrap();
    let lines = vec![" M dirty.txt".to_string()];
    let mut byte_budget = OBSERVATION_BYTE_CAP;
    let mut path_budget = FILE_WALK_CAP;
    let (before, incomplete, _) =
        stamp_lines(root.path(), &lines, &mut byte_budget, &mut path_budget);
    assert!(!incomplete);
    overwrite_preserving_mtime(&path, b"other\n");
    let (after, incomplete, _) =
        stamp_lines(root.path(), &lines, &mut byte_budget, &mut path_budget);
    assert!(!incomplete);
    assert_eq!(before[0].modified, after[0].modified);
    assert_eq!(content_changes(&before, &after), vec!["dirty.txt"]);
}

#[test]
#[cfg(unix)]
fn non_git_delta_sees_preserved_mtime_writes_and_keeps_all_forty_paths() {
    let root = tempfile::tempdir().unwrap();
    for index in 0..40 {
        fs::write(root.path().join(format!("f{index:02}.txt")), b"first\n").unwrap();
    }
    let before = index_files(root.path()).with_content(root.path());
    assert!(!before.incomplete);
    for index in 0..40 {
        overwrite_preserving_mtime(&root.path().join(format!("f{index:02}.txt")), b"other\n");
    }
    let observed = file_delta(root.path(), &before);
    assert!(!observed.incomplete);
    assert_eq!(observed.paths.len(), 40);
    assert!(observed.paths.contains(&"f39.txt".to_string()));
    let watch = Watch {
        snapshot: snapshot_from_parts(None, None, Vec::new()),
        files: Some(before),
    };
    let baseline = watch.receipt_baseline();
    assert_eq!(baseline["nongit"]["entries"].as_array().unwrap().len(), 40);
    assert_eq!(baseline["nongit"]["incomplete"], false);
    assert!(baseline["nongit"]["entries"][39]["content_digest"].is_string());
    let effects = observe_path_effects(root.path(), observed.clone());
    assert_eq!(
        effects.completeness,
        aster_effect::ToolObservationCompleteness::Complete
    );
    assert_eq!(
        effects.changes[39].after.content_digest,
        Some(format!("sha256:{:x}", Sha256::digest(b"other\n")))
    );
    let mut shown = None;
    attach(&mut shown, &observed.paths);
    assert_eq!(
        shown.as_ref().unwrap()["changed_paths"]
            .as_array()
            .unwrap()
            .len(),
        32
    );
    let shown = shown.unwrap();
    assert_eq!(shown["changed_paths_truncated"], true);
    assert_eq!(shown["changed_paths_discarded"], 8);
}

#[test]
#[cfg(unix)]
fn a_non_git_read_failure_stays_incomplete() {
    let root = tempfile::tempdir().unwrap();
    let before = FileIndex {
        entries: Vec::new(),
        incomplete: true,
        budget: false,
        content: None,
    };
    let observed = file_delta(root.path(), &before);
    assert!(observed.incomplete);
    assert!(!observed.budget_exceeded);
    assert!(observed.paths.is_empty());
    std::fs::write(root.path().join("kept.txt"), "x").unwrap();
    std::fs::write(root.path().join("new.txt"), "y").unwrap();
    let before = FileIndex {
        entries: vec![NodeStamp {
            path: "kept.txt".into(),
            kind: 0,
            dev: 1,
            ino: 1,
            mode: 0o100644,
            len: 1,
            modified: (1, 0),
            changed: (1, 0),
        }],
        incomplete: true,
        budget: false,
        content: None,
    };
    let observed = file_delta(root.path(), &before);
    assert!(observed.incomplete);
    assert!(!observed.budget_exceeded);
    assert!(
        observed.paths.is_empty(),
        "a failed directory read was diffed as a prefix: {:?}",
        observed.paths
    );
}

#[test]
#[cfg(unix)]
fn path_budget_exhaustion_is_explicit_and_cannot_become_an_empty_success() {
    let root = tempfile::tempdir().unwrap();
    for index in 0..=16 {
        File::create(root.path().join(format!("f{index:04}"))).unwrap();
    }
    let before = index_files_within(root.path(), 16);
    assert!(before.budget);
    assert!(!before.incomplete);
    assert_eq!(before.entries.len(), 16);
    let observed = file_delta(root.path(), &before);
    assert!(observed.budget_exceeded);
    assert!(!observed.incomplete);
    assert!(observed.paths.is_empty());
    let watch = Watch {
        snapshot: snapshot_from_parts(None, None, Vec::new()),
        files: Some(before),
    };
    assert_eq!(watch.receipt_baseline()["nongit"]["incomplete"], false);
    assert_eq!(watch.receipt_baseline()["nongit"]["budget_exceeded"], true);
    let effects = observe_path_effects(root.path(), observed);
    assert!(effects.budget_exceeded);
    assert_ne!(
        effects.completeness,
        aster_effect::ToolObservationCompleteness::Complete
    );
}

#[test]
#[cfg(unix)]
fn a_non_git_walk_past_the_node_cap_is_a_budget_with_no_prefix() {
    let root = tempfile::tempdir().unwrap();
    for index in 0..=NONGIT_WALK_CAP {
        File::create(root.path().join(format!("n{index:06}"))).unwrap();
    }
    let before = index_files(root.path());
    assert_eq!(NONGIT_WALK_CAP, 1 << 18);
    assert!(before.budget);
    assert!(!before.incomplete);
    assert_eq!(before.entries.len(), NONGIT_WALK_CAP);
    File::create(root.path().join("after.txt")).unwrap();
    let observed = file_delta(root.path(), &before);
    assert!(observed.budget_exceeded);
    assert!(!observed.incomplete);
    assert!(observed.paths.is_empty());
}

#[test]
fn file_delta_short_circuits_without_rewalking_incomplete_or_budgeted_preimages() {
    let missing_root = std::path::Path::new("/nonexistent-aster-porcelain-short-circuit-root");
    let incomplete_before = FileIndex {
        entries: Vec::new(),
        incomplete: true,
        budget: true,
        content: None,
    };
    let incomplete = file_delta(missing_root, &incomplete_before);
    assert!(incomplete.incomplete);
    assert!(!incomplete.budget_exceeded);
    assert!(incomplete.paths.is_empty());

    let budgeted_before = FileIndex {
        entries: Vec::new(),
        incomplete: false,
        budget: true,
        content: None,
    };
    // If file_delta walked `missing_root`, it would observe `after.incomplete = true`
    // and lose `budget_exceeded`. Short-circuiting preserves the budgeted delta in O(1).
    let budgeted = file_delta(missing_root, &budgeted_before);
    assert!(budgeted.budget_exceeded);
    assert!(!budgeted.incomplete);
    assert!(budgeted.paths.is_empty());
}

#[tokio::test]
async fn watch_start_cancellable_aborts_immediately_when_cancelled() {
    let root = tempfile::tempdir().unwrap();
    let cancel = tokio_util::sync::CancellationToken::new();
    cancel.cancel();
    let watch = Watch::start_cancellable(root.path(), &cancel).await;
    assert!(watch.is_non_git_unbounded());
    let delta = watch
        .finish_observed_with_revision(root.path(), false)
        .await;
    assert!(delta.incomplete);
}

#[test]
#[cfg(unix)]
fn an_oversized_sparse_file_is_refused_before_reading_any_bytes() {
    let root = tempfile::tempdir().unwrap();
    File::create(root.path().join("oversized.bin"))
        .unwrap()
        .set_len(OBSERVATION_BYTE_CAP + 1)
        .unwrap();
    let mut budget = OBSERVATION_BYTE_CAP;
    assert!(observe_file_identity(root.path(), "oversized.bin", &mut budget).is_none());
    assert_eq!(budget, OBSERVATION_BYTE_CAP);
    // The walk only stats, so an unchanged large file never blocks a receipt.
    assert!(!index_files(root.path()).incomplete);
}

#[test]
#[cfg(unix)]
fn total_byte_budget_is_shared_and_overflow_marks_the_changed_paths_incomplete() {
    let root = tempfile::tempdir().unwrap();
    let names: Vec<String> = (0..5).map(|index| format!("part-{index}.bin")).collect();
    for name in &names {
        std::fs::write(root.path().join(name), b"0123").unwrap();
    }
    let index = index_files(root.path());
    assert!(!index.incomplete);
    assert_eq!(index.entries.len(), 5);
    let effects = observe_path_effects_within(
        root.path(),
        PathDelta {
            paths: names,
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
        16,
    );
    assert_eq!(
        effects.completeness,
        aster_effect::ToolObservationCompleteness::Incomplete
    );
    assert_eq!(
        effects
            .changes
            .iter()
            .filter(|change| change.after.content_digest.is_some())
            .count(),
        4
    );
}

#[test]
#[cfg(unix)]
fn a_large_non_git_tree_is_a_complete_index_and_a_bounded_receipt() {
    let root = tempfile::tempdir().unwrap();
    let deps = root.path().join("node_modules");
    fs::create_dir(&deps).unwrap();
    for index in 0..FILE_WALK_CAP + 100 {
        fs::write(deps.join(format!("m{index}.js")), b"x\n").unwrap();
    }
    let before = index_files(root.path()).with_content(root.path());
    assert!(!before.incomplete);
    assert_eq!(before.entries.len(), FILE_WALK_CAP + 101);
    fs::write(root.path().join("answer.txt"), b"42\n").unwrap();
    let observed = file_delta(root.path(), &before);
    assert!(!observed.incomplete);
    assert_eq!(observed.paths, ["answer.txt"]);
    let watch = Watch {
        snapshot: snapshot_from_parts(None, None, Vec::new()),
        files: Some(before),
    };
    let baseline = watch.receipt_baseline();
    assert_eq!(baseline["nongit"]["content_omitted"], true);
    assert_eq!(baseline["nongit"]["entry_count"], FILE_WALK_CAP + 101);
    assert!(serde_json::to_vec(&baseline).unwrap().len() < 1024);
}

#[test]
#[cfg(unix)]
fn a_caller_budget_is_remaining_bytes_not_a_fresh_per_file_allowance() {
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("one"), b"1234").unwrap();
    fs::write(root.path().join("two"), b"5678").unwrap();
    let mut budget = 7;
    assert!(observe_file_identity(root.path(), "one", &mut budget).is_some());
    assert_eq!(budget, 3);
    assert!(observe_file_identity(root.path(), "two", &mut budget).is_none());
    assert_eq!(budget, 3);
}

#[test]
fn failed_reads_keep_spent_bytes_and_never_produce_a_digest() {
    struct FailsAfterOneByte(bool);
    impl Read for FailsAfterOneByte {
        fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
            if self.0 {
                return Err(io::Error::other("injected read failure"));
            }
            self.0 = true;
            bytes[0] = b'x';
            Ok(1)
        }
    }
    let mut budget = 8;
    assert!(read_content_digest(&mut FailsAfterOneByte(false), 2, &mut budget).is_none());
    assert_eq!(budget, 7);
    assert!(read_content_digest(&mut io::Cursor::new(b"short"), 6, &mut budget).is_none());
    assert_eq!(budget, 2);
}

#[test]
#[cfg(unix)]
fn failed_directory_and_stat_reads_are_explicitly_incomplete() {
    let root = tempfile::tempdir().unwrap();
    let file = root.path().join("not-a-directory");
    fs::write(&file, "data").unwrap();
    assert!(index_files(&file).incomplete);
    assert!(index_files(&root.path().join("missing-root")).incomplete);
    let mut budget = OBSERVATION_BYTE_CAP;
    assert!(observe_file_identity(root.path(), "not-a-directory/child", &mut budget).is_none());
    let mut path_budget = FILE_WALK_CAP;
    let (stamps, incomplete, _) = stamp_paths(
        root.path(),
        &["not-a-directory/child".to_string()],
        &mut budget,
        &mut path_budget,
    );
    assert!(incomplete);
    assert!(stamps.is_empty());
}

#[test]
#[cfg(unix)]
fn unreadable_subdirectories_are_not_silently_dropped() {
    use std::os::unix::fs::PermissionsExt;
    // Root can read mode-000 directories, so it cannot exercise this failure.
    // SAFETY: geteuid has no arguments or memory-safety preconditions.
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    let root = tempfile::tempdir().unwrap();
    let closed = root.path().join("closed");
    fs::create_dir(&closed).unwrap();
    fs::write(closed.join("hidden"), "content").unwrap();
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o000)).unwrap();
    let observed = index_files(root.path());
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(observed.incomplete);
}

#[test]
#[cfg(unix)]
fn directory_eof_resets_stale_errno_and_keeps_the_maximum_legal_name() {
    let root = tempfile::tempdir().unwrap();
    let longest = "x".repeat(255);
    fs::write(root.path().join(&longest), "data").unwrap();
    let errno = directory_errno().unwrap();
    assert!(!errno.is_null());
    // SAFETY: directory_errno returned this thread's live errno cell.
    unsafe {
        *errno = libc::EIO;
    }
    let observed = index_files(root.path());
    assert!(!observed.incomplete);
    assert_eq!(observed.entries.len(), 1);
    assert_eq!(observed.entries[0].path, longest);
}

#[test]
#[cfg(target_os = "linux")]
fn an_invalid_utf8_directory_entry_cannot_be_silently_dropped() {
    use std::os::unix::ffi::OsStringExt;
    // macOS filesystems reject this filename at creation; Linux can exercise
    // the observer's actual non-UTF8 entry failure instead of skipping it.
    let root = tempfile::tempdir().unwrap();
    let invalid = std::ffi::OsString::from_vec(b"invalid-\xff".to_vec());
    fs::write(root.path().join(invalid), "hidden").unwrap();
    assert!(index_files(root.path()).incomplete);
}

#[test]
#[cfg(unix)]
fn symlink_identity_hashes_only_its_target_spelling_and_never_external_contents() {
    use std::os::unix::{ffi::OsStrExt, fs::symlink};
    let root = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let secret = outside.path().join("secret");
    fs::write(&secret, "external bytes must not be read").unwrap();
    symlink(&secret, root.path().join("link")).unwrap();
    let mut budget = OBSERVATION_BYTE_CAP;
    let first = observe_file_identity(root.path(), "link", &mut budget).unwrap();
    let target = secret.as_os_str().as_bytes();
    assert_eq!(
        first.content_digest,
        Some(format!("{:x}", Sha256::digest(target)))
    );
    assert_eq!(budget, OBSERVATION_BYTE_CAP - target.len() as u64);
    fs::write(&secret, "completely different external contents").unwrap();
    let second = observe_file_identity(root.path(), "link", &mut budget).unwrap();
    assert_eq!(first, second);
    assert!(!index_files(root.path()).incomplete);
    symlink(outside.path(), root.path().join("escape")).unwrap();
    let remaining = budget;
    assert!(observe_file_identity(root.path(), "escape/secret", &mut budget).is_none());
    assert_eq!(budget, remaining);
}

#[test]
#[cfg(unix)]
fn unsupported_nodes_are_refused_before_a_fifo_open_can_block() {
    use std::os::unix::ffi::OsStrExt;
    let root = tempfile::tempdir().unwrap();
    let path = std::ffi::CString::new(root.path().join("pipe").as_os_str().as_bytes()).unwrap();
    // SAFETY: path is NUL-terminated and points to a new temporary path.
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
    let directory = root.path().to_path_buf();
    let (send, receive) = std::sync::mpsc::channel();
    let thread = std::thread::spawn(move || {
        let mut budget = OBSERVATION_BYTE_CAP;
        send.send(observe_file_identity(&directory, "pipe", &mut budget))
            .unwrap();
    });
    assert!(receive
        .recv_timeout(Duration::from_secs(1))
        .unwrap()
        .is_none());
    thread.join().unwrap();
    assert!(index_files(root.path()).incomplete);
}

#[test]
#[cfg(unix)]
fn absolute_parent_and_empty_paths_are_refused_while_absence_is_a_typed_identity() {
    let root = tempfile::tempdir().unwrap();
    let mut budget = OBSERVATION_BYTE_CAP;
    for path in ["", ".", "../escape", "/absolute", "safe/../../escape"] {
        assert!(
            observe_file_identity(root.path(), path, &mut budget).is_none(),
            "{path}"
        );
    }
    let absent = observe_file_identity(root.path(), "missing/child", &mut budget).unwrap();
    assert!(!absent.present);
    assert!(absent.content_digest.is_none());
    assert_eq!(budget, OBSERVATION_BYTE_CAP);
    fs::write(root.path().join("empty"), []).unwrap();
    let empty = observe_file_identity(root.path(), "empty", &mut 0).unwrap();
    assert_eq!(
        empty.content_digest,
        Some(format!("{:x}", Sha256::digest([])))
    );
}

#[test]
fn old_stat_only_baselines_remain_readable_without_fabricating_a_hash() {
    let stamp: ContentStamp = serde_json::from_value(serde_json::json!({
        "path": "legacy", "present": true, "len": 4, "modified": 1,
        "mode": 0, "kind": 0,
    }))
    .unwrap();
    assert!(stamp.content_digest.is_none());
}

#[test]
#[cfg(unix)]
fn oversized_relative_paths_are_refused_before_component_allocation_or_io() {
    let root = tempfile::tempdir().unwrap();
    let path = "a/".repeat(OBSERVATION_PATH_BYTE_CAP);
    let mut budget = OBSERVATION_BYTE_CAP;
    assert!(observe_file_identity(root.path(), &path, &mut budget).is_none());
    assert_eq!(budget, OBSERVATION_BYTE_CAP);
    let mut path_budget = FILE_WALK_CAP;
    let (stamps, incomplete, _) = stamp_paths(root.path(), &[path], &mut budget, &mut path_budget);
    assert!(incomplete);
    assert!(stamps.is_empty());
}

#[test]
#[cfg(unix)]
fn a_changed_data_file_larger_than_a_baseline_budget_has_byte_identity() {
    let root = tempfile::tempdir().unwrap();
    let bytes = vec![b'x'; 20 * 1024 * 1024];
    std::fs::write(root.path().join("hour_00.json"), &bytes).unwrap();
    let effects = observe_path_effects(
        root.path(),
        PathDelta {
            paths: vec!["hour_00.json".into()],
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    assert_eq!(
        effects.completeness,
        aster_effect::ToolObservationCompleteness::Complete
    );
    assert_eq!(
        effects.changes[0].after.content_digest.as_deref(),
        Some(format!("sha256:{:x}", Sha256::digest(&bytes)).as_str())
    );
}

#[test]
fn a_large_status_list_is_a_digest_in_the_prepared_baseline() {
    // This worktree's inlined status list was 1,131,889 bytes. The prepared
    // fact rejects anything over 1 MiB before the command starts.
    let status_count = 14_840;
    let lines: Vec<String> = (0..status_count)
        .map(|index| format!("?? \"path/{index:05}.txt\""))
        .collect();
    let stamps: Vec<ContentStamp> = (0..FILE_WALK_CAP)
        .map(|index| ContentStamp {
            path: format!("path/{index:05}.txt"),
            present: true,
            len: 1,
            modified: 1,
            changed: 1,
            node: (1, 1),
            mode: 0o100644,
            kind: 0,
            content_digest: Some("ab".repeat(32)),
        })
        .collect();
    let watch = Watch {
        snapshot: Snapshot {
            porcelain: Some(lines.clone()),
            head: Some("abc".into()),
            stamps,
            stamps_incomplete: true,
            stamp_read_failed: false,
            hidden_index_budget: false,
            status_budget: false,
            git_worktree: true,
            ignored_root: false,
        },
        files: None,
    };
    let baseline = watch.receipt_baseline();
    let bytes = serde_json::to_vec(&baseline).unwrap();
    assert!(bytes.len() < 4 * 1024, "baseline is {} bytes", bytes.len());
    let git = &baseline["git"];
    assert!(git.get("porcelain").is_none());
    assert!(git.get("stamps").is_none());
    assert_eq!(git["status_count"], status_count);
    assert_eq!(git["status_complete"], true);
    assert_eq!(git["stamp_read_failed"], false);
    assert_eq!(git["stamps_incomplete"], true);
    assert_eq!(git["stamp_count"], FILE_WALK_CAP);
    let digest = git["status_digest"].as_str().unwrap();
    assert!(digest.starts_with("sha256:"));
    assert_eq!(digest, digest_status(&lines));
    let mut changed = lines.clone();
    changed[0].push('x');
    assert_ne!(digest_status(&changed), digest);

    let missed = Watch {
        snapshot: Snapshot {
            porcelain: None,
            head: Some("abc".into()),
            stamps: Vec::new(),
            stamps_incomplete: true,
            stamp_read_failed: true,
            hidden_index_budget: false,
            status_budget: false,
            git_worktree: true,
            ignored_root: false,
        },
        files: None,
    };
    let missed = missed.receipt_baseline();
    assert!(missed["git"]["status_digest"].is_null());
    assert!(missed["git"]["status_count"].is_null());
    assert_eq!(missed["git"]["status_complete"], false);
    assert_eq!(missed["git"]["stamp_read_failed"], true);
    assert_eq!(missed["git"]["status_budget"], false);
}

#[tokio::test]
#[cfg(unix)]
async fn nongit_watch_skips_cargo_target_and_cache_dirs_while_tracking_plain_target_and_source() {
    use aster_effect::ToolObservationCompleteness;

    let root = tempfile::tempdir().unwrap();
    // Nested Cargo workspace inside a non-git parent directory (multi-repo layout).
    fs::create_dir_all(root.path().join("kde/src")).unwrap();
    fs::write(
        root.path().join("kde/Cargo.toml"),
        "[package]\nname = \"kde\"\nversion = \"0.1.0\"\n",
    )
    .unwrap();
    fs::write(root.path().join("kde/src/lib.rs"), "pub fn v1() {}\n").unwrap();

    // Cargo target identified solely by `.rustc_info.json` without a sibling Cargo.toml.
    fs::create_dir_all(root.path().join("marker-only/target/deps")).unwrap();
    fs::write(
        root.path().join("marker-only/target/.rustc_info.json"),
        "{}\n",
    )
    .unwrap();

    // Generic Cache Directory Tagging Standard directory.
    fs::create_dir_all(root.path().join("custom-cache")).unwrap();
    fs::write(
        root.path().join("custom-cache/CACHEDIR.TAG"),
        "Signature: 8a477f597d28d172789f06886806bc55\n",
    )
    .unwrap();

    // Ordinary `target/` directory WITHOUT Cargo/cache markers must stay tracked.
    fs::create_dir_all(root.path().join("plain/target")).unwrap();

    let watch = Watch::start(root.path()).await;

    // Mutate build/cache artifacts (must be ignored) AND real sources (must be caught).
    fs::create_dir_all(root.path().join("kde/target/debug/.fingerprint")).unwrap();
    fs::write(
        root.path().join("kde/target/debug/.fingerprint/dep.o"),
        b"obj",
    )
    .unwrap();
    fs::write(root.path().join("marker-only/target/deps/a.rlib"), b"rlib").unwrap();
    fs::write(root.path().join("custom-cache/blob.bin"), b"cached").unwrap();
    fs::create_dir_all(root.path().join("scripts/__pycache__")).unwrap();
    fs::write(
        root.path().join("scripts/__pycache__/mod.cpython-312.pyc"),
        b"pyc",
    )
    .unwrap();
    fs::write(root.path().join("kde/src/lib.rs"), "pub fn v2() {}\n").unwrap();
    fs::write(root.path().join("plain/target/report.txt"), "real output\n").unwrap();

    let effects = watch.finish_effects_with_revision(root.path(), false).await;
    assert_eq!(effects.completeness, ToolObservationCompleteness::Complete);
    let paths: Vec<&str> = effects.changes.iter().map(|c| c.path.as_str()).collect();
    assert!(
        paths.contains(&"kde/src/lib.rs"),
        "real Rust source edit must be captured: {paths:?}"
    );
    assert!(
        paths.contains(&"plain/target/report.txt"),
        "ordinary target/ without Cargo/cache markers must fail closed and stay tracked: {paths:?}"
    );
    for ignored in [
        "kde/target",
        "kde/target/debug/.fingerprint/dep.o",
        "marker-only/target",
        "marker-only/target/deps/a.rlib",
        "custom-cache",
        "custom-cache/blob.bin",
        "scripts/__pycache__",
        "scripts/__pycache__/mod.cpython-312.pyc",
    ] {
        assert!(
            !paths.contains(&ignored),
            "build/cache artifact `{ignored}` must not pollute non-git effects: {paths:?}"
        );
    }
}

#[tokio::test]
async fn non_git_watch_ignores_tool_backup_byproducts_while_keeping_user_bak_files() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("model.FCStd"), b"v1").unwrap();

    let watch = Watch::start(root.path()).await;

    std::fs::write(root.path().join("model.FCStd"), b"v2").unwrap();
    std::fs::write(root.path().join("user_backup.bak"), b"keep").unwrap();
    std::fs::write(root.path().join("spring_clip.FCBak"), b"cad-backup").unwrap();
    std::fs::write(root.path().join("spring_clip.FCBak1"), b"cad-backup-1").unwrap();
    std::fs::write(root.path().join("helper.pyc"), b"pyc").unwrap();
    std::fs::write(root.path().join("helper.pyo"), b"pyo").unwrap();
    std::fs::write(root.path().join(".DS_Store"), b"finder").unwrap();
    std::fs::write(root.path().join(".script.py.swp"), b"vim").unwrap();
    std::fs::write(root.path().join(".script.py.swo"), b"vim2").unwrap();
    std::fs::write(root.path().join("notes.txt~"), b"tilde").unwrap();

    let effects = watch.finish_effects_with_revision(root.path(), false).await;
    let paths: Vec<&str> = effects.changes.iter().map(|c| c.path.as_str()).collect();
    assert!(
        paths.contains(&"model.FCStd"),
        "CAD deliverable must stay tracked: {paths:?}"
    );
    assert!(
        paths.contains(&"user_backup.bak"),
        "plain .bak deliverable must stay tracked: {paths:?}"
    );
    for ignored in [
        "spring_clip.FCBak",
        "spring_clip.FCBak1",
        "helper.pyc",
        "helper.pyo",
        ".DS_Store",
        ".script.py.swp",
        ".script.py.swo",
        "notes.txt~",
    ] {
        assert!(
            !paths.contains(&ignored),
            "tool byproduct `{ignored}` must not trigger unverified-mutation loops: {paths:?}"
        );
        assert!(
            is_harness_path(ignored),
            "git/receipt filter must also ignore `{ignored}`"
        );
    }
    assert!(!is_harness_path("user_backup.bak"));
    assert!(!is_harness_path("model.FCStd"));
}

#[cfg(target_os = "macos")]
#[test]
fn private_volume_indexes_need_a_mount_boundary_and_a_real_access_denial() {
    use std::os::unix::fs::PermissionsExt;

    let root = tempfile::tempdir().unwrap();
    let anchor = open_root_directory(root.path()).unwrap();
    let device = stat_file(&anchor).unwrap().st_dev;
    // Model the parent/child device distinction without a privileged mount.
    let mounted_device = device.wrapping_add(1);
    for (name, system) in [
        (c".Spotlight-V100", true),
        (c".fseventsd", true),
        (c".Spotlight-V100-user", false),
        (c"private", false),
    ] {
        let directory = root.path().join(name.to_str().unwrap());
        fs::create_dir(&directory).unwrap();
        assert!(!protected_volume_index(&anchor, name, mounted_device));
        fs::set_permissions(&directory, fs::Permissions::from_mode(0o000)).unwrap();
        let denied =
            fs::read_dir(&directory).is_err_and(|e| e.kind() == io::ErrorKind::PermissionDenied);
        let local = protected_volume_index(&anchor, name, device);
        let mounted = protected_volume_index(&anchor, name, mounted_device);
        let observed = index_files(root.path());
        fs::set_permissions(&directory, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(!local);
        assert_eq!(mounted, system && denied);
        assert_eq!(observed.incomplete, denied);
    }
}
