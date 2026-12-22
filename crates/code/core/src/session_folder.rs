//! Per-session files in the launch workspace.
//!
//! A new session is stored at
//! `<workspace>/.aster/sessions/YYYY-MM-DD/<session-id>/`. The date is the
//! local calendar day of creation. The directory is owner-only. Resume
//! finds that same directory by session id and does not open a second day.
//! `session.json` names the effect log, and the log itself is
//! `<session-id>.jsonl` in that directory.
//!
//! A legacy `<workspace>/.aster/effect-log/<session-id>.jsonl` that has no
//! session folder stays where it is.
//!
//! A host-set [`crate::state_root`] override replaces `<workspace>/.aster`.

use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use chrono::NaiveDate;
use serde::Deserialize;

mod catalog;
pub use catalog::{
    list_workspace_sessions, read_automatic_title, resolve_workspace_session, save_automatic_title,
    InvalidSessionFacts, SessionCatalog, SessionCatalogEntry, SessionKind,
};

pub const SESSION_FOLDER_SCHEMA: &str = "aster.code.session-folder.v1";

pub fn sessions_root(workspace: &Path) -> PathBuf {
    crate::state_root::workspace_state_dir(workspace).join("sessions")
}

/// Create or reuse this session's folder. The day is the local calendar day.
pub fn ensure_session_dir(workspace: &Path, session_id: &str) -> Result<PathBuf> {
    ensure_session_dir_on(workspace, session_id, chrono::Local::now().date_naive())
}

pub(crate) fn ensure_session_dir_on(
    workspace: &Path,
    session_id: &str,
    day: NaiveDate,
) -> Result<PathBuf> {
    crate::state_root::verify_override_intact()?;
    let id = folder_component(session_id)?;
    if let Some(existing) = find_session_dir(workspace, session_id)? {
        write_session_json_if_absent(&existing, session_id, &id, workspace)?;
        return Ok(existing);
    }
    let date = day.format("%Y-%m-%d").to_string();
    let root = sessions_root(workspace);
    ensure_owner_dir(&crate::state_root::workspace_state_dir(workspace))?;
    ensure_owner_dir(&root)?;
    let date_dir = root.join(&date);
    ensure_owner_dir(&date_dir)?;
    let dir = date_dir.join(&id);
    if std::fs::symlink_metadata(&dir).is_ok() {
        bail!("session folder path is already present: {}", dir.display());
    }
    ensure_owner_dir(&dir)?;
    write_session_json(&dir, session_id, &id, workspace)?;
    Ok(dir)
}

/// Startup placement.
///
/// A fresh id gets a date folder. An existing folder is reused. A legacy
/// effect log without a folder is left alone.
pub fn prepare_session_home(workspace: &Path, session_id: &str) -> Result<Option<PathBuf>> {
    crate::state_root::verify_override_intact()?;
    if crate::state_root::workspace_state_dir(workspace) == workspace.join(".aster") {
        crate::git::exclude_aster_state(workspace)?;
    }
    if let Some(existing) = find_session_dir(workspace, session_id)? {
        write_session_json_if_absent(
            &existing,
            session_id,
            &folder_component(session_id)?,
            workspace,
        )?;
        return Ok(Some(existing));
    }
    if legacy_effect_log_exists(workspace, session_id) {
        return Ok(None);
    }
    Ok(Some(ensure_session_dir(workspace, session_id)?))
}

/// Persist an explicit launch surface without changing legacy unmarked sessions.
pub fn prepare_session_home_with_kind(
    workspace: &Path,
    session_id: &str,
    kind: SessionKind,
) -> Result<Option<PathBuf>> {
    let Some(dir) = prepare_session_home(workspace, session_id)? else {
        return Ok(None);
    };
    let marker = dir.join("session.json");
    let mut body: serde_json::Value = serde_json::from_slice(
        &std::fs::read(&marker).with_context(|| format!("read {}", marker.display()))?,
    )?;
    let Some(fields) = body.as_object_mut() else {
        bail!("invalid session marker: {}", marker.display());
    };
    if let Some(existing) = fields.get("sessionKind") {
        let existing: SessionKind = SessionKind::deserialize(existing)?;
        if existing != kind {
            bail!("session kind conflicts with the existing marker");
        }
    } else {
        fields.insert("sessionKind".into(), serde_json::to_value(kind)?);
        write_session_marker(&dir, &body)?;
    }
    Ok(Some(dir))
}

