use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};

use cap_fs_ext::{DirExt, FollowSymlinks, MetadataExt, OpenOptionsFollowExt, OpenOptionsSyncExt};
use cap_std::fs::{Dir, File, Metadata, OpenOptions};

use crate::coding::tool_history::retained_result_payloads;
use crate::error::ActorError;
use crate::fact::{cut_log, parse_fact_json, Fact, LogCut, NewFact};

fn valid_thread(thread_id: &str) -> Result<(), ActorError> {
    let ok = !thread_id.is_empty()
        && thread_id.len() <= 128
        && thread_id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '_' | '.' | ':' | '-'));
    if ok {
        Ok(())
    } else {
        Err(ActorError::BadThreadId {
            thread_id: thread_id.to_string(),
        })
    }
}

fn same_payload(stored: &Fact, incoming: &NewFact) -> bool {
    stored.kind == incoming.kind && stored.payload == incoming.payload
}

fn prepare_append(
    current: &[Fact],
    incoming: &[NewFact],
    cause: Option<&str>,
) -> Result<Vec<Fact>, ActorError> {
    if incoming.is_empty() {
        return Ok(Vec::new());
    }
    if incoming
        .iter()
        .any(|item| item.kind.is_empty() || item.key.is_empty())
    {
        return Err(ActorError::Schema("type and key are required".into()));
    }
    let mut keys = HashSet::new();
    if let Some(duplicate) = incoming.iter().find(|item| !keys.insert(&item.key)) {
        return Err(ActorError::DuplicateFact {
            key: duplicate.key.clone(),
        });
    }
    let already = incoming.iter().all(|item| {
        current
            .iter()
            .any(|stored| stored.key == item.key && same_payload(stored, item))
    });
    if already {
        return Ok(Vec::new());
    }
    if let Some(conflict) = incoming
        .iter()
        .find(|item| current.iter().any(|stored| stored.key == item.key))
    {
        return Err(ActorError::DuplicateFact {
            key: conflict.key.clone(),
        });
    }
    let base_seq = current.last().map(|fact| fact.seq).unwrap_or(0);
    let mut added = Vec::with_capacity(incoming.len());
    for (index, item) in incoming.iter().enumerate() {
        let seq = u64::try_from(index)
            .ok()
            .and_then(|index| index.checked_add(1))
            .and_then(|offset| base_seq.checked_add(offset))
            .ok_or_else(|| ActorError::Schema("fact sequence overflow".into()))?;
        added.push(Fact {
            seq,
            kind: item.kind.clone(),
            key: item.key.clone(),
            cause: cause.map(str::to_string),
            payload: item.payload.clone(),
        });
    }
    Ok(added)
}

pub trait LogStore: Send + Sync {
    fn read(&self, thread_id: &str) -> Result<Vec<Fact>, ActorError>;
    fn append(
        &self,
        thread_id: &str,
        facts: &[NewFact],
        cause: Option<&str>,
    ) -> Result<Vec<Fact>, ActorError>;
}

#[derive(Default)]
pub struct MemoryLog {
    threads: Mutex<HashMap<String, Vec<Fact>>>,
}

impl MemoryLog {
    pub fn new() -> Self {
        Self::default()
    }
}

impl LogStore for MemoryLog {
    fn read(&self, thread_id: &str) -> Result<Vec<Fact>, ActorError> {
        valid_thread(thread_id)?;
        let threads = self
            .threads
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        Ok(threads.get(thread_id).cloned().unwrap_or_default())
    }

    fn append(
        &self,
        thread_id: &str,
        facts: &[NewFact],
        cause: Option<&str>,
    ) -> Result<Vec<Fact>, ActorError> {
        valid_thread(thread_id)?;
        let mut threads = self
            .threads
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        let current = threads.get(thread_id).map_or(&[][..], Vec::as_slice);
        let added = prepare_append(current, facts, cause)?;
        let stored = threads.entry(thread_id.to_string()).or_default();
        stored.extend(added);
        Ok(stored.clone())
    }
}

pub struct FileLog {
    dir: Dir,
    root_path: Option<PathBuf>,
    root_dev_ino: (u64, u64),
    lock: Arc<Mutex<()>>,
    writer: Arc<Mutex<Weak<fencing::LockedLogFile>>>,
    owner_epochs: Arc<Mutex<HashMap<String, u64>>>,
    pinned_epoch: Option<(String, u64)>,
}

impl std::fmt::Debug for FileLog {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FileLog").finish_non_exhaustive()
    }
}

mod fencing;
pub use fencing::{FileLogRunOwnerFence, FileLogWriterFence};

const MAX_LOG_BYTES: u64 = 16 * 1024 * 1024;
/// Trigger a compaction while there is still room to write its anchor.
pub(crate) const DEFAULT_COMPACT_AFTER_PRUNABLE_BYTES: u64 = MAX_LOG_BYTES * 3 / 4;
const MAX_LOG_FACTS: usize = 100_000;
/// Largest single JSONL record (one fact line, without its newline). Three
/// quarters of the 16 MiB file cap: still leaves room for sibling facts and a
/// mid-file oversized refuse test, while staying above common core tool /
/// attachment payloads that land as one fact. Reads and writes share the bound
/// so nothing Aster appends is later unreadable.
pub const MAX_RECORD_BYTES: usize = 12 * 1024 * 1024;
const RECORD_LIMIT: &str = "fact log record exceeded its byte limit";

