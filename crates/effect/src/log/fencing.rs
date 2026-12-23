//! Original log resource fences. They carry no Goal, execution or permission state.

use super::{
    fact_store_unavailable, restrict_file_permissions, same_generation, storage_error,
    valid_thread, validate_regular, FileLog,
};
use crate::ActorError;
use cap_fs_ext::{FollowSymlinks, OpenOptionsFollowExt, OpenOptionsSyncExt};
use cap_std::fs::{Metadata, OpenOptions};
use std::fs::File;
use std::io;
use std::sync::{Arc, Mutex, Weak};

const WRITER_LOCK: &str = "writer.lock";

#[derive(Debug)]
pub(super) struct LockedLogFile {
    file: File,
    metadata: Metadata,
}

impl Drop for LockedLogFile {
    fn drop(&mut self) {
        // A child between fork and exec can retain the fd after our close.
        // Original Run retirement still checks its explicit fallible release.
        let _ = fs2::FileExt::unlock(&self.file);
    }
}

/// Holds original read/validate/append exclusion for this exact FileLog handle.
/// Nested operations on that handle reuse the same kernel lock.
#[derive(Debug)]
pub struct FileLogWriterFence {
    held: Option<Arc<LockedLogFile>>,
    cache: Arc<Mutex<Weak<LockedLogFile>>>,
}

impl FileLogWriterFence {
    pub fn is_for(&self, log: &FileLog) -> Result<bool, ActorError> {
        let current = log
            .writer
            .lock()
            .map_err(|_| storage_error("poisoned writer fence"))?;
        Ok(self
            .held
            .as_ref()
            .is_some_and(|held| Weak::ptr_eq(&current, &Arc::downgrade(held))))
    }
}

impl Drop for FileLogWriterFence {
    fn drop(&mut self) {
        // Close the final fd before another borrower can observe an expired Weak.
        let _cache = self
            .cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        drop(self.held.take());
    }
}

/// A resource retained by the existing Run owner; this is not an execution lease.
#[derive(Debug)]
pub struct FileLogRunOwnerFence {
    held: LockedLogFile,
}

impl FileLogRunOwnerFence {
    /// Original retirement must observe successful unlock before reporting readiness.
    pub fn release(&mut self) -> Result<(), ActorError> {
        fs2::FileExt::unlock(&self.held.file).map_err(storage_error)
    }
}

impl FileLog {
    /// Fail fast before a second instance can enter an original synchronous write.
    pub fn try_writer_fence(&self) -> Result<FileLogWriterFence, ActorError> {
        self.writer_fence(true)?
            .ok_or_else(|| storage_error("writer fence was not created"))
    }

    pub(super) fn existing_writer_fence(&self) -> Result<Option<FileLogWriterFence>, ActorError> {
        self.writer_fence(false)
    }

