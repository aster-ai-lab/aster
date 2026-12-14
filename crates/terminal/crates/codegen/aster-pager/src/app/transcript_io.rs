//! Bounded file output for transcripts generated on the UI thread.

use std::io::{self, Write};
use std::path::PathBuf;

use tokio::sync::{mpsc, oneshot};

use super::app_view::PendingTranscriptPager;

#[cfg(test)]
#[path = "transcript_io_tests.rs"]
mod tests;

const CHUNK_BYTES: usize = 256 * 1024;

enum WriteChunk {
    Text(String),
    Finish,
}

pub(crate) enum TranscriptOutput {
    Pager(PendingTranscriptPager),
    Exported(PathBuf),
    Empty,
}

pub(crate) struct TranscriptWriter {
    input: Option<mpsc::Sender<WriteChunk>>,
    result: oneshot::Receiver<io::Result<TranscriptOutput>>,
    sent_prefix: usize,
}

impl TranscriptWriter {
    pub(crate) fn new(ansi: bool, destination: Option<PathBuf>) -> io::Result<Self> {
        let (input, chunks) = mpsc::channel(4);
        let (finish, result) = oneshot::channel();
        std::thread::Builder::new()
            .name("aster-transcript".into())
            .spawn(move || {
                let _ = finish.send(write_file(chunks, ansi, destination));
            })?;
        Ok(Self {
            input: Some(input),
            result,
            sent_prefix: 0,
        })
    }

    /// Push at most one chunk without waiting on the file writer. The caller
    /// keeps pending text and tries again when the channel is full.
    pub(crate) fn advance(
        &mut self,
        text: &mut String,
        finished_rendering: bool,
    ) -> io::Result<Option<TranscriptOutput>> {
        match self.result.try_recv() {
            Ok(result) => return result.map(Some),
            Err(oneshot::error::TryRecvError::Closed) => {
                return Err(io::Error::other("transcript writer stopped"));
            }
            Err(oneshot::error::TryRecvError::Empty) => {}
        }
        let Some(input) = self.input.as_ref() else {
            return Ok(None);
        };
        let Ok(permit) = input.try_reserve() else {
            return Ok(None);
        };
        if text.is_empty() {
            if finished_rendering {
                permit.send(WriteChunk::Finish);
                self.input = None;
            }
            return Ok(None);
        }
        let mut end = (self.sent_prefix + CHUNK_BYTES).min(text.len());
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        permit.send(WriteChunk::Text(text[self.sent_prefix..end].to_owned()));
        self.sent_prefix = end;
        if end == text.len() {
            text.clear();
            self.sent_prefix = 0;
        }
        Ok(None)
    }
}

pub(crate) fn report_transcript_result(
    app: &mut super::app_view::AppView,
    owner: super::agent::AgentId,
    result: io::Result<TranscriptOutput>,
) {
    let message = match result {
        Ok(TranscriptOutput::Pager(pager)) => {
            app.pending_pager = Some(pager);
            return;
        }
        Ok(TranscriptOutput::Exported(path)) => {
            format!("Conversation exported to {}", path.display())
        }
        Ok(TranscriptOutput::Empty) => "No conversation transcript to view yet".to_owned(),
        Err(error) => format!("Failed to write transcript: {error}"),
    };
    if let Some(agent) = app.agents.get_mut(&owner) {
        agent
            .scrollback
            .push_block(crate::scrollback::block::RenderBlock::system(message));
    }
}

fn write_file(
    mut chunks: mpsc::Receiver<WriteChunk>,
    ansi: bool,
    destination: Option<PathBuf>,
) -> io::Result<TranscriptOutput> {
    let target = destination
        .as_ref()
        .map(|path| {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            aster_config::fs_atomic::resolve_atomic_destination(path)
        })
        .transpose()?;
    let mut builder = tempfile::Builder::new();
    builder
        .prefix("aster-transcript-")
        .suffix(if ansi { ".ansi" } else { ".md" });
    let mut file = if let Some(parent) = target.as_ref().and_then(|target| target.parent()) {
        builder.tempfile_in(parent)?
    } else {
        builder.tempfile()?
    };
    let mut written = 0;
    let mut trimmed_end = 0;
    loop {
        match chunks.blocking_recv() {
            Some(WriteChunk::Text(text)) => {
                file.write_all(text.as_bytes())?;
                let non_whitespace = text.trim_end().len() as u64;
                if non_whitespace > 0 {
                    trimmed_end = written + non_whitespace;
                }
                written += text.len() as u64;
            }
            Some(WriteChunk::Finish) => break,
            None => return Ok(TranscriptOutput::Empty),
        }
    }
    let length = if ansi { written } else { trimmed_end };
    if length == 0 {
        return Ok(TranscriptOutput::Empty);
    }
    if length != written {
        file.as_file_mut().set_len(length)?;
    }
    if let (Some(path), Some(target)) = (destination, target) {
        match std::fs::metadata(&target) {
            Ok(existing) => {
                std::fs::OpenOptions::new().write(true).open(&target)?;
                file.as_file().set_permissions(existing.permissions())?;
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        file.as_file().sync_all()?;
        file.persist(&target).map_err(|error| error.error)?;
        return Ok(TranscriptOutput::Exported(path));
    }
    Ok(TranscriptOutput::Pager(PendingTranscriptPager {
        file,
        ansi,
    }))
}