struct OpenedLog {
    file: File,
    metadata: Metadata,
    facts: Vec<Fact>,
    needs_separator: bool,
}

/// A cut plus the committed byte length of the log it describes. `byte_len`
/// is the exact on-disk prefix a reader may trust; it lives beside `LogCut`
/// so the cut that core compares keeps its shape.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LogFreeze {
    pub cut: LogCut,
    pub byte_len: u64,
}

impl FileLog {
    /// Ambient constructor for a caller-owned location. The caller owns the
    /// parent path's authority. Hosts resolving untrusted workspace components
    /// must instead pass their already validated handle to `from_directory`.
    pub fn open(dir: impl AsRef<Path>) -> Result<Self, ActorError> {
        let path = std::path::absolute(dir).map_err(storage_error)?;
        match fs::symlink_metadata(&path) {
            Ok(metadata) if !metadata.is_dir() || metadata.is_symlink() => {
                return Err(storage_error("fact log root must be a directory"));
            }
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                fs::create_dir_all(&path).map_err(storage_error)?;
            }
            Err(error) => return Err(storage_error(error)),
        }
        let name = path
            .file_name()
            .ok_or_else(|| storage_error("fact log root needs a directory name"))?;
        let parent = path
            .parent()
            .ok_or_else(|| storage_error("fact log root needs a parent"))?;
        let parent =
            Dir::open_ambient_dir(parent, cap_std::ambient_authority()).map_err(storage_error)?;
        let mut log = Self::from_directory(parent.open_dir_nofollow(name).map_err(storage_error)?)?;
        log.root_path = Some(path);
        Ok(log)
    }

    /// Bind all operations to an already authorized directory handle. This
    /// activation constructor does not create a directory or resolve an
    /// ambient path. It tightens permissions through the handle on Unix.
    pub fn from_directory(dir: Dir) -> Result<Self, ActorError> {
        let metadata = dir.dir_metadata().map_err(storage_error)?;
        if !metadata.is_dir() {
            return Err(storage_error("fact log root must be a directory"));
        }
        restrict_directory_permissions(&dir, &metadata)?;
        let root_dev_ino = (metadata.dev(), metadata.ino());
        Ok(Self {
            dir,
            root_path: None,
            root_dev_ino,
            lock: Arc::new(Mutex::new(())),
            writer: Arc::new(Mutex::new(Weak::new())),
            owner_epochs: Arc::new(Mutex::new(HashMap::new())),
            pinned_epoch: None,
        })
    }

    /// Return the current monotonic owner epoch for `thread_id` in this log handle.
    pub fn owner_epoch(&self, thread_id: &str) -> u64 {
        self.owner_epochs
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .get(thread_id)
            .copied()
            .unwrap_or(0)
    }

    /// Advance and return the monotonic owner epoch for `thread_id`, immediately
    /// fencing any older epoch-pinned handle against further writes.
    pub fn advance_owner_epoch(&self, thread_id: &str) -> u64 {
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        let mut epochs = self
            .owner_epochs
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        let next = epochs
            .get(thread_id)
            .copied()
            .unwrap_or(0)
            .saturating_add(1);
        epochs.insert(thread_id.to_owned(), next);
        next
    }

    /// Create a clone of this handle whose writes to `thread_id` fail closed
    /// with [`ActorError::StaleOwnerEpoch`] once [`Self::advance_owner_epoch`]
    /// advances past `epoch`.
    pub fn with_owner_epoch(
        &self,
        thread_id: impl Into<String>,
        epoch: u64,
    ) -> Result<Self, ActorError> {
        let dir = self.dir.try_clone().map_err(storage_error)?;
        Ok(Self {
            dir,
            root_path: self.root_path.clone(),
            root_dev_ino: self.root_dev_ino,
            lock: Arc::clone(&self.lock),
            writer: Arc::clone(&self.writer),
            owner_epochs: Arc::clone(&self.owner_epochs),
            pinned_epoch: Some((thread_id.into(), epoch)),
        })
    }

    /// Create a clone sharing the same in-process log authority without a Run-scoped
    /// owner-epoch pin. Used only for session-owned background subagents that
    /// intentionally outlive the Run that spawned them.
    pub fn without_owner_epoch(&self) -> Result<Self, ActorError> {
        let dir = self.dir.try_clone().map_err(storage_error)?;
        Ok(Self {
            dir,
            root_path: self.root_path.clone(),
            root_dev_ino: self.root_dev_ino,
            lock: Arc::clone(&self.lock),
            writer: Arc::clone(&self.writer),
            owner_epochs: Arc::clone(&self.owner_epochs),
            pinned_epoch: None,
        })
    }

    /// True when both handles share the same underlying in-process log authority.
    pub fn same_log_instance(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.owner_epochs, &other.owner_epochs)
    }

    /// True when this handle is unpinned or still matches the active epoch for `thread_id`.
    pub fn is_current_owner_epoch(&self, thread_id: &str) -> bool {
        match &self.pinned_epoch {
            Some((pinned, expected)) if pinned == thread_id => {
                self.owner_epoch(thread_id) == *expected
            }
            _ => true,
        }
    }

    fn check_owner_epoch(&self, thread_id: &str) -> Result<(), ActorError> {
        if let Some((pinned, expected)) = &self.pinned_epoch {
            if pinned == thread_id {
                let active = self.owner_epoch(thread_id);
                if active != *expected {
                    return Err(ActorError::StaleOwnerEpoch {
                        actual: *expected,
                        active,
                    });
                }
            }
        }
        Ok(())
    }

    pub(super) fn ensure_dir_live(&self) -> Result<(), ActorError> {
        let metadata = self.dir.dir_metadata().map_err(|error| {
            fact_store_unavailable(format!("inspect fact log directory: {error}"))
        })?;
        #[cfg(unix)]
        if metadata.nlink() == 0 {
            return Err(fact_store_unavailable(
                "fact log directory was removed or unlinked",
            ));
        }
        #[cfg(not(unix))]
        let _ = metadata;
        // On APFS (macOS), an unlinked directory fd still reports st_nlink >= 2.
        // When opened via ambient `FileLog::open`, verify the path still resolves
        // to the same directory inode so deleted or replaced state roots fail
        // closed on reads as well as writes.
        if let Some(root_path) = &self.root_path {
            let current = fs::symlink_metadata(root_path).map_err(|error| {
                fact_store_unavailable(format!(
                    "fact log directory {} is unavailable: {error}",
                    root_path.display()
                ))
            })?;
            if !current.is_dir() || current.file_type().is_symlink() {
                return Err(fact_store_unavailable(format!(
                    "fact log directory {} is no longer a real directory",
                    root_path.display()
                )));
            }
            // On Windows the volume serial and file index require an open handle.
            #[cfg(windows)]
            let current = Dir::open_ambient_dir(root_path, cap_std::ambient_authority())
                .and_then(|dir| dir.dir_metadata())
                .map_err(|error| {
                    fact_store_unavailable(format!(
                        "inspect fact log directory {}: {error}",
                        root_path.display()
                    ))
                })?;
            if (current.dev(), current.ino()) != self.root_dev_ino {
                return Err(fact_store_unavailable(format!(
                    "fact log directory {} was replaced after open",
                    root_path.display()
                )));
            }
        }
        Ok(())
    }

    pub(super) fn storage_or_missing_store(&self, error: io::Error) -> ActorError {
        if error.kind() == io::ErrorKind::NotFound {
            if let Err(unavailable) = self.ensure_dir_live() {
                return unavailable;
            }
        }
        storage_error(error)
    }

    fn name(thread_id: &str) -> String {
        format!("{thread_id}.jsonl")
    }

    fn tmp_name(thread_id: &str) -> String {
        static REWRITES: AtomicU64 = AtomicU64::new(0);
        let n = REWRITES.fetch_add(1, Ordering::Relaxed);
        format!("{thread_id}.jsonl.tmp-{}-{n}", std::process::id())
    }

    fn read_opened(
        &self,
        thread_id: &str,
        writable: bool,
    ) -> Result<Option<OpenedLog>, ActorError> {
        let name = Self::name(thread_id);
        let before = match self.dir.symlink_metadata(&name) {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(storage_error(error)),
        };
        // A writer-less FIFO blocks the open itself. Refuse before opening;
        // nonblocking/no-follow options also cover replacement after this gate.
        validate_regular(&before)?;
        let mut opened = self.open_regular(&name, writable)?;
        same_generation("jsonl", "open", &before, &opened.metadata)?;
        let expected_len = opened.metadata.len();
        let mut reader = BufReader::new((&opened.file).take(expected_len + 1));
        let mut bytes_read = 0;
        let mut record = Vec::new();
        let mut keys = HashSet::new();
        loop {
            record.clear();
            // A maximum-size record can end in CRLF.
            let count = reader
                .by_ref()
                .take((MAX_RECORD_BYTES + 2) as u64)
                .read_until(b'\n', &mut record)
                .map_err(storage_error)?;
            bytes_read += count as u64;
            if count == 0 || bytes_read > expected_len {
                break;
            }
            let terminated = record.strip_suffix(b"\n");
            opened.needs_separator = terminated.is_none();
            let line = terminated
                .map(|line| line.strip_suffix(b"\r").unwrap_or(line))
                .unwrap_or(&record);
            if line.is_empty() {
                return Err(storage_error("fact log contains an empty line"));
            }
            if opened.facts.len() == MAX_LOG_FACTS {
                return Err(storage_error("fact log fact-count limit exceeded"));
            }
            // Refuse the whole read; a mid-file record is never skipped.
            if line.len() > MAX_RECORD_BYTES {
                return Err(storage_error(RECORD_LIMIT));
            }
            let fact = parse_fact_json(std::str::from_utf8(line).map_err(storage_error)?)?;
            if fact.seq != opened.facts.len() as u64 + 1 || !keys.insert(fact.key.clone()) {
                return Err(storage_error("invalid fact log sequence or duplicate key"));
            }
            opened.facts.push(fact);
        }
        same_generation(
            "jsonl",
            "read",
            &opened.metadata,
            &opened.file.metadata().map_err(storage_error)?,
        )?;
        if bytes_read != expected_len {
            return Err(storage_error(format!(
                "fact log byte count changed: resource=jsonl phase=read expected={} read={}",
                opened.metadata.len(),
                bytes_read
            )));
        }
        Ok(Some(opened))
    }

    fn open_regular(&self, name: &str, writable: bool) -> Result<OpenedLog, ActorError> {
        let mut options = OpenOptions::new();
        options
            .read(true)
            .append(writable)
            .follow(FollowSymlinks::No)
            .nonblock(true);
        let file = self.dir.open_with(name, &options).map_err(storage_error)?;
        let metadata = file.metadata().map_err(storage_error)?;
        validate_regular(&metadata)?;
        Ok(OpenedLog {
            file,
            metadata,
            facts: Vec::new(),
            needs_separator: false,
        })
    }

    fn check_current(&self, thread_id: &str, opened: &OpenedLog) -> Result<(), ActorError> {
        let current = self
            .dir
            .symlink_metadata(Self::name(thread_id))
            .map_err(|error| self.storage_or_missing_store(error))?;
        same_generation("jsonl", "before_write", &opened.metadata, &current)
    }

    fn create_new(&self, name: &str) -> Result<File, ActorError> {
        self.ensure_dir_live()?;
        let mut options = OpenOptions::new();
        options
            .read(true)
            .append(true)
            .create_new(true)
            .follow(FollowSymlinks::No)
            .nonblock(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        self.dir.open_with(name, &options).map_err(|error| {
            if error.kind() == io::ErrorKind::NotFound {
                fact_store_unavailable(format!(
                    "fact log directory unavailable during create: {error}"
                ))
            } else {
                storage_error(error)
            }
        })
    }

    /// Read facts and freeze the log in one open (cut + committed byte length).
    /// Refuses (like `read`) on a corrupt, truncated or oversized log. An
    /// absent thread freezes as the empty cut at zero bytes.
    pub fn read_freeze(&self, thread_id: &str) -> Result<(Vec<Fact>, LogFreeze), ActorError> {
        valid_thread(thread_id)?;
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        self.ensure_dir_live()?;
        let _writer = self.existing_writer_fence()?;
        let (facts, byte_len) = match self.read_opened(thread_id, false)? {
            Some(opened) => (opened.facts, opened.metadata.len()),
            None => (Vec::new(), 0),
        };
        let freeze = LogFreeze {
            cut: cut_log(&facts),
            byte_len,
        };
        Ok((facts, freeze))
    }

    /// Freeze the log as read now: its `LogCut` and committed byte length.
    pub fn freeze(&self, thread_id: &str) -> Result<LogFreeze, ActorError> {
        Ok(self.read_freeze(thread_id)?.1)
    }

    /// Discard every fact after `seq`, keeping the retained prefix.
    ///
    /// The retained prefix is written to a sibling scratch file, flushed, and
    /// atomically renamed over the thread's log, so a crash leaves either the
    /// complete old log or the complete truncated one — never a partial line.
    /// A parse failure or an absent thread removes nothing. Returns how many
    /// facts were removed; a cut at or beyond the last seq removes nothing and
    /// leaves the file untouched, so repeating a cut is free.
    pub fn truncate_after(&self, thread_id: &str, seq: u64) -> Result<usize, ActorError> {
        valid_thread(thread_id)?;
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        self.check_owner_epoch(thread_id)?;
        self.ensure_dir_live()?;
        match self.dir.symlink_metadata(Self::name(thread_id)) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(0),
            Err(error) => return Err(storage_error(error)),
            Ok(_) => {}
        }
        let _writer = self.prepare_writer_fence(thread_id)?;
        let Some(opened) = self.read_opened(thread_id, false)? else {
            return Ok(0);
        };
        let retained = opened.facts.partition_point(|fact| fact.seq <= seq);
        let removed = opened.facts.len() - retained;
        if removed == 0 {
            return Ok(0);
        }
        let prefix = &opened.facts[..retained];
        if prefix.iter().any(|fact| fact.kind == PRUNED_KIND)
            && !prefix.iter().any(|fact| fact.kind == ANCHOR_KIND)
        {
            return Err(storage_error(
                "cannot rewind into history already compacted away at the byte limit",
            ));
        }
        let bytes = encode_facts(&opened.facts[..retained], MAX_LOG_BYTES, false)?;
        let tmp = Self::tmp_name(thread_id);
        // Exclusive creation never truncates an attacker-planted scratch file.
        let mut file = self.create_new(&tmp)?;
        let rewrite = (|| {
            file.write_all(&bytes).map_err(storage_error)?;
            file.sync_all().map_err(storage_error)?;
            self.check_current(thread_id, &opened)?;
            self.dir
                .rename(&tmp, &self.dir, Self::name(thread_id))
                .map_err(|error| self.storage_or_missing_store(error))
        })();
        if rewrite.is_err() {
            let _ = self.dir.remove_file(&tmp);
        }
        rewrite?;
        Ok(removed)
    }

    #[cfg(test)]
    fn rewrite_compacted(
        &self,
        thread_id: &str,
        opened: &OpenedLog,
        retained: &[Fact],
    ) -> Result<(), ActorError> {
        let bytes = encode_facts(retained, MAX_LOG_BYTES, false)?;
        self.replace_log(thread_id, opened, &bytes)
    }

    /// Opt-in crash recovery for a `SIGKILL`-torn final JSONL line.
    ///
    /// Normal [`LogStore::read`] / [`LogStore::append`] remain strictly fail-closed.
    /// This helper truncates ONLY an incomplete trailing line after verifying that
    /// every preceding line parses as a valid, contiguous fact sequence; mid-file
    /// corruption or oversized records still fail closed without modifying disk.
    /// Returns `Ok(true)` if a torn tail was truncated, `Ok(false)` if the log was
    /// already clean or absent.
    pub fn recover_torn_tail(&self, thread_id: &str) -> Result<bool, ActorError> {
        valid_thread(thread_id)?;
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        self.check_owner_epoch(thread_id)?;
        self.ensure_dir_live()?;
        let _writer = self.try_writer_fence()?;
        let name = Self::name(thread_id);
        let before = match self.dir.symlink_metadata(&name) {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
            Err(error) => return Err(storage_error(error)),
        };
        validate_regular(&before)?;
        let opened = self.open_regular(&name, true)?;
        same_generation("jsonl", "recovery_open", &before, &opened.metadata)?;
        let mut raw = Vec::new();
        (&opened.file)
            .take(MAX_LOG_BYTES + 1)
            .read_to_end(&mut raw)
            .map_err(storage_error)?;
        same_generation(
            "jsonl",
            "recovery_read",
            &opened.metadata,
            &opened.file.metadata().map_err(storage_error)?,
        )?;
        if raw.len() as u64 > MAX_LOG_BYTES || raw.len() as u64 != opened.metadata.len() {
            return Err(storage_error(format!(
                "fact log byte count changed: resource=jsonl phase=recovery_read expected={} read={}",
                opened.metadata.len(), raw.len()
            )));
        }
        if raw.is_empty() {
            return Ok(false);
        }
        let validate_committed = |bytes: &[u8]| -> Result<(u64, HashSet<String>), ActorError> {
            let text = std::str::from_utf8(bytes).map_err(storage_error)?;
            let mut keys = HashSet::new();
            let mut count = 0u64;
            for line in text.lines() {
                if line.is_empty() {
                    return Err(storage_error("fact log contains an empty line"));
                }
                if count as usize == MAX_LOG_FACTS {
                    return Err(storage_error("fact log fact-count limit exceeded"));
                }
                if line.len() > MAX_RECORD_BYTES {
                    return Err(storage_error(RECORD_LIMIT));
                }
                let fact = parse_fact_json(line)?;
                count += 1;
                if fact.seq != count || !keys.insert(fact.key) {
                    return Err(storage_error("invalid fact log sequence or duplicate key"));
                }
            }
            Ok((count, keys))
        };
        // Only recover an incomplete final line (no trailing `\n` or trailing partial JSON).
        if raw.ends_with(b"\n") {
            validate_committed(&raw)?;
            return Ok(false);
        }
        let Some(last_nl) = raw.iter().rposition(|&b| b == b'\n') else {
            // Single line with zero preceding committed facts: keep if complete and valid.
            if let Ok(text) = std::str::from_utf8(&raw) {
                if !text.is_empty() && text.len() <= MAX_RECORD_BYTES {
                    if let Ok(fact) = parse_fact_json(text) {
                        if fact.seq == 1 {
                            return Ok(false);
                        }
                        return Err(storage_error("invalid fact log sequence or duplicate key"));
                    }
                }
            }
            self.replace_log(thread_id, &opened, b"")?;
            return Ok(true);
        };
        let prefix = &raw[..=last_nl];
        let tail = &raw[last_nl + 1..];
        let (count, keys) = validate_committed(prefix)?;
        if let Ok(tail_text) = std::str::from_utf8(tail) {
            if !tail_text.is_empty() && tail_text.len() <= MAX_RECORD_BYTES {
                if let Ok(fact) = parse_fact_json(tail_text) {
                    if fact.seq == count + 1 && !keys.contains(&fact.key) {
                        return Ok(false);
                    }
                    return Err(storage_error("invalid fact log sequence or duplicate key"));
                }
            }
        }
        self.replace_log(thread_id, &opened, prefix)?;
        Ok(true)
    }

    fn replace_log(
        &self,
        thread_id: &str,
        opened: &OpenedLog,
        bytes: &[u8],
    ) -> Result<(), ActorError> {
        let tmp = Self::tmp_name(thread_id);
        let mut file = self.create_new(&tmp)?;
        let rewrite = (|| {
            file.write_all(bytes).map_err(storage_error)?;
            file.sync_all().map_err(storage_error)?;
            self.check_current(thread_id, opened)?;
            self.dir
                .rename(&tmp, &self.dir, Self::name(thread_id))
                .map_err(|error| self.storage_or_missing_store(error))
        })();
        if rewrite.is_err() {
            let _ = self.dir.remove_file(&tmp);
        }
        rewrite
    }

    /// Commit the compacted prefix and incoming facts in one replacement. A
    /// crash cannot expose tombstones without the anchor that covers them.
    fn make_room(
        &self,
        thread_id: &str,
        mut opened: OpenedLog,
        added: Vec<Fact>,
    ) -> Result<Vec<Fact>, ActorError> {
        let mut next = std::mem::take(&mut opened.facts);
        let previous_len = next.len();
        next.extend(added);
        let (previous, added) = next.split_at(previous_len);
        let full = |reason: &str| byte_limit_diagnostic(previous, added, reason);
        let retained = compacted_prefix(&next)?.ok_or_else(|| {
            full("no transcript covered by a compaction summary is left to prune")
        })?;
        let capacity_error = |error| {
            if is_byte_limit_error(&error) {
                full("pruning every summarized fact still leaves too little room")
            } else {
                error
            }
        };
        encode_facts(added, MAX_LOG_BYTES, false).map_err(capacity_error)?;
        let bytes = encode_facts(&retained, MAX_LOG_BYTES, false).map_err(capacity_error)?;
        self.replace_log(thread_id, &opened, &bytes)?;
        Ok(retained)
    }
}

