//! Append-only session-store write-ahead log (KRN-6 / STORE-WAL1).
//!
//! The file adapter records an intent before replacing a session snapshot and
//! a commit after the atomic replace succeeds. Reopen recovers by sealing any
//! intent whose durable snapshot already matches, so a crash between rename
//! and commit acknowledgement cannot lose the generation or invent a second
//! one. The log never stores session plaintext payloads — only digests and
//! identities.

use crate::content_digest::{digest_json, validate_digest};
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::fs::{self, File, OpenOptions};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

pub const SESSION_STORE_WAL_ENTRY_SCHEMA_V1: &str = "aster.code.session-store-wal-entry.v1";
const SESSION_STORE_WAL_DIGEST_DOMAIN: &str = "aster.code.session-store-wal-entry.identity.v1";
const SESSION_STORE_SNAPSHOT_DIGEST_DOMAIN: &str = "aster.code.session-store-snapshot.identity.v1";
/// Pre-rename schema retained so 0.1.8 session stores copied into 0.1.9+ still open.
const LEGACY_SESSION_STORE_WAL_ENTRY_SCHEMA_V1: &str = "a3s.code.session-store-wal-entry.v1";
const LEGACY_SESSION_STORE_WAL_DIGEST_DOMAIN: &str = "a3s.code.session-store-wal-entry.identity.v1";
const LEGACY_SESSION_STORE_SNAPSHOT_DIGEST_DOMAIN: &str =
    "a3s.code.session-store-snapshot.identity.v1";

fn wal_digest_domain(schema: &str) -> Result<&'static str> {
    match schema {
        SESSION_STORE_WAL_ENTRY_SCHEMA_V1 => Ok(SESSION_STORE_WAL_DIGEST_DOMAIN),
        LEGACY_SESSION_STORE_WAL_ENTRY_SCHEMA_V1 => Ok(LEGACY_SESSION_STORE_WAL_DIGEST_DOMAIN),
        _ => bail!("session store WAL schema is unsupported"),
    }
}

/// Lifecycle phase of one WAL record for a session snapshot commit.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionStoreWalPhaseV1 {
    Intent,
    Committed,
}

/// One append-only WAL record for a FileSessionStore snapshot commit.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SessionStoreWalEntryV1 {
    pub schema: String,
    pub sequence: u64,
    pub session_id: String,
    pub snapshot_digest: String,
    pub phase: SessionStoreWalPhaseV1,
    pub recorded_at_ms: u64,
    pub entry_digest: String,
}

impl SessionStoreWalEntryV1 {
    pub fn new(
        sequence: u64,
        session_id: impl Into<String>,
        snapshot_digest: impl Into<String>,
        phase: SessionStoreWalPhaseV1,
        recorded_at_ms: u64,
    ) -> Result<Self> {
        let mut entry = Self {
            schema: SESSION_STORE_WAL_ENTRY_SCHEMA_V1.to_owned(),
            sequence,
            session_id: session_id.into(),
            snapshot_digest: snapshot_digest.into(),
            phase,
            recorded_at_ms,
            entry_digest: String::new(),
        };
        entry.validate_without_digest()?;
        entry.entry_digest = entry.expected_digest()?;
        Ok(entry)
    }

    pub fn validate(&self) -> Result<()> {
        self.validate_without_digest()?;
        validate_digest(&self.entry_digest)
            .map_err(|_| anyhow::anyhow!("session store WAL entryDigest is invalid"))?;
        if self.entry_digest != self.expected_digest()? {
            bail!("session store WAL entryDigest does not match contents");
        }
        Ok(())
    }

    fn validate_without_digest(&self) -> Result<()> {
        let _ = wal_digest_domain(&self.schema)?;
        if self.sequence == 0 {
            bail!("session store WAL sequence must be one-based");
        }
        if self.session_id.is_empty()
            || self.session_id.contains('\0')
            || self.session_id.contains(['\r', '\n'])
        {
            bail!("session store WAL sessionId is invalid");
        }
        validate_digest(&self.snapshot_digest)
            .map_err(|_| anyhow::anyhow!("session store WAL snapshotDigest is invalid"))?;
        Ok(())
    }