pub fn find_session_dir(workspace: &Path, session_id: &str) -> Result<Option<PathBuf>> {
    let id = folder_component(session_id)?;
    let root = sessions_root(workspace);
    let meta = match std::fs::symlink_metadata(&root) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if meta.file_type().is_symlink() {
        bail!("refusing to follow a symlink at {}", root.display());
    }
    if !meta.is_dir() {
        bail!("{} is not a directory", root.display());
    }
    let mut matches = Vec::new();
    for entry in std::fs::read_dir(&root).with_context(|| format!("read {}", root.display()))? {
        let entry = entry?;
        let file_type = entry.file_type()?;
        if file_type.is_symlink() || !file_type.is_dir() {
            continue;
        }
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if NaiveDate::parse_from_str(name, "%Y-%m-%d").is_err() {
            continue;
        }
        let candidate = entry.path().join(&id);
        let Ok(meta) = std::fs::symlink_metadata(&candidate) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.is_dir() {
            continue;
        }
        matches.push(candidate);
    }
    matches.sort();
    Ok(matches.into_iter().next())
}

pub fn legacy_effect_log_exists(workspace: &Path, session_id: &str) -> bool {
    let Ok(id) = folder_component(session_id) else {
        return false;
    };
    let path = legacy_effect_log_dir(workspace).join(format!("{id}.jsonl"));
    match std::fs::symlink_metadata(&path) {
        Ok(meta) => meta.file_type().is_file(),
        Err(_) => false,
    }
}

/// Directory `FileLog` opens for this session.
///
/// A prepared session folder wins. Otherwise the legacy flat directory is
/// used, including for sessions that already have a log there.
pub fn effect_log_dir(workspace: &Path, session_id: &str) -> PathBuf {
    if let Ok(Some(dir)) = find_session_dir(workspace, session_id) {
        let marker = dir.join("session.json");
        if std::fs::symlink_metadata(&marker).is_ok_and(|meta| meta.file_type().is_file()) {
            return dir;
        }
    }
    legacy_effect_log_dir(workspace)
}

/// Directory a `task` or `skill` child run writes its own fact log to.
///
/// Each child gets its own directory because the log's writer lock is per
/// directory, and a parallel fan-out must not contend on one lock.
pub(crate) fn child_effect_log_dir(workspace: &Path, child_id: &str) -> Result<PathBuf> {
    crate::state_root::verify_override_intact()?;
    let id = folder_component(child_id)?;
    let root = crate::state_root::workspace_state_dir(workspace).join("child-runs");
    ensure_owner_dir(&crate::state_root::workspace_state_dir(workspace))?;
    ensure_owner_dir(&root)?;
    Ok(root.join(id))
}

pub fn legacy_effect_log_dir(workspace: &Path) -> PathBuf {
    crate::state_root::workspace_state_dir(workspace).join("effect-log")
}

/// Directory under a session/effect folder that holds durable image bytes.
pub fn session_images_dir(effect_dir: &Path) -> PathBuf {
    effect_dir.join("images")
}

/// Content-addressed image written beside the effect log (never into the fact JSON).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PersistedSessionImage {
    pub media_type: String,
    /// Path relative to the effect/session directory, e.g. `images/<sha256>.png`.
    pub path: String,
    pub sha256: String,
    pub byte_len: usize,
}

/// Persist image bytes under `effect_dir/images/` keyed by SHA-256. Idempotent.
pub fn persist_session_image(
    effect_dir: &Path,
    bytes: &[u8],
    media_type: &str,
) -> Result<PersistedSessionImage> {
    if bytes.is_empty() {
        bail!("image must contain at least 1 byte");
    }
    if bytes.len() > crate::llm::MAX_ATTACHMENT_BYTES {
        bail!(
            "attachment exceeds the {}-byte limit",
            crate::llm::MAX_ATTACHMENT_BYTES
        );
    }
    if !media_type.starts_with("image/") {
        bail!("image MIME type must be an image/* type");
    }
    use sha2::{Digest, Sha256};
    let sha256 = format!("{:x}", Sha256::digest(bytes));
    let ext = match media_type {
        "image/png" => "png",
        "image/jpeg" => "jpg",
        "image/gif" => "gif",
        "image/webp" => "webp",
        _ => "bin",
    };
    let relative = format!("images/{sha256}.{ext}");
    let images = session_images_dir(effect_dir);
    ensure_owner_dir(effect_dir)?;
    ensure_owner_dir(&images)?;
    let absolute = effect_dir.join(&relative);
    if std::fs::symlink_metadata(&absolute).is_err() {
        let temporary = images.join(format!(".{sha256}.{ext}.tmp"));
        std::fs::write(&temporary, bytes)
            .with_context(|| format!("write {}", temporary.display()))?;
        set_mode(&temporary, 0o600)?;
        std::fs::rename(&temporary, &absolute)
            .with_context(|| format!("rename {}", absolute.display()))?;
    }
    Ok(PersistedSessionImage {
        media_type: media_type.to_owned(),
        path: relative,
        sha256,
        byte_len: bytes.len(),
    })
}