impl LogStore for FileLog {
    fn read(&self, thread_id: &str) -> Result<Vec<Fact>, ActorError> {
        valid_thread(thread_id)?;
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        self.ensure_dir_live()?;
        let _writer = self.existing_writer_fence()?;
        Ok(self
            .read_opened(thread_id, false)?
            .map(|opened| opened.facts)
            .unwrap_or_default())
    }

    fn append(
        &self,
        thread_id: &str,
        facts: &[NewFact],
        cause: Option<&str>,
    ) -> Result<Vec<Fact>, ActorError> {
        valid_thread(thread_id)?;
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        self.check_owner_epoch(thread_id)?;
        self.ensure_dir_live()?;
        let _writer = self.prepare_writer_fence(thread_id)?;
        let opened = self.read_opened(thread_id, true)?;
        let current = opened
            .as_ref()
            .map_or(&[][..], |opened| opened.facts.as_slice());
        let added = prepare_append(current, facts, cause)?;
        if added.is_empty() {
            return Ok(opened.map_or_else(Vec::new, |opened| opened.facts));
        }
        if current.len() + added.len() > MAX_LOG_FACTS {
            return Err(storage_error("fact log fact-count limit exceeded"));
        }
        let length = opened.as_ref().map_or(0, |opened| opened.metadata.len());
        let needs_separator = opened.as_ref().is_some_and(|opened| opened.needs_separator);
        let bytes = match encode_facts(&added, MAX_LOG_BYTES - length, needs_separator) {
            Ok(bytes) => bytes,
            Err(error) if !is_byte_limit_error(&error) => return Err(error),
            Err(error) => {
                let Some(full) = opened else {
                    return Err(error);
                };
                return self.make_room(thread_id, full, added);
            }
        };
        let (mut file, mut committed) = match opened {
            Some(opened) => {
                self.check_current(thread_id, &opened)?;
                (opened.file, opened.facts)
            }
            None => (self.create_new(&Self::name(thread_id))?, Vec::new()),
        };
        // The exact handle used to read/validate is also the append handle.
        // A later path replacement can never redirect this write elsewhere.
        restrict_file_permissions(&file.try_clone().map_err(storage_error)?.into_std())?;
        file.write_all(&bytes).map_err(storage_error)?;
        file.sync_all().map_err(storage_error)?;
        committed.extend(added);
        Ok(committed)
    }
}

