//! First-edit read-only baseline snapshots for non-Git workspaces (#393).
//!
//! When a workspace has no `.git` repository, repeated context compactions
//! cannot rely on `git diff` or `git show HEAD:<path>` to inspect original file
//! bytes. Before the first `write` or `edit` mutates an existing regular file,
//! this module saves an immutable read-only copy under
//! `<workspace_state_dir>/baselines/<sanitized-session-id>/<sha256-of-rel-path>`.
//! Subsequent edits to the same path leave the first-edit snapshot untouched.

use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Component, Path, PathBuf};
use std::sync::{Mutex, OnceLock};

/// Maximum individual file size eligible for automatic baseline snapshotting.
pub(crate) const MAX_BASELINE_BYTES: u64 = 512 * 1024;
/// Maximum baseline files captured per session.
pub(crate) const MAX_BASELINES_PER_SESSION: usize = 64;
const MAX_TRACKED_SESSIONS: usize = 256;

static SESSION_STATE_DIRS: OnceLock<Mutex<HashMap<String, PathBuf>>> = OnceLock::new();

fn session_registry() -> &'static Mutex<HashMap<String, PathBuf>> {
    SESSION_STATE_DIRS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn sanitize_session_id(session_id: &str) -> Option<String> {
    let trimmed = session_id.trim();
    if trimmed.is_empty() {
        return None;
    }
    let sanitized: String = trimmed
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.') {
                ch
            } else {
                '_'
            }
        })
        .collect();
    if sanitized.is_empty() || sanitized == "." || sanitized == ".." {
        return None;
    }
    Some(sanitized)
}