/// Load a previously persisted relative image path. Refuses path escape.
pub fn load_session_image(effect_dir: &Path, relative: &str) -> Result<Vec<u8>> {
    let relative = relative.trim();
    if relative.is_empty()
        || relative.contains('\0')
        || relative.contains("..")
        || std::path::Path::new(relative).is_absolute()
        || !relative.starts_with("images/")
    {
        bail!("refusing image path outside session images/: {relative}");
    }
    let absolute = effect_dir.join(relative);
    let meta = std::fs::symlink_metadata(&absolute)
        .with_context(|| format!("stat {}", absolute.display()))?;
    if meta.file_type().is_symlink() {
        bail!("refusing to follow a symlink at {}", absolute.display());
    }
    if !meta.is_file() {
        bail!("{} is not a file", absolute.display());
    }
    if meta.len() > crate::llm::MAX_ATTACHMENT_BYTES as u64 {
        bail!(
            "attachment exceeds the {}-byte limit",
            crate::llm::MAX_ATTACHMENT_BYTES
        );
    }
    let bytes = std::fs::read(&absolute).with_context(|| format!("read {}", absolute.display()))?;
    if bytes.is_empty() || bytes.len() > crate::llm::MAX_ATTACHMENT_BYTES {
        bail!(
            "attachment exceeds the {}-byte limit",
            crate::llm::MAX_ATTACHMENT_BYTES
        );
    }
    Ok(bytes)
}

fn folder_component(session_id: &str) -> Result<String> {
    let component = crate::fact_control::thread_for_session(session_id);
    if component.is_empty()
        || component == "."
        || component == ".."
        || component.contains('/')
        || component.contains('\\')
        || component.contains('\0')
    {
        bail!("session id cannot name a session folder");
    }
    Ok(component)
}

fn ensure_owner_dir(path: &Path) -> Result<()> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => {
            bail!("refusing to follow a symlink at {}", path.display());
        }
        Ok(meta) if meta.is_dir() => {
            // A pre-existing directory may have been created by an older
            // build or another tool at permissive defaults; tighten it
            // instead of silently keeping conversation state group-readable.
            crate::secure_state::restrict_state_dir(path)?;
            Ok(())
        }
        Ok(_) => bail!("{} is not a directory", path.display()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            match std::fs::create_dir(path) {
                Ok(()) => set_mode(path, 0o700)?,
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                    let meta = std::fs::symlink_metadata(path)?;
                    if meta.file_type().is_symlink() {
                        bail!("refusing to follow a symlink at {}", path.display());
                    }
                    if !meta.is_dir() {
                        bail!("{} is not a directory", path.display());
                    }
                }
                Err(error) => {
                    return Err(error).with_context(|| format!("create {}", path.display()));
                }
            }
            Ok(())
        }
        Err(error) => Err(error.into()),
    }
}

fn write_session_json_if_absent(
    dir: &Path,
    session_id: &str,
    folder_id: &str,
    workspace: &Path,
) -> Result<()> {
    let marker = dir.join("session.json");
    if std::fs::symlink_metadata(&marker).is_ok_and(|meta| meta.file_type().is_file()) {
        return Ok(());
    }
    if std::fs::symlink_metadata(&marker).is_ok() {
        bail!("refusing to replace {}", marker.display());
    }
    write_session_json(dir, session_id, folder_id, workspace)
}