pub(crate) const ANCHOR_KIND: &str = "compaction.done";
pub(crate) const PRUNED_KIND: &str = "compaction.pruned";
const BYTE_LIMIT: &str = "fact log byte limit exceeded";

fn byte_limit_error(detail: impl Into<String>) -> ActorError {
    ActorError::FactLogByteLimit {
        detail: detail.into(),
    }
}

/// Transcript facts the coding fold replays only to rebuild what a compaction
/// summary already carries. `tool.prepared` holds a workspace baseline per
/// tool call, and every superseded summary repeats its kept tail, so these
/// dominate a long run. Evidence of other kinds is never pruned.
const SUMMARIZED_KINDS: [&str; 7] = [
    "user.message",
    "model.turn",
    "tool.prepared",
    "tool.result",
    "question.answered",
    "confirmation.answered",
    ANCHOR_KIND,
];

fn fact_workspace_child(fact: &Fact) -> Option<&str> {
    fact.payload
        .get("workspace_child")
        .and_then(serde_json::Value::as_str)
        .filter(|id| !id.is_empty())
}

fn result_workspace_children(fact: &Fact) -> Vec<&str> {
    if fact.kind != "tool.result" {
        return Vec::new();
    }
    fact.payload
        .get("receipt")
        .and_then(|receipt| receipt.get("effects"))
        .and_then(|effects| effects.get("unresolved_external_operations"))
        .and_then(serde_json::Value::as_array)
        .map(|ops| {
            ops.iter()
                .filter_map(serde_json::Value::as_str)
                .filter_map(|op| op.strip_prefix("workspace-child:"))
                .filter(|id| !id.is_empty())
                .collect()
        })
        .unwrap_or_default()
}

