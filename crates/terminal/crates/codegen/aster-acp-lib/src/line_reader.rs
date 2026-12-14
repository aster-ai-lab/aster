//! Cancel-safe line-buffered [`AsyncRead`] wrapper.
//!
//! `agent-client-protocol` v0.6's `handle_io` uses `select_biased!` with
//! `BufReader::read_line`. `read_line` is **not** cancel-safe: it internally
//! calls `consume()` on partial reads, so dropping the future mid-read loses
//! bytes and corrupts the stream.
//!
//! [`LineBufferedRead`] works around this by pre-reading complete `\n`-delimited
//! lines on a dedicated task and serving them through a channel. The `poll_read`
//! implementation only returns `Pending` *between* lines (when no buffered data
//! remains), so ACP's `BufReader::read_line` always finds `\n` without
//! suspending, and can never be cancelled mid-read by `select_biased!`.

use std::{
    future::Future,
    io,
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
};

use futures::{
    AsyncBufRead, AsyncBufReadExt as _, AsyncRead, SinkExt as _, StreamExt as _, channel::mpsc,
    io::BufReader,
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

mod line_limit;
use line_limit::{MAX_LINE_SIZE, frame_fits};

const BUFFERED_LINE_BYTES: usize = 2 * MAX_LINE_SIZE;

type PendingFilter = Pin<Box<dyn Future<Output = io::Result<()>> + Send>>;
type LineFilter = Box<dyn FnMut(&[u8]) -> LineAction + Send + Sync>;

enum LineAction {
    Pass,
    Consume,
    Wait(PendingFilter),
}

struct BufferedLine {
    bytes: Vec<u8>,
    _bytes_permit: OwnedSemaphorePermit,
}

/// An [`AsyncRead`] that only yields complete `\n`-delimited lines.
/// `poll_read` returns `Pending` only between lines, so `read_line` inside `select!` is cancel-safe.
pub struct LineBufferedRead {
    /// Buffered bytes from the current line being served.
    buf: Option<BufferedLine>,
    /// Read cursor within `buf`.
    pos: usize,
    /// Receives complete lines (or an IO error) from the reader task.
    rx: mpsc::Receiver<io::Result<BufferedLine>>,
    filter: Option<LineFilter>,
    pending_filter: Option<(PendingFilter, BufferedLine)>,
}

impl LineBufferedRead {
    /// Wrap an `AsyncRead` source, spawning the reader task via
    /// [`tokio::task::spawn_local`].
    pub fn spawn_local(source: impl AsyncRead + Unpin + 'static) -> Self {
        Self::new(source, |fut| {
            tokio::task::spawn_local(fut);
        })
    }

    /// Consume selected complete frames in the order seen by the RPC reader.
    /// Return true from `consume` for a frame already handled by the caller.
    pub fn spawn_local_filter(
        source: impl AsyncRead + Unpin + 'static,
        mut consume: impl FnMut(&[u8]) -> bool + Send + Sync + 'static,
    ) -> Self {
        let mut reader = Self::spawn_local(source);
        reader.filter = Some(Box::new(move |line| {
            if consume(line) {
                LineAction::Consume
            } else {
                LineAction::Pass
            }
        }));
        reader
    }

    /// Wait for capacity before consuming a filtered frame.
    ///
    /// A returned future owns the frame's processing. While it is pending,
    /// subsequent frames remain queued in wire order. `None` passes the frame
    /// through to the RPC reader.
    pub fn spawn_local_waiting_filter<F>(
        source: impl AsyncRead + Unpin + 'static,
        mut consume: impl FnMut(&[u8]) -> Option<F> + Send + Sync + 'static,
    ) -> Self
    where
        F: Future<Output = io::Result<()>> + Send + 'static,
    {
        let mut reader = Self::spawn_local(source);
        reader.filter = Some(Box::new(move |line| match consume(line) {
            Some(future) => LineAction::Wait(Box::pin(future)),
            None => LineAction::Pass,
        }));
        reader
    }

    /// Wrap an `AsyncRead` source with cancel-safe line buffering.
    /// A background task reads `\n`-delimited lines and feeds the returned reader.
    pub fn new(
        source: impl AsyncRead + Unpin + 'static,
        spawn: impl FnOnce(futures::future::LocalBoxFuture<'static, ()>),
    ) -> Self {
        let (mut tx, rx) = mpsc::channel(64);

        spawn(Box::pin(async move {
            let budget = Arc::new(Semaphore::new(BUFFERED_LINE_BYTES));
            let mut reader = BufReader::new(source);
            let mut line = Vec::new();
            loop {
                match read_line_capped(&mut reader, &mut line).await {
                    Ok(0) => break,
                    Ok(_) => {
                        let Ok(bytes_permit) =
                            budget.clone().acquire_many_owned(line.len() as u32).await
                        else {
                            break;
                        };
                        let buffered = BufferedLine {
                            bytes: std::mem::take(&mut line),
                            _bytes_permit: bytes_permit,
                        };
                        if tx.send(Ok(buffered)).await.is_err() {
                            break;
                        }
                    }
                    Err(e) => {
                        let _ = tx.send(Err(e)).await;
                        break;
                    }
                }
            }
        }));

        Self {
            buf: None,
            pos: 0,
            rx,
            filter: None,
            pending_filter: None,
        }
    }
}

impl AsyncRead for LineBufferedRead {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut [u8],
    ) -> Poll<io::Result<usize>> {
        if buf.is_empty() {
            return Poll::Ready(Ok(0));
        }
        let this = self.get_mut();

        // Serve remaining bytes from the current line.
        if let Some(line) = &this.buf {
            let avail = line.bytes.len() - this.pos;
            let n = avail.min(buf.len());
            let Some(dst) = buf.get_mut(..n) else {
                return Poll::Ready(Ok(0));
            };
            let Some(src) = line.bytes.get(this.pos..this.pos + n) else {
                return Poll::Ready(Ok(0));
            };
            dst.copy_from_slice(src);
            this.pos += n;
            if this.pos >= line.bytes.len() {
                this.buf = None;
                this.pos = 0;
            }
            return Poll::Ready(Ok(n));
        }

        // Filter at the consuming boundary. Running it in the pre-reader would
        // dispatch a notification ahead of earlier responses still in its queue.
        for _ in 0..32 {
            if let Some((pending, _line)) = &mut this.pending_filter {
                match pending.as_mut().poll(cx) {
                    Poll::Pending => return Poll::Pending,
                    Poll::Ready(result) => {
                        this.pending_filter = None;
                        result?;
                    }
                }
            }
            match this.rx.poll_next_unpin(cx) {
                Poll::Ready(Some(Ok(line))) => {
                    match this
                        .filter
                        .as_mut()
                        .map(|filter| filter(&line.bytes))
                        .unwrap_or(LineAction::Pass)
                    {
                        LineAction::Pass => {}
                        LineAction::Consume => continue,
                        LineAction::Wait(future) => {
                            this.pending_filter = Some((future, line));
                            continue;
                        }
                    }
                    let n = line.bytes.len().min(buf.len());
                    let Some(dst) = buf.get_mut(..n) else {
                        return Poll::Ready(Ok(0));
                    };
                    let Some(src) = line.bytes.get(..n) else {
                        return Poll::Ready(Ok(0));
                    };
                    dst.copy_from_slice(src);
                    if n < line.bytes.len() {
                        // Stash the remainder for subsequent poll_read calls.
                        this.buf = Some(line);
                        this.pos = n;
                    }
                    return Poll::Ready(Ok(n));
                }
                Poll::Ready(Some(Err(e))) => return Poll::Ready(Err(e)),
                Poll::Ready(None) => return Poll::Ready(Ok(0)),
                Poll::Pending => return Poll::Pending,
            }
        }
        // A burst of consumed frames must still yield to other bridge work.
        cx.waker().wake_by_ref();
        Poll::Pending
    }
}

/// Read a single `\n`-delimited line into `buf`, capped at [`MAX_LINE_SIZE`].
/// Check each chunk before extending the line buffer.
async fn read_line_capped(
    reader: &mut (impl AsyncBufRead + Unpin),
    buf: &mut Vec<u8>,
) -> io::Result<usize> {
    buf.clear();
    loop {
        let (consumed, done) = {
            let available = reader.fill_buf().await?;
            if available.is_empty() {
                return Ok(buf.len()); // EOF
            }
            let newline = available.iter().position(|&b| b == b'\n');
            let consumed = newline.map_or(available.len(), |pos| pos + 1);
            if !frame_fits(buf.len(), consumed) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("ACP message exceeds {MAX_LINE_SIZE} byte limit"),
                ));
            }
            let chunk = available.get(..consumed).ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidData, "invalid ACP frame byte range")
            })?;
            buf.extend_from_slice(chunk);
            (consumed, newline.is_some())
        };
        reader.consume_unpin(consumed);
        if done {
            return Ok(buf.len());
        }
    }
}