    fn expected_digest(&self) -> Result<String> {
        #[derive(Serialize)]
        struct Identity<'a> {
            schema: &'a str,
            sequence: u64,
            session_id: &'a str,
            snapshot_digest: &'a str,
            phase: SessionStoreWalPhaseV1,
            recorded_at_ms: u64,
        }
        digest_json(
            wal_digest_domain(&self.schema)?,
            &Identity {
                schema: &self.schema,
                sequence: self.sequence,
                session_id: &self.session_id,
                snapshot_digest: &self.snapshot_digest,
                phase: self.phase,
                recorded_at_ms: self.recorded_at_ms,
            },
        )
        .context("failed to digest session store WAL entry")
    }
}

/// Digest a complete session snapshot for WAL identity fencing.
pub fn snapshot_content_digest<T: Serialize>(snapshot: &T) -> Result<String> {
    digest_json(SESSION_STORE_SNAPSHOT_DIGEST_DOMAIN, snapshot)
        .context("failed to digest session snapshot for WAL")
}

/// True when `expected` matches the current or legacy snapshot digest domain.
pub fn snapshot_content_digest_matches<T: Serialize>(snapshot: &T, expected: &str) -> Result<bool> {
    if snapshot_content_digest(snapshot)? == expected {
        return Ok(true);
    }
    Ok(digest_json(LEGACY_SESSION_STORE_SNAPSHOT_DIGEST_DOMAIN, snapshot)? == expected)
}
/// Durable append-only JSONL WAL under a FileSessionStore root.
pub struct FileSessionStoreWal {
    root: PathBuf,
    path: PathBuf,
}

impl FileSessionStoreWal {
    pub fn new(store_root: impl AsRef<Path>) -> Self {
        let root = store_root.as_ref().to_path_buf();
        Self {
            path: root.join("v1").join("wal").join("session-store.ndjson"),
            root,
        }
    }