fn result_binds_workspace_child(
    fact: &Fact,
    live_children: &std::collections::HashSet<&str>,
) -> bool {
    !live_children.is_empty()
        && result_workspace_children(fact)
            .into_iter()
            .any(|id| live_children.contains(id))
}

/// Indices strictly before `anchor` that must survive pruning because a post-anchor
/// `background.output` (`exited`) or `subagent.settled` references their workspace child.
fn protected_pre_anchor_indices(
    facts: &[Fact],
    anchor: usize,
    live_children: &std::collections::HashSet<&str>,
) -> std::collections::HashSet<usize> {
    let mut protected = std::collections::HashSet::new();
    if live_children.is_empty() {
        return protected;
    }
    let mut active_turn_start = None;
    for (index, fact) in facts[..anchor].iter().enumerate() {
        if fact.kind == "model.turn" {
            active_turn_start = Some(index);
        } else if matches!(
            fact.kind.as_str(),
            "user.message" | "compaction.done" | "turn.complete" | "turn.yielded"
        ) {
            active_turn_start = None;
        }
        if result_binds_workspace_child(fact, live_children) {
            if let Some(turn_start) = active_turn_start {
                for keep in turn_start..=index {
                    protected.insert(keep);
                }
            } else {
                protected.insert(index);
            }
        }
    }
    protected
}