#[cfg(test)]
mod tests {
    use futures::{AsyncReadExt as _, io::Cursor};

    use super::*;

    /// Helper: run a test inside a tokio LocalSet so spawn_local works.
    fn run<F: Future<Output = ()>>(f: F) {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                tokio::task::LocalSet::new().run_until(f).await;
            });
    }

    #[test]
    fn single_line() {
        run(async {
            let source = Cursor::new(b"hello world\n");
            let mut reader = LineBufferedRead::spawn_local(source);
            let mut buf = Vec::new();
            reader.read_to_end(&mut buf).await.unwrap();
            assert_eq!(buf, b"hello world\n");
        });
    }

    #[test]
    fn filtered_frame_waits_for_the_preceding_frame_to_be_read() {
        run(async {
            use std::sync::{
                Arc,
                atomic::{AtomicBool, Ordering},
            };

            let filtered = Arc::new(AtomicBool::new(false));
            let seen = Arc::clone(&filtered);
            let source = Cursor::new(b"first\nnotify\nlast\n");
            let mut reader = LineBufferedRead::spawn_local_filter(source, move |line| {
                if line == b"notify\n" {
                    seen.store(true, Ordering::Relaxed);
                    true
                } else {
                    false
                }
            });

            let mut prefix = [0; 6];
            reader.read_exact(&mut prefix).await.unwrap();
            assert_eq!(&prefix, b"first\n");
            assert!(!filtered.load(Ordering::Relaxed));

            let mut suffix = Vec::new();
            reader.read_to_end(&mut suffix).await.unwrap();
            assert!(filtered.load(Ordering::Relaxed));
            assert_eq!(suffix, b"last\n");
        });
    }

    #[test]
    fn multiple_lines() {
        run(async {
            let source = Cursor::new(b"line1\nline2\nline3\n");
            let mut reader = LineBufferedRead::spawn_local(source);
            let mut buf = Vec::new();
            reader.read_to_end(&mut buf).await.unwrap();
            assert_eq!(buf, b"line1\nline2\nline3\n");
        });
    }

    #[test]
    fn eof_with_partial_line() {
        run(async {
            let source = Cursor::new(b"complete\nno trailing newline");
            let mut reader = LineBufferedRead::spawn_local(source);
            let mut buf = Vec::new();
            reader.read_to_end(&mut buf).await.unwrap();
            assert_eq!(buf, b"complete\nno trailing newline");
        });
    }

    #[test]
    fn empty_input() {
        run(async {
            let source = Cursor::new(b"");
            let mut reader = LineBufferedRead::spawn_local(source);
            let mut buf = Vec::new();
            reader.read_to_end(&mut buf).await.unwrap();
            assert!(buf.is_empty());
        });
    }

    #[test]
    fn large_line_within_limit() {
        run(async {
            // A line larger than BufReader's 8KB buffer but well under 64 MiB.
            let mut data = vec![b'x'; 100_000];
            data.push(b'\n');
            let source = Cursor::new(data.clone());
            let mut reader = LineBufferedRead::spawn_local(source);
            let mut buf = Vec::new();
            reader.read_to_end(&mut buf).await.unwrap();
            assert_eq!(buf, data);
        });
    }

    #[test]
    fn small_read_buffer() {
        run(async {
            // Verify poll_read correctly serves a line across multiple small reads.
            let source = Cursor::new(b"abcdef\n");
            let mut reader = LineBufferedRead::spawn_local(source);
            let mut small_buf = [0u8; 3];

            // First read: "abc"
            let n = reader.read(&mut small_buf).await.unwrap();
            assert_eq!(small_buf.get(..n), Some(b"abc".as_slice()));

            // Second read: "def"
            let n = reader.read(&mut small_buf).await.unwrap();
            assert_eq!(small_buf.get(..n), Some(b"def".as_slice()));

            // Third read: "\n"
            let n = reader.read(&mut small_buf).await.unwrap();
            assert_eq!(small_buf.get(..n), Some(b"\n".as_slice()));

            // EOF
            let n = reader.read(&mut small_buf).await.unwrap();
            assert_eq!(n, 0);
        });
    }
}