    pub(super) fn prepare_writer_fence(
        &self,
        thread_id: &str,
    ) -> Result<FileLogWriterFence, ActorError> {
        match self.dir.symlink_metadata(WRITER_LOCK) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                // Preserve the original corrupt-log refusal without creating state.
                self.read_opened(thread_id, false)?;
            }
            Err(error) => return Err(storage_error(error)),
            Ok(_) => {}
        }
        self.try_writer_fence()
    }

    fn writer_fence(&self, create: bool) -> Result<Option<FileLogWriterFence>, ActorError> {
        self.ensure_dir_live()?;
        let mut current = self
            .writer
            .lock()
            .map_err(|_| storage_error("poisoned writer fence"))?;
        let held = match current.upgrade() {
            Some(held) => held,
            None => {
                if !create {
                    match self.dir.symlink_metadata(WRITER_LOCK) {
                        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
                        Err(error) => return Err(self.storage_or_missing_store(error)),
                        Ok(_) => {}
                    }
                }
                let held = Arc::new(self.lock_file(WRITER_LOCK, create)?);
                *current = Arc::downgrade(&held);
                held
            }
        };
        same_generation(
            WRITER_LOCK,
            "reuse",
            &held.metadata,
            &self
                .dir
                .symlink_metadata(WRITER_LOCK)
                .map_err(|error| self.storage_or_missing_store(error))?,
        )?;
        Ok(Some(FileLogWriterFence {
            held: Some(held),
            cache: Arc::clone(&self.writer),
        }))
    }

    /// Pin one original logical thread through its existing RunAdmissionLease.
    pub fn try_run_owner(&self, thread_id: &str) -> Result<FileLogRunOwnerFence, ActorError> {
        valid_thread(thread_id)?;
        self.ensure_dir_live()?;
        Ok(FileLogRunOwnerFence {
            held: self.lock_file(&format!("run-owner-{thread_id}.lock"), true)?,
        })
    }

    fn lock_file(&self, name: &str, create: bool) -> Result<LockedLogFile, ActorError> {
        self.ensure_dir_live()?;
        let resource = if name == WRITER_LOCK {
            WRITER_LOCK
        } else {
            "run-owner.lock"
        };
        let before = match self.dir.symlink_metadata(name) {
            Ok(metadata) => {
                validate_lock_file(&metadata)?;
                Some(metadata)
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            Err(error) => return Err(self.storage_or_missing_store(error)),
        };
        let mut options = OpenOptions::new();
        options
            .read(true)
            .append(true)
            .create(create)
            .follow(FollowSymlinks::No)
            .nonblock(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let file = self.dir.open_with(name, &options).map_err(|error| {
            if create && error.kind() == io::ErrorKind::NotFound {
                fact_store_unavailable(format!(
                    "fact log directory unavailable during lock: {error}"
                ))
            } else {
                self.storage_or_missing_store(error)
            }
        })?;
        let metadata = file.metadata().map_err(storage_error)?;
        validate_lock_file(&metadata)?;
        if let Some(before) = before {
            same_generation(resource, "open", &before, &metadata)?;
        }
        let file = file.into_std();
        // Short bounded backoff rides over transient microsecond lock overlap
        // while preserving fail-closed `ActorError::LogBusy` when a fence is genuinely held.
        const LOCK_RETRY_BACKOFF_MS: [u64; 5] = [2, 5, 10, 20, 40];
        let mut attempt = 0;
        loop {
            match fs2::FileExt::try_lock_exclusive(&file) {
                Ok(()) => break,
                Err(error)
                    if error.raw_os_error() == fs2::lock_contended_error().raw_os_error() =>
                {
                    if let Some(&delay_ms) = LOCK_RETRY_BACKOFF_MS.get(attempt) {
                        attempt += 1;
                        std::thread::sleep(std::time::Duration::from_millis(delay_ms));
                        continue;
                    }
                    return Err(ActorError::LogBusy);
                }
                Err(error) => return Err(storage_error(error)),
            }
        }
        same_generation(
            resource,
            "acquire",
            &metadata,
            &self
                .dir
                .symlink_metadata(name)
                .map_err(|error| self.storage_or_missing_store(error))?,
        )?;
        // On macOS exFAT, chmod can reassign the synthetic inode of an empty
        // file. Only the lock owner may change permissions. Pin the resulting
        // identity from the locked descriptor, never from the directory entry.
        restrict_file_permissions(&file)?;
        let metadata = Metadata::from_file(&file).map_err(storage_error)?;
        validate_lock_file(&metadata)?;
        same_generation(
            resource,
            "after_permissions",
            &metadata,
            &self
                .dir
                .symlink_metadata(name)
                .map_err(|error| self.storage_or_missing_store(error))?,
        )?;
        Ok(LockedLogFile { file, metadata })
    }
}

fn validate_lock_file(metadata: &Metadata) -> Result<(), ActorError> {
    validate_regular(metadata)?;
    if metadata.len() != 0 {
        return Err(storage_error("fact log lock file must be empty"));
    }
    Ok(())
}

#[cfg(test)]
mod tests;