pub(crate) fn is_summarized_fact_kind(kind: &str) -> bool {
    SUMMARIZED_KINDS.contains(&kind)
}

pub(crate) fn fact_json_len(fact: &Fact) -> usize {
    json_len(fact)
}

/// Replace the facts covered by the latest compaction summary with tombstones.
/// Seq, key and cause stay in place. The coding fold restores counters from
/// the anchor and model replay uses the bindings on retained result tombstones.
fn compacted_prefix(facts: &[Fact]) -> Result<Option<Vec<Fact>>, ActorError> {
    let Some(anchor) = facts.iter().rposition(|fact| fact.kind == ANCHOR_KIND) else {
        return Ok(None);
    };
    let mut retained_results = retained_result_payloads(&facts[..=anchor])?;
    let pre_anchor_settled: std::collections::HashSet<&str> = facts[..anchor]
        .iter()
        .filter(|fact| {
            (fact.kind == "background.output" && fact.payload["event"] == "exited")
                || fact.kind == "subagent.settled"
        })
        .filter_map(fact_workspace_child)
        .collect();
    let mut live_post_anchor_children: std::collections::HashSet<&str> = facts[anchor..]
        .iter()
        .filter(|fact| {
            (fact.kind == "background.output" && fact.payload["event"] == "exited")
                || fact.kind == "subagent.settled"
        })
        .filter_map(fact_workspace_child)
        .collect();
    // Also protect pre-anchor background children that are still live (no exit
    // or settlement fact anywhere before `anchor`) so their later settlement
    // never trips `background-terminal-unbound`.
    for fact in &facts[..anchor] {
        for child_id in result_workspace_children(fact) {
            if !pre_anchor_settled.contains(child_id) {
                live_post_anchor_children.insert(child_id);
            }
        }
    }
    let protected = protected_pre_anchor_indices(facts, anchor, &live_post_anchor_children);
    let mut pruned = false;
    let retained = facts
        .iter()
        .enumerate()
        .map(|(index, fact)| {
            let prunable_background =
                matches!(fact.kind.as_str(), "background.output" | "subagent.settled")
                    && fact_workspace_child(fact)
                        .is_none_or(|id| !live_post_anchor_children.contains(id));
            if index < anchor
                && !protected.contains(&index)
                && (is_summarized_fact_kind(&fact.kind)
                    || fact.kind == PRUNED_KIND
                    || prunable_background)
            {
                let payload = retained_results
                    .remove(&fact.seq)
                    .unwrap_or_else(|| serde_json::json!({}));
                if fact.kind != PRUNED_KIND || fact.payload != payload {
                    pruned = true;
                    return Fact {
                        seq: fact.seq,
                        kind: PRUNED_KIND.into(),
                        key: fact.key.clone(),
                        cause: fact.cause.clone(),
                        payload,
                    };
                }
            }
            fact.clone()
        })
        .collect::<Vec<_>>();
    Ok(pruned.then_some(retained))
}