fn normalize_rel_key(rel: &Path) -> Option<String> {
    let mut parts = Vec::new();
    for component in rel.components() {
        match component {
            Component::CurDir => {}
            Component::Normal(part) => parts.push(part.to_str()?.to_string()),
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    if parts.is_empty() {
        return None;
    }
    Some(parts.join("/"))
}

fn relative_key(workspace: &Path, target: &Path) -> Option<String> {
    if let Ok(rel) = target.strip_prefix(workspace) {
        return normalize_rel_key(rel);
    }
    let canonical_ws = fs::canonicalize(workspace).ok()?;
    let canonical_target = fs::canonicalize(target).ok()?;
    let rel = canonical_target.strip_prefix(&canonical_ws).ok()?;
    normalize_rel_key(rel)
}

fn key_filename(rel_key: &str) -> String {
    let digest = Sha256::digest(rel_key.as_bytes());
    let mut hex = String::with_capacity(digest.len() * 2);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    hex
}

fn record_session_state_dir(sanitized_session: &str, state_dir: &Path) {
    if let Ok(mut map) = session_registry().lock() {
        if map.len() >= MAX_TRACKED_SESSIONS && !map.contains_key(sanitized_session) {
            if let Some(oldest) = map.keys().next().cloned() {
                map.remove(&oldest);
            }
        }
        map.insert(sanitized_session.to_string(), state_dir.to_path_buf());
    }
}

fn is_git_workspace(workspace: &Path) -> bool {
    let probe = fs::canonicalize(workspace).unwrap_or_else(|_| workspace.to_path_buf());
    probe.ancestors().any(|dir| dir.join(".git").exists())
}

/// Record the workspace state directory for `session_id` so subsequent
/// compactions without an explicit workspace parameter (e.g. after resume)
/// still locate persisted first-edit baselines on disk.
pub(crate) fn register_session_workspace(session_id: &str, workspace: &Path) {
    if let Some(sanitized) = sanitize_session_id(session_id) {
        let state_dir = crate::state_root::workspace_state_dir(workspace);
        record_session_state_dir(&sanitized, &state_dir);
    }
}

/// Record that `target` did not exist before this session created it, so later
/// `edit`/`write`/`patch` calls to the same path never mistake the model's
/// first draft for a pre-session original baseline.
pub(crate) fn record_created_file(session_id: Option<&str>, workspace: &Path, target: &Path) {
    let Some(sanitized_session) = session_id.and_then(sanitize_session_id) else {
        return;
    };
    if is_git_workspace(workspace) {
        return;
    }
    let Some(rel_key) = relative_key(workspace, target) else {
        return;
    };
    let state_dir = crate::state_root::workspace_state_dir(workspace);
    record_session_state_dir(&sanitized_session, &state_dir);
    let session_dir = state_dir.join("baselines").join(&sanitized_session);
    let key = key_filename(&rel_key);
    let snapshot_path = session_dir.join(&key);
    if snapshot_path.is_file() {
        return;
    }
    let marker_path = session_dir.join(format!("{key}.created"));
    if marker_path.is_file() {
        return;
    }
    if fs::create_dir_all(&session_dir).is_ok() {
        let _ = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&marker_path);
    }
}

/// Capture an immutable first-edit baseline snapshot of `target` when
/// `workspace` is not inside a Git repository and `target` is an existing
/// regular non-symlink file within [`MAX_BASELINE_BYTES`].
///
/// Returns the snapshot path if captured or already present; returns `None`
/// without failing the caller when skipped (Git repo, newly created file,
/// symlink, oversized file, cap reached, or I/O error).
pub(crate) fn capture_first_edit_baseline(
    session_id: Option<&str>,
    workspace: &Path,
    target: &Path,
) -> Option<PathBuf> {
    let sanitized_session = sanitize_session_id(session_id?)?;
    if is_git_workspace(workspace) {
        return None;
    }
    let rel_key = relative_key(workspace, target)?;
    let meta = fs::symlink_metadata(target).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > MAX_BASELINE_BYTES {
        return None;
    }

    let state_dir = crate::state_root::workspace_state_dir(workspace);
    record_session_state_dir(&sanitized_session, &state_dir);
    let session_dir = state_dir.join("baselines").join(&sanitized_session);
    let key = key_filename(&rel_key);
    let marker_path = session_dir.join(format!("{key}.created"));
    if marker_path.is_file() {
        return None;
    }
    let snapshot_path = session_dir.join(&key);
    if snapshot_path.is_file() {
        return Some(snapshot_path);
    }

    fs::create_dir_all(&session_dir).ok()?;
    let existing_count = fs::read_dir(&session_dir)
        .ok()?
        .filter_map(Result::ok)
        .filter(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|name| !name.ends_with(".created"))
        })
        .count();
    if existing_count >= MAX_BASELINES_PER_SESSION {
        return None;
    }

    let bytes = fs::read(target).ok()?;
    if bytes.len() as u64 > MAX_BASELINE_BYTES {
        return None;
    }

    match OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&snapshot_path)
    {
        Ok(mut file) => {
            if file.write_all(&bytes).is_err() || file.sync_all().is_err() {
                let _ = fs::remove_file(&snapshot_path);
                return None;
            }
            drop(file);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&snapshot_path, fs::Permissions::from_mode(0o444));
            }
            Some(snapshot_path)
        }
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => Some(snapshot_path),
        Err(_) => None,
    }
}