fn write_session_json(
    dir: &Path,
    session_id: &str,
    folder_id: &str,
    workspace: &Path,
) -> Result<()> {
    let body = serde_json::json!({
        "schema": SESSION_FOLDER_SCHEMA,
        "id": session_id,
        "created_at": chrono::Local::now().to_rfc3339(),
        "workspace": workspace.display().to_string(),
        "effect_log": format!("{folder_id}.jsonl"),
    });
    write_session_marker(dir, &body)?;
    // A session with no facts yet still has the log the marker names.
    // Resume admission reads that file; a missing log is not an empty session.
    create_empty_effect_log(dir, folder_id)?;
    Ok(())
}

fn write_session_marker(dir: &Path, body: &serde_json::Value) -> Result<()> {
    let bytes = serde_json::to_vec_pretty(body)?;
    let temporary = dir.join(".session.json.tmp");
    std::fs::write(&temporary, bytes).with_context(|| format!("write {}", temporary.display()))?;
    set_mode(&temporary, 0o600)?;
    let marker = dir.join("session.json");
    std::fs::rename(&temporary, &marker).with_context(|| format!("rename {}", marker.display()))?;
    Ok(())
}

fn create_empty_effect_log(dir: &Path, folder_id: &str) -> Result<()> {
    let log = dir.join(format!("{folder_id}.jsonl"));
    match std::fs::symlink_metadata(&log) {
        Ok(meta) if meta.file_type().is_symlink() => {
            bail!("refusing to follow a symlink at {}", log.display());
        }
        Ok(_) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            std::fs::write(&log, b"").with_context(|| format!("write {}", log.display()))?;
            set_mode(&log, 0o600)?;
            Ok(())
        }
        Err(error) => Err(error.into()),
    }
}

#[cfg(unix)]
fn set_mode(path: &Path, mode: u32) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))?;
    Ok(())
}