fn is_byte_limit_error(error: &ActorError) -> bool {
    matches!(error, ActorError::FactLogByteLimit { .. })
}

/// The log cannot take `added` even after pruning. Name what fills it so the
/// operator can tell a runaway producer from an uncompacted run.
fn json_len(value: &(impl serde::Serialize + ?Sized)) -> usize {
    struct Counter(usize);
    impl std::io::Write for Counter {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0 = self.0.saturating_add(buf.len());
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let mut counter = Counter(0);
    let _ = serde_json::to_writer(&mut counter, value);
    counter.0
}

fn byte_limit_diagnostic(facts: &[Fact], added: &[Fact], reason: &str) -> ActorError {
    let mut by_kind: HashMap<&str, u64> = HashMap::new();
    for fact in facts {
        let size = json_len(fact);
        *by_kind.entry(fact.kind.as_str()).or_default() += size as u64 + 1;
    }
    let largest = by_kind
        .iter()
        .max_by_key(|(kind, bytes)| (**bytes, std::cmp::Reverse(**kind)))
        .map(|(kind, bytes)| format!("{kind} {bytes} bytes"))
        .unwrap_or_else(|| "none".into());
    let added_bytes = encode_facts(added, u64::MAX, false).map(|bytes| bytes.len());
    byte_limit_error(format!(
        "{reason} (limit {MAX_LOG_BYTES} bytes, {} facts, appending {} facts / {} bytes, largest kind: {largest})",
        facts.len(),
        added.len(),
        added_bytes.unwrap_or(0),
    ))
}

fn validate_regular(metadata: &Metadata) -> Result<(), ActorError> {
    if !metadata.is_file() || metadata.nlink() != 1 {
        return Err(storage_error("fact log must be a single-link regular file"));
    }
    if metadata.len() > MAX_LOG_BYTES {
        return Err(byte_limit_error("log exceeds its byte limit"));
    }
    Ok(())
}

fn same_generation(
    resource: &'static str,
    phase: &'static str,
    before: &Metadata,
    after: &Metadata,
) -> Result<(), ActorError> {
    validate_regular(after)?;
    let mut changes = String::new();
    for (field, old, new) in [
        ("dev", before.dev(), after.dev()),
        ("ino", before.ino(), after.ino()),
        ("len", before.len(), after.len()),
    ] {
        if old != new {
            changes.push_str(&format!(" {field}={old}->{new}"));
        }
    }
    let old = before.modified().map_err(storage_error)?;
    let new = after.modified().map_err(storage_error)?;
    if old != new {
        changes.push_str(&format!(" mtime={old:?}->{new:?}"));
    }
    if !changes.is_empty() {
        return Err(storage_error(format!(
            "fact log changed during this operation: resource={resource} phase={phase}{changes}"
        )));
    }
    Ok(())
}

struct BoundedBuffer {
    bytes: Vec<u8>,
    remaining: u64,
}

impl Write for BoundedBuffer {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.len() as u64 > self.remaining {
            return Err(io::Error::other(BYTE_LIMIT));
        }
        self.bytes.extend_from_slice(bytes);
        self.remaining -= bytes.len() as u64;
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn encode_facts(facts: &[Fact], limit: u64, separator: bool) -> Result<Vec<u8>, ActorError> {
    let mut buffer = BoundedBuffer {
        bytes: Vec::new(),
        remaining: limit,
    };
    if separator {
        buffer.write_all(b"\n").map_err(encode_error)?;
    }
    for fact in facts {
        let before = buffer.bytes.len();
        serde_json::to_writer(&mut buffer, fact).map_err(encode_error)?;
        if buffer.bytes.len() - before > MAX_RECORD_BYTES {
            return Err(storage_error(RECORD_LIMIT));
        }
        buffer.write_all(b"\n").map_err(encode_error)?;
    }
    Ok(buffer.bytes)
}

fn storage_error(error: impl std::fmt::Display) -> ActorError {
    ActorError::Schema(error.to_string())
}

pub(super) fn fact_store_unavailable(detail: impl Into<String>) -> ActorError {
    ActorError::FactStoreUnavailable {
        detail: detail.into(),
    }
}

fn encode_error(error: impl std::fmt::Display) -> ActorError {
    let text = error.to_string();
    if text.contains(BYTE_LIMIT) {
        byte_limit_error("fact batch does not fit")
    } else {
        storage_error(text)
    }
}

fn restrict_file_permissions(file: &fs::File) -> Result<(), ActorError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if file.metadata().map_err(storage_error)?.permissions().mode() & 0o777 != 0o600 {
            file.set_permissions(fs::Permissions::from_mode(0o600))
                .map_err(storage_error)?;
        }
    }
    #[cfg(not(unix))]
    {
        let _ = file;
    }
    Ok(())
}