/// Look up an existing baseline snapshot for `(session_id, rel_path)` using
/// an optional workspace root first (surviving process restarts without
/// relying on process-local memory), falling back to registered state roots.
pub(crate) fn lookup_baseline_file_for_workspace(
    workspace: Option<&Path>,
    session_id: &str,
    rel_path: &str,
) -> Option<PathBuf> {
    let sanitized_session = sanitize_session_id(session_id)?;
    let normalized = normalize_rel_key(Path::new(rel_path))?;
    let filename = key_filename(&normalized);

    let mut candidate_roots = Vec::new();
    if let Some(workspace) = workspace {
        let root = crate::state_root::workspace_state_dir(workspace);
        candidate_roots.push(root);
    }
    if let Ok(map) = session_registry().lock() {
        if let Some(root) = map.get(&sanitized_session) {
            if !candidate_roots.contains(root) {
                candidate_roots.push(root.clone());
            }
        }
    }
    if let Some(override_root) = crate::state_root::state_root_override() {
        let root = override_root.to_path_buf();
        if !candidate_roots.contains(&root) {
            candidate_roots.push(root);
        }
    }

    for state_dir in candidate_roots {
        let session_dir = state_dir.join("baselines").join(&sanitized_session);
        if session_dir.join(format!("{filename}.created")).is_file() {
            return None;
        }
        let candidate = session_dir.join(&filename);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

/// Look up an existing baseline snapshot for `(session_id, rel_path)` so
/// compaction can project its read-only path into `## Session file changes`.
#[cfg(test)]
pub(crate) fn lookup_baseline_file(session_id: &str, rel_path: &str) -> Option<PathBuf> {
    lookup_baseline_file_for_workspace(None, session_id, rel_path)
}

#[cfg(test)]
pub(crate) fn clear_session_registry_for_test() {
    if let Ok(mut map) = session_registry().lock() {
        map.clear();
    }
}

#[cfg(test)]
#[path = "baseline_snapshot_formal_verification.rs"]
mod formal_verification;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn non_git_workspace_preserves_first_edit_bytes_across_repeated_edits() {
        let workspace = tempfile::tempdir().unwrap();
        let target = workspace.path().join("src/模块 1.py");
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::write(&target, "original = 1\n").unwrap();

        let session_id = format!("baseline-test-{}", uuid::Uuid::new_v4());
        let first = capture_first_edit_baseline(Some(&session_id), workspace.path(), &target)
            .expect("first-edit snapshot must be captured in non-git workspace");
        assert_eq!(fs::read_to_string(&first).unwrap(), "original = 1\n");

        // Mutate the workspace file twice and verify the baseline never changes.
        fs::write(&target, "edited = 2\n").unwrap();
        let second = capture_first_edit_baseline(Some(&session_id), workspace.path(), &target)
            .expect("second edit returns existing immutable baseline");
        assert_eq!(first, second);
        assert_eq!(fs::read_to_string(&second).unwrap(), "original = 1\n");

        let looked_up = lookup_baseline_file(&session_id, "src/模块 1.py")
            .expect("compaction lookup finds persisted baseline");
        assert_eq!(looked_up, first);

        // Simulate a cold process restart by clearing the in-memory registry:
        // workspace-anchored lookup must still locate the immutable snapshot on disk.
        clear_session_registry_for_test();
        let after_restart = lookup_baseline_file_for_workspace(
            Some(workspace.path()),
            &session_id,
            "src/模块 1.py",
        )
        .expect("workspace-anchored lookup survives cold restart");
        assert_eq!(after_restart, first);
        assert_eq!(
            fs::read_to_string(&after_restart).unwrap(),
            "original = 1\n"
        );
    }

    #[test]
    fn git_workspace_and_nested_subdir_skip_redundant_baseline_snapshot() {
        let workspace = tempfile::tempdir().unwrap();
        fs::create_dir_all(workspace.path().join(".git")).unwrap();
        let target = workspace.path().join("lib.rs");
        fs::write(&target, "fn v1() {}\n").unwrap();
        let nested_ws = workspace.path().join("crates/sub");
        fs::create_dir_all(&nested_ws).unwrap();
        let nested_target = nested_ws.join("mod.rs");
        fs::write(&nested_target, "fn v2() {}\n").unwrap();

        let session_id = format!("baseline-git-{}", uuid::Uuid::new_v4());
        assert!(
            capture_first_edit_baseline(Some(&session_id), workspace.path(), &target).is_none()
        );
        assert!(
            capture_first_edit_baseline(Some(&session_id), &nested_ws, &nested_target).is_none()
        );
    }

    #[test]
    fn oversized_and_missing_files_are_skipped_cleanly() {
        let workspace = tempfile::tempdir().unwrap();
        let big = workspace.path().join("large.bin");
        fs::write(&big, vec![b'x'; (MAX_BASELINE_BYTES as usize) + 1]).unwrap();
        let missing = workspace.path().join("new.txt");

        let session_id = format!("baseline-cap-{}", uuid::Uuid::new_v4());
        assert!(capture_first_edit_baseline(Some(&session_id), workspace.path(), &big).is_none());
        assert!(
            capture_first_edit_baseline(Some(&session_id), workspace.path(), &missing).is_none()
        );
    }

    #[cfg(unix)]
    #[test]
    fn symlink_target_is_never_snapshotted() {
        use std::os::unix::fs::symlink;
        let workspace = tempfile::tempdir().unwrap();
        let real = workspace.path().join("real.txt");
        let link = workspace.path().join("link.txt");
        fs::write(&real, "secret\n").unwrap();
        symlink(&real, &link).unwrap();

        let session_id = format!("baseline-sym-{}", uuid::Uuid::new_v4());
        assert!(capture_first_edit_baseline(Some(&session_id), workspace.path(), &link).is_none());
    }
}