#[cfg(not(unix))]
fn set_mode(_path: &Path, _mode: u32) -> Result<()> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use aster_effect::LogStore;

    #[test]
    fn persist_session_image_is_content_addressed_and_reloadable() {
        let root = tempfile::tempdir().unwrap();
        let png = [0x89_u8, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
        let first = persist_session_image(root.path(), &png, "image/png").unwrap();
        let second = persist_session_image(root.path(), &png, "image/png").unwrap();
        assert_eq!(first, second);
        assert_eq!(first.path, format!("images/{}.png", first.sha256));
        assert_eq!(load_session_image(root.path(), &first.path).unwrap(), png);
        assert!(load_session_image(root.path(), "../escape.png").is_err());
    }

    const ID: &str = "11111111-1111-4111-8111-111111111111";

    fn day(year: i32, month: u32, day: u32) -> NaiveDate {
        NaiveDate::from_ymd_opt(year, month, day).unwrap()
    }

    #[test]
    fn a_session_lands_in_the_local_date_folder() {
        let workspace = tempfile::tempdir().unwrap();
        let before = chrono::Local::now().date_naive();
        let dir = ensure_session_dir(workspace.path(), ID).unwrap();
        let after = chrono::Local::now().date_naive();
        let date_name = dir
            .parent()
            .and_then(|path| path.file_name())
            .and_then(|name| name.to_str())
            .unwrap();
        let before = before.format("%Y-%m-%d").to_string();
        let after = after.format("%Y-%m-%d").to_string();
        assert!(date_name == before || date_name == after);
        assert!(dir.starts_with(sessions_root(workspace.path())));
        assert_eq!(dir.file_name().and_then(|name| name.to_str()), Some(ID));
        let marker = std::fs::read_to_string(dir.join("session.json")).unwrap();
        let value: serde_json::Value = serde_json::from_str(&marker).unwrap();
        assert_eq!(value["schema"], SESSION_FOLDER_SCHEMA);
        assert_eq!(value["id"], ID);
        assert_eq!(value["effect_log"], format!("{ID}.jsonl"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let dir_mode = std::fs::symlink_metadata(&dir)
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            let file_mode = std::fs::symlink_metadata(dir.join("session.json"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(dir_mode, 0o700);
            assert_eq!(file_mode, 0o600);
            let log_mode = std::fs::symlink_metadata(dir.join(format!("{ID}.jsonl")))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(log_mode, 0o600);
        }
        assert_eq!(std::fs::read(dir.join(format!("{ID}.jsonl"))).unwrap(), b"");
    }

    #[test]
    fn resume_keeps_the_original_date() {
        let workspace = tempfile::tempdir().unwrap();
        let created = ensure_session_dir_on(workspace.path(), ID, day(2026, 10, 4)).unwrap();
        let again = ensure_session_dir_on(workspace.path(), ID, day(2026, 10, 5)).unwrap();
        assert_eq!(created, again);
        assert!(!sessions_root(workspace.path()).join("2026-10-05").exists());
        let home = prepare_session_home(workspace.path(), ID).unwrap().unwrap();
        assert_eq!(home, created);
    }

    #[test]
    fn the_effect_log_is_stored_in_the_session_folder() {
        let workspace = tempfile::tempdir().unwrap();
        let dir = ensure_session_dir_on(workspace.path(), ID, day(2026, 10, 4)).unwrap();
        let log = aster_effect::FileLog::open(effect_log_dir(workspace.path(), ID)).unwrap();
        log.append(
            ID,
            &[aster_effect::NewFact {
                kind: "user.message".into(),
                key: "m".into(),
                payload: serde_json::json!({ "text": "hello" }),
            }],
            None,
        )
        .unwrap();
        assert!(dir.join(format!("{ID}.jsonl")).is_file());
        assert!(!legacy_effect_log_dir(workspace.path())
            .join(format!("{ID}.jsonl"))
            .exists());
        let facts = crate::fact_control::read_workspace_facts(workspace.path(), ID).unwrap();
        assert_eq!(facts.len(), 1);
        assert_eq!(facts[0].payload["text"], "hello");
    }

    #[test]
    fn a_legacy_effect_log_stays_in_place() {
        let workspace = tempfile::tempdir().unwrap();
        let id = "legacy-session";
        let legacy = legacy_effect_log_dir(workspace.path());
        std::fs::create_dir_all(&legacy).unwrap();
        std::fs::write(legacy.join(format!("{id}.jsonl")), "{}\n").unwrap();
        assert!(prepare_session_home(workspace.path(), id)
            .unwrap()
            .is_none());
        assert!(!sessions_root(workspace.path()).exists());
        assert_eq!(effect_log_dir(workspace.path(), id), legacy);
    }

    #[test]
    fn git_stash_untracked_preserves_the_active_session_log() {
        let workspace = tempfile::tempdir().unwrap();
        let git = |args: &[&str]| {
            let output = std::process::Command::new("git")
                .args(args)
                .current_dir(workspace.path())
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "git {args:?}: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        };
        git(&["init", "--quiet"]);
        std::fs::write(workspace.path().join("README.md"), "base\n").unwrap();
        git(&["add", "README.md"]);
        git(&[
            "-c",
            "user.name=Aster Test",
            "-c",
            "user.email=aster@example.invalid",
            "commit",
            "--quiet",
            "-m",
            "base",
        ]);

        let home = prepare_session_home(workspace.path(), ID)
            .unwrap()
            .expect("new session folder");
        let log = aster_effect::FileLog::open(&home).unwrap();
        let fact = |key: &str| aster_effect::NewFact {
            kind: "user.message".into(),
            key: key.into(),
            payload: serde_json::json!({}),
        };
        log.append(ID, &[fact("before-stash")], None).unwrap();
        std::fs::write(workspace.path().join("notes.txt"), "stash me\n").unwrap();

        git(&["stash", "push", "--include-untracked", "-m", "update"]);

        assert!(!workspace.path().join("notes.txt").exists());
        assert!(home.join(format!("{ID}.jsonl")).is_file());
        log.append(ID, &[fact("after-stash")], None).unwrap();
        assert_eq!(log.read(ID).unwrap().len(), 2);
    }

    #[test]
    fn dotdot_cannot_name_a_session_folder() {
        let workspace = tempfile::tempdir().unwrap();
        let error = ensure_session_dir(workspace.path(), "..").unwrap_err();
        assert!(error.to_string().contains("session folder"));
        assert!(!workspace.path().join("session.json").exists());
    }

    #[cfg(unix)]
    #[test]
    fn a_symlinked_sessions_root_is_refused() {
        let workspace = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let aster = workspace.path().join(".aster");
        std::fs::create_dir(&aster).unwrap();
        std::os::unix::fs::symlink(outside.path(), aster.join("sessions")).unwrap();
        let error = ensure_session_dir(workspace.path(), ID).unwrap_err();
        assert!(error.to_string().contains("symlink"));
        assert!(std::fs::read_dir(outside.path()).unwrap().next().is_none());
    }
}