// Linux opens cap-std directories with O_PATH, where fchmod fails with EBADF;
// Dir::set_permissions changes the mode through a handle that allows it.
fn restrict_directory_permissions(dir: &Dir, metadata: &Metadata) -> Result<(), ActorError> {
    #[cfg(unix)]
    {
        use cap_std::fs::{Permissions, PermissionsExt};
        if metadata.permissions().mode() & 0o777 != 0o700 {
            dir.set_permissions(".", Permissions::from_mode(0o700))
                .map_err(storage_error)?;
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (dir, metadata);
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod permission_tests {
    use super::*;

    #[test]
    fn fact_log_state_is_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o755)).unwrap();
        let log_dir = root.path().join("effect-log");
        let log = FileLog::open(&log_dir).unwrap();
        log.append(
            "thread",
            &[NewFact {
                kind: "user.message".into(),
                key: "m-1".into(),
                payload: serde_json::json!({ "text": "hello" }),
            }],
            None,
        )
        .unwrap();
        assert_eq!(
            std::fs::metadata(&log_dir).unwrap().permissions().mode() & 0o777,
            0o700,
            "fact log directory must be owner-only"
        );
        let file = log_dir.join("thread.jsonl");
        assert!(file.is_file());
        assert_eq!(
            std::fs::metadata(&file).unwrap().permissions().mode() & 0o777,
            0o600,
            "fact log file must be owner-only"
        );
    }
}

#[cfg(test)]
#[path = "log_tests.rs"]
mod tests;

#[cfg(test)]
mod security_tests;