    /// A symlink whose resolved path leaves this store is not the WAL.
    fn refuse_leave(&self) -> Result<()> {
        let root = std::fs::canonicalize(&self.root)
            .with_context(|| format!("Failed to resolve session store: {}", self.root.display()))?;
        let relative = self
            .path
            .strip_prefix(&self.root)
            .unwrap_or(self.path.as_path());
        let mut current = root.clone();
        for component in relative.components() {
            let Component::Normal(name) = component else {
                bail!("session store WAL path must stay inside the store");
            };
            current.push(name);
            match std::fs::symlink_metadata(&current) {
                Ok(metadata) if metadata.file_type().is_symlink() => {
                    let canonical = std::fs::canonicalize(&current).with_context(|| {
                        format!(
                            "refusing to follow a symbolic link in {}",
                            current.display()
                        )
                    })?;
                    if !canonical.starts_with(&root) {
                        bail!(
                            "session store WAL is a symbolic link outside the store: {}",
                            current.display()
                        );
                    }
                }
                Ok(_) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => break,
                Err(error) => bail!("failed to inspect session store WAL path: {error}"),
            }
        }
        Ok(())
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Load every validated entry and return the next one-based sequence.
    pub async fn load_entries(&self) -> Result<(Vec<SessionStoreWalEntryV1>, u64)> {
        self.load_entries_inner(false).await
    }

    /// Load validated entries, truncating a torn trailing line at EOF (from a
    /// crash mid-append) before returning the next one-based sequence. Mid-file
    /// corruption and sequence conflicts remain strictly fail-closed.
    /// Callers must hold the cross-process WAL file lock.
    pub async fn load_entries_repairing_torn_tail(
        &self,
    ) -> Result<(Vec<SessionStoreWalEntryV1>, u64)> {
        self.load_entries_inner(true).await
    }

    async fn load_entries_inner(
        &self,
        repair_torn_tail: bool,
    ) -> Result<(Vec<SessionStoreWalEntryV1>, u64)> {
        self.refuse_leave()?;
        if !self.path.exists() {
            return Ok((Vec::new(), 1));
        }
        let file = File::open(&self.path).await.with_context(|| {
            format!("Failed to open session store WAL: {}", self.path.display())
        })?;
        let file_len = file
            .metadata()
            .await
            .with_context(|| {
                format!(
                    "Failed to inspect session store WAL metadata: {}",
                    self.path.display()
                )
            })?
            .len();
        let mut reader = BufReader::new(file);
        let mut entries = Vec::new();
        // Sequence may appear twice only as Intent → Committed for the *same*
        // session. Cross-session reuse (concurrent writers) fails closed.
        let mut seen_sequences: BTreeMap<u64, (SessionStoreWalPhaseV1, String)> = BTreeMap::new();
        let mut valid_bytes: u64 = 0;
        let mut offset: u64 = 0;
        let mut raw = Vec::new();
        let mut truncate_to: Option<u64> = None;

        loop {
            raw.clear();
            let bytes_read = reader.read_until(b'\n', &mut raw).await?;
            if bytes_read == 0 {
                break;
            }
            let line_start = offset;
            offset += bytes_read as u64;
            let at_eof = offset >= file_len;
            let has_newline = raw.last() == Some(&b'\n');

            if !has_newline && repair_torn_tail {
                tracing::warn!(
                    wal = %self.path.display(),
                    valid_bytes = line_start,
                    dropped_bytes = file_len.saturating_sub(line_start),
                    "truncating torn trailing line without newline in session store WAL"
                );
                truncate_to = Some(line_start);
                break;
            }

            let line = match std::str::from_utf8(&raw) {
                Ok(text) => text,
                Err(error) if repair_torn_tail && at_eof => {
                    tracing::warn!(
                        wal = %self.path.display(),
                        valid_bytes = line_start,
                        %error,
                        "truncating torn non-UTF-8 trailing line in session store WAL"
                    );
                    truncate_to = Some(line_start);
                    break;
                }
                Err(error) => {
                    return Err(error).with_context(|| {
                        format!(
                            "Failed to decode UTF-8 session store WAL line in {}",
                            self.path.display()
                        )
                    });
                }
            };
            if line.trim().is_empty() {
                valid_bytes = offset;
                continue;
            }
            let entry: SessionStoreWalEntryV1 = match serde_json::from_str(line) {
                Ok(entry) => entry,
                Err(error) if repair_torn_tail && at_eof => {
                    tracing::warn!(
                        wal = %self.path.display(),
                        valid_bytes = line_start,
                        %error,
                        "truncating torn trailing JSON line in session store WAL"
                    );
                    truncate_to = Some(line_start);
                    break;
                }
                Err(error) => {
                    return Err(error).with_context(|| {
                        format!(
                            "Failed to decode session store WAL line in {}",
                            self.path.display()
                        )
                    });
                }
            };
            entry.validate()?;
            if let Some((previous_phase, previous_session)) =
                seen_sequences.insert(entry.sequence, (entry.phase, entry.session_id.clone()))
            {
                let allowed = matches!(previous_phase, SessionStoreWalPhaseV1::Intent)
                    && matches!(entry.phase, SessionStoreWalPhaseV1::Committed)
                    && previous_session == entry.session_id;
                if !allowed {
                    bail!(
                        "session store WAL sequence {} conflicts with a retained entry",
                        entry.sequence
                    );
                }
            }
            entries.push(entry);
            valid_bytes = offset;
        }
        drop(reader);
        if let Some(target_len) = truncate_to {
            let file = OpenOptions::new()
                .write(true)
                .open(&self.path)
                .await
                .with_context(|| {
                    format!(
                        "Failed to open session store WAL for torn-tail repair: {}",
                        self.path.display()
                    )
                })?;
            file.set_len(target_len).await.with_context(|| {
                format!(
                    "Failed to truncate torn tail in session store WAL: {}",
                    self.path.display()
                )
            })?;
            file.sync_data().await.with_context(|| {
                format!(
                    "Failed to sync repaired session store WAL: {}",
                    self.path.display()
                )
            })?;
        }
        let _ = valid_bytes;
        let next = entries
            .iter()
            .map(|entry| entry.sequence)
            .max()
            .map(|max| max + 1)
            .unwrap_or(1);
        Ok((entries, next))
    }

    /// Whether an open/load error is the fail-closed duplicate-sequence case.
    pub fn is_sequence_conflict(error: &anyhow::Error) -> bool {
        error.chain().any(|cause| {
            cause
                .to_string()
                .contains("conflicts with a retained entry")
        })
    }

    /// Rename a corrupt WAL aside so a fresh log can be opened. Session
    /// snapshots under `v1/sessions/` are left untouched.
    pub async fn quarantine_corrupt(&self) -> Result<PathBuf> {
        self.refuse_leave()?;
        if !self.path.exists() {
            bail!(
                "session store WAL does not exist at {} so nothing to quarantine",
                self.path.display()
            );
        }
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|duration| duration.as_secs())
            .unwrap_or(0);
        let dest = self
            .path
            .with_file_name(format!("session-store.ndjson.corrupt.{stamp}"));
        fs::rename(&self.path, &dest).await.with_context(|| {
            format!(
                "Failed to quarantine session store WAL {} -> {}",
                self.path.display(),
                dest.display()
            )
        })?;
        Ok(dest)
    }

    /// Append one validated entry with a data sync so reopen can observe it.
    pub async fn append(&self, entry: &SessionStoreWalEntryV1) -> Result<()> {
        entry.validate()?;
        self.refuse_leave()?;
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent)
                .await
                .with_context(|| format!("Failed to create WAL directory: {}", parent.display()))?;
        }
        let mut encoded = serde_json::to_vec(entry).context("Failed to encode WAL entry")?;
        encoded.push(b'\n');
        let mut file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
            .await
            .with_context(|| format!("Failed to open WAL for append: {}", self.path.display()))?;
        file.write_all(&encoded)
            .await
            .with_context(|| format!("Failed to append WAL entry to {}", self.path.display()))?;
        file.sync_all()
            .await
            .with_context(|| format!("Failed to sync WAL entry to {}", self.path.display()))?;
        Ok(())
    }

    /// Seal open intents whose durable snapshot already matches.
    ///
    /// `snapshot_digest_for` returns the digest of the currently durable
    /// snapshot for a session, if any. Matching intents are acknowledged with
    /// a Committed record so crash recovery does not leave a generation
    /// half-published.
    pub async fn recover<F, Fut>(&self, mut snapshot_digest_for: F) -> Result<u64>
    where
        F: FnMut(&str) -> Fut,
        Fut: std::future::Future<Output = Result<Option<String>>>,
    {
        let (entries, mut next_sequence) = self.load_entries().await?;
        let mut open_intents: BTreeMap<u64, SessionStoreWalEntryV1> = BTreeMap::new();
        for entry in entries {
            match entry.phase {
                SessionStoreWalPhaseV1::Intent => {
                    open_intents.insert(entry.sequence, entry);
                }
                SessionStoreWalPhaseV1::Committed => {
                    open_intents.remove(&entry.sequence);
                }
            }
        }
        for (_, intent) in open_intents {
            let Some(current) = snapshot_digest_for(&intent.session_id).await? else {
                continue;
            };
            if current != intent.snapshot_digest {
                continue;
            }
            let committed = SessionStoreWalEntryV1::new(
                intent.sequence,
                intent.session_id,
                intent.snapshot_digest,
                SessionStoreWalPhaseV1::Committed,
                intent.recorded_at_ms.saturating_add(1),
            )?;
            self.append(&committed).await?;
            next_sequence = next_sequence.max(committed.sequence + 1);
        }
        Ok(next_sequence)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn digest(ch: char) -> String {
        format!("sha256:{}", ch.to_string().repeat(64))
    }

    #[test]
    fn wal_entry_is_digest_bound_and_rejects_zero_sequence() {
        let entry = SessionStoreWalEntryV1::new(
            1,
            "session-1",
            digest('a'),
            SessionStoreWalPhaseV1::Intent,
            10,
        )
        .unwrap();
        entry.validate().unwrap();
        assert!(SessionStoreWalEntryV1::new(
            0,
            "session-1",
            digest('a'),
            SessionStoreWalPhaseV1::Intent,
            10,
        )
        .is_err());
    }

    #[test]
    fn legacy_a3s_wal_schema_validates_with_legacy_digest_domain() {
        let mut entry = SessionStoreWalEntryV1 {
            schema: LEGACY_SESSION_STORE_WAL_ENTRY_SCHEMA_V1.to_owned(),
            sequence: 1,
            session_id: "session-1".into(),
            snapshot_digest: digest('a'),
            phase: SessionStoreWalPhaseV1::Committed,
            recorded_at_ms: 10,
            entry_digest: String::new(),
        };
        entry.entry_digest = entry.expected_digest().unwrap();
        entry.validate().unwrap();

        entry.schema = "foreign.code.session-store-wal-entry.v1".into();
        assert!(entry
            .validate()
            .unwrap_err()
            .to_string()
            .contains("unsupported"));
    }

    #[test]
    fn snapshot_digest_matches_accepts_legacy_a3s_domain() {
        #[derive(Serialize)]
        struct Snap {
            session_id: &'static str,
        }
        let snap = Snap {
            session_id: "session-1",
        };
        let current = snapshot_content_digest(&snap).unwrap();
        let legacy = digest_json(LEGACY_SESSION_STORE_SNAPSHOT_DIGEST_DOMAIN, &snap).unwrap();
        assert!(snapshot_content_digest_matches(&snap, &current).unwrap());
        assert!(snapshot_content_digest_matches(&snap, &legacy).unwrap());
        assert!(!snapshot_content_digest_matches(&snap, &digest('z')).unwrap());
    }

    #[tokio::test]
    async fn wal_repairs_torn_trailing_line_while_failing_closed_on_midfile_corruption() {
        let dir = tempfile::tempdir().unwrap();
        let wal = FileSessionStoreWal::new(dir.path());
        let intent = SessionStoreWalEntryV1::new(
            1,
            "session-1",
            digest('a'),
            SessionStoreWalPhaseV1::Intent,
            10,
        )
        .unwrap();
        wal.append(&intent).await.unwrap();
        // Append a torn final line without trailing newline.
        let mut file = OpenOptions::new()
            .append(true)
            .open(wal.path())
            .await
            .unwrap();
        file.write_all(br#"{"schema":"aster.code.session-store-wal-entry.v1","seq"#)
            .await
            .unwrap();
        file.sync_all().await.unwrap();
        drop(file);

        let (entries, next) = wal.load_entries_repairing_torn_tail().await.unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(next, 2);
        // After truncation, strict load_entries succeeds cleanly.
        let (strict_entries, strict_next) = wal.load_entries().await.unwrap();
        assert_eq!(strict_entries.len(), 1);
        assert_eq!(strict_next, 2);

        // Mid-file corruption must still fail closed even when repairing torn tails.
        let committed = SessionStoreWalEntryV1::new(
            1,
            "session-1",
            digest('a'),
            SessionStoreWalPhaseV1::Committed,
            11,
        )
        .unwrap();
        let mut corrupt_mid = OpenOptions::new()
            .append(true)
            .open(wal.path())
            .await
            .unwrap();
        corrupt_mid.write_all(b"{corrupt-mid-line\n").await.unwrap();
        drop(corrupt_mid);
        wal.append(&committed).await.unwrap();
        assert!(wal.load_entries_repairing_torn_tail().await.is_err());
    }
}
