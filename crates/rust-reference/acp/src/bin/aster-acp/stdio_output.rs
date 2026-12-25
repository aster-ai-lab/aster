use std::cell::RefCell;
use std::future::{poll_fn, Future};
use std::io;
use std::pin::Pin;
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use aster_acp_lib::RetryTransientWrite;
use tokio::io::AsyncWrite;
use tokio_util::compat::{FuturesAsyncWriteCompatExt, TokioAsyncWriteCompatExt};

#[cfg(unix)]
mod unix_pipe {
    use std::ffi::{c_int, c_void};
    use std::fs::File;
    use std::io;
    use std::os::fd::{AsRawFd, BorrowedFd, OwnedFd};
    use std::os::unix::fs::FileTypeExt as _;
    use std::pin::Pin;
    use std::task::{Context, Poll};

    use tokio::io::unix::AsyncFd;
    use tokio::io::{AsyncWrite, Interest};

    const STDOUT_FILENO: c_int = 1;
    const F_GETFL: c_int = 3;
    const F_SETFL: c_int = 4;

    #[cfg(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "dragonfly"
    ))]
    const O_NONBLOCK: Option<c_int> = Some(0x0004);

    #[cfg(all(
        target_os = "linux",
        any(
            target_arch = "x86_64",
            target_arch = "aarch64",
            target_arch = "x86",
            target_arch = "arm",
            target_arch = "riscv64"
        )
    ))]
    const O_NONBLOCK: Option<c_int> = Some(0x0800);

    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "openbsd",
        target_os = "netbsd",
        target_os = "dragonfly",
        all(
            target_os = "linux",
            any(
                target_arch = "x86_64",
                target_arch = "aarch64",
                target_arch = "x86",
                target_arch = "arm",
                target_arch = "riscv64"
            )
        )
    )))]
    const O_NONBLOCK: Option<c_int> = None;

    extern "C" {
        fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
        fn write(fd: c_int, buf: *const c_void, count: usize) -> isize;
        #[cfg(test)]
        pub(super) fn pipe(fds: *mut c_int) -> c_int;
    }

    /// Non-blocking `AsyncFd` wrapper over a Unix pipe fd.
    ///
    /// Eliminates `tokio::io::Stdout`'s `Blocking` pool buffering (which can
    /// silently truncate frames >65,536 B on cancellation and disarm the stall
    /// timer until the full chunk drains) while immediately surfacing `EPIPE`.
    pub(crate) struct NonBlockingPipeWriter {
        inner: AsyncFd<OwnedFd>,
    }

    impl NonBlockingPipeWriter {
        /// Wrap an owned pipe fd after ensuring `O_NONBLOCK` is set.
        /// Returns `None` if `fd` is not a FIFO (`is_fifo()`) so we never mutate
        /// `O_NONBLOCK` on a shared terminal/TTY fd.
        pub(super) fn from_owned_pipe(fd: OwnedFd) -> Option<Self> {
            let o_nonblock = O_NONBLOCK?;
            let file = File::from(fd);
            let is_fifo = file.metadata().is_ok_and(|meta| meta.file_type().is_fifo());
            let fd = OwnedFd::from(file);
            if !is_fifo {
                return None;
            }
            let raw = fd.as_raw_fd();
            // SAFETY: `fcntl` queries and sets `O_NONBLOCK` on our verified owned FIFO fd.
            let original_flags = unsafe {
                let flags = fcntl(raw, F_GETFL);
                if flags < 0 || fcntl(raw, F_SETFL, flags | o_nonblock) != 0 {
                    return None;
                }
                flags
            };
            let restore_fd = fd.try_clone().ok();
            // SAFETY: `fd` is an `OwnedFd` moved into `AsyncFd`, so it remains
            // open and uniquely owned for the entire registration lifetime until
            // `AsyncFd::drop` deregisters the reactor source before dropping `fd`.
            match unsafe { AsyncFd::register_with_interest(fd, Interest::WRITABLE) } {
                Ok(inner) => Some(Self { inner }),
                Err(_) => {
                    // Restore original flags on the shared open file description
                    // before falling back to the blocking stdout writer.
                    if let Some(restore_fd) = restore_fd {
                        // SAFETY: `restore_fd` is a valid owned duplicate of the pipe fd.
                        let _ = unsafe { fcntl(restore_fd.as_raw_fd(), F_SETFL, original_flags) };
                    }
                    None
                }
            }
        }

        /// Duplicate `STDOUT_FILENO` with `FD_CLOEXEC` atomically (`F_DUPFD_CLOEXEC`)
        /// if and only if stdout is a FIFO pipe, preventing child processes from
        /// inheriting the duplicate write-end of the ACP stdout pipe.
        pub(super) fn from_stdout_if_pipe() -> Option<Self> {
            // SAFETY: `STDOUT_FILENO` (fd 1) is open for the lifetime of this process;
            // `try_clone_to_owned` uses `F_DUPFD_CLOEXEC` atomically on Unix.
            let fd = unsafe { BorrowedFd::borrow_raw(STDOUT_FILENO) }
                .try_clone_to_owned()
                .ok()?;
            Self::from_owned_pipe(fd)
        }
    }

    impl AsyncWrite for NonBlockingPipeWriter {
        fn poll_write(
            self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            buf: &[u8],
        ) -> Poll<io::Result<usize>> {
            if buf.is_empty() {
                return Poll::Ready(Ok(0));
            }
            loop {
                let mut guard = match self.inner.poll_write_ready(cx) {
                    Poll::Ready(Ok(guard)) => guard,
                    Poll::Ready(Err(err)) => return Poll::Ready(Err(err)),
                    Poll::Pending => return Poll::Pending,
                };
                match guard.try_io(|inner| {
                    let fd = inner.get_ref().as_raw_fd();
                    // SAFETY: `buf` is valid for `buf.len()` bytes and `fd` is our owned pipe.
                    let written = unsafe { write(fd, buf.as_ptr().cast::<c_void>(), buf.len()) };
                    if written < 0 {
                        Err(io::Error::last_os_error())
                    } else {
                        Ok(written as usize)
                    }
                }) {
                    Ok(result) => return Poll::Ready(result),
                    Err(_would_block) => continue,
                }
            }
        }

        fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }

        fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }
}

pub(super) enum StdoutWriter {
    #[cfg(unix)]
    Pipe(unix_pipe::NonBlockingPipeWriter),
    Blocking(tokio::io::Stdout),
}

pub(super) fn open_stdout() -> StdoutWriter {
    #[cfg(unix)]
    if let Some(pipe) = unix_pipe::NonBlockingPipeWriter::from_stdout_if_pipe() {
        return StdoutWriter::Pipe(pipe);
    }
    StdoutWriter::Blocking(tokio::io::stdout())
}

impl AsyncWrite for StdoutWriter {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match self.get_mut() {
            #[cfg(unix)]
            Self::Pipe(pipe) => Pin::new(pipe).poll_write(cx, buf),
            Self::Blocking(stdout) => Pin::new(stdout).poll_write(cx, buf),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            #[cfg(unix)]
            Self::Pipe(pipe) => Pin::new(pipe).poll_flush(cx),
            Self::Blocking(stdout) => Pin::new(stdout).poll_flush(cx),
        }
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            #[cfg(unix)]
            Self::Pipe(pipe) => Pin::new(pipe).poll_shutdown(cx),
            Self::Blocking(stdout) => Pin::new(stdout).poll_shutdown(cx),
        }
    }
}

struct Output<W> {
    writer: W,
    flush_frame: bool,
    needs_flush: bool,
    progress: Arc<AtomicU64>,
}

struct WriteFrames<W>(Rc<RefCell<Output<W>>>);

impl<W: AsyncWrite + Unpin> AsyncWrite for WriteFrames<W> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        let mut output = self.0.borrow_mut();
        let result = Pin::new(&mut output.writer).poll_write(cx, bytes);
        let Poll::Ready(Ok(written)) = result else {
            return result;
        };
        if written > 0 {
            output.progress.fetch_add(written as u64, Ordering::Relaxed);
        }
        if output.needs_flush
            && bytes
                .get(..written)
                .is_some_and(|chunk| chunk.ends_with(b"\n"))
        {
            output.flush_frame = true;
            cx.waker().wake_by_ref();
        }
        result
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0.borrow_mut().writer).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0.borrow_mut().writer).poll_shutdown(cx)
    }
}

pub(super) fn monitor_stdout(
    writer: StdoutWriter,
    stall_limit: Duration,
) -> (
    impl AsyncWrite + Unpin,
    impl Future<Output = io::Result<()>>,
    impl Future<Output = io::Error>,
    Arc<AtomicU64>,
) {
    let needs_flush = matches!(writer, StdoutWriter::Blocking(_));
    monitor_inner(writer, stall_limit, needs_flush)
}

/// Poll the monitor and connection together on one task. The same waker
/// drives both polls of the underlying Tokio writer.
#[cfg(test)]
pub(super) fn monitor(
    writer: impl AsyncWrite + Unpin,
    stall_limit: Duration,
) -> (
    impl AsyncWrite + Unpin,
    impl Future<Output = io::Result<()>>,
    impl Future<Output = io::Error>,
    Arc<AtomicU64>,
) {
    monitor_inner(writer, stall_limit, true)
}

fn monitor_inner(
    writer: impl AsyncWrite + Unpin,
    stall_limit: Duration,
    needs_flush: bool,
) -> (
    impl AsyncWrite + Unpin,
    impl Future<Output = io::Result<()>>,
    impl Future<Output = io::Error>,
    Arc<AtomicU64>,
) {
    let progress = Arc::new(AtomicU64::new(0));
    let (writer, failed) =
        RetryTransientWrite::new(writer.compat_write()).with_stall_watch(stall_limit);
    let state = Rc::new(RefCell::new(Output {
        writer: writer.compat_write(),
        flush_frame: false,
        needs_flush,
        progress: Arc::clone(&progress),
    }));
    let final_output = Rc::clone(&state);
    let finish = poll_fn(move |cx| Pin::new(&mut final_output.borrow_mut().writer).poll_flush(cx));
    let frames = WriteFrames(Rc::clone(&state));

    // ACP writes each frame without flushing. Tokio stdout can accept the last
    // chunk before the blocking write finishes, so explicitly observe that
    // result even when the client will never send another request.
    let watch = async move {
        tokio::select! {
            biased;
            Ok(error) = failed => error,
            Err(error) = poll_fn(move |cx| {
                let mut output = state.borrow_mut();
                if output.flush_frame {
                    if let Poll::Ready(result) = Pin::new(&mut output.writer).poll_flush(cx) {
                        output.flush_frame = false;
                        result?;
                    }
                }
                Poll::<io::Result<()>>::Pending
            }) => error,
        }
    };
    (frames, finish, watch, progress)
}

#[cfg(all(test, unix))]
mod unix_pipe_tests {
    use super::unix_pipe::{pipe, NonBlockingPipeWriter};
    use std::ffi::c_int;
    use std::io::Read as _;
    use std::os::fd::{FromRawFd, OwnedFd};
    use tokio::io::AsyncWriteExt as _;

    #[tokio::test]
    async fn nonblocking_pipe_writer_delivers_over_65536_bytes_across_paused_reader() {
        let mut fds = [0 as c_int; 2];
        // SAFETY: `pipe` initializes a valid 2-fd pair on success.
        assert_eq!(unsafe { pipe(fds.as_mut_ptr()) }, 0);
        // SAFETY: Both fds are newly created by `pipe` and uniquely owned here.
        let mut reader = unsafe { std::fs::File::from_raw_fd(fds[0]) };
        let write_fd = unsafe { OwnedFd::from_raw_fd(fds[1]) };
        let mut writer = NonBlockingPipeWriter::from_owned_pipe(write_fd).expect("pipe writer");

        // Exceeds both macOS/Linux default 64 KiB pipe capacity and Tokio's Blocking chunk size.
        let payload: Vec<u8> = (0..(192 * 1024))
            .map(|i| b'a' + (i % 26) as u8)
            .chain(std::iter::once(b'\n'))
            .collect();
        let expected = payload.clone();

        let read_handle = std::thread::spawn(move || {
            // Pause briefly so the pipe buffer fills and exercises EAGAIN / AsyncFd wakeups.
            std::thread::sleep(std::time::Duration::from_millis(60));
            let mut buf = Vec::new();
            reader.read_to_end(&mut buf).unwrap();
            buf
        });

        writer.write_all(&payload).await.unwrap();
        drop(writer);
        let received = read_handle.join().unwrap();
        assert_eq!(received.len(), expected.len());
        assert_eq!(received, expected);
    }

    #[tokio::test]
    async fn nonblocking_pipe_writer_surfaces_epipe_immediately() {
        let mut fds = [0 as c_int; 2];
        // SAFETY: `pipe` initializes a valid 2-fd pair on success.
        assert_eq!(unsafe { pipe(fds.as_mut_ptr()) }, 0);
        // SAFETY: Both fds are newly created by `pipe` and uniquely owned here.
        let reader = unsafe { std::fs::File::from_raw_fd(fds[0]) };
        let write_fd = unsafe { OwnedFd::from_raw_fd(fds[1]) };
        let mut writer = NonBlockingPipeWriter::from_owned_pipe(write_fd).expect("pipe writer");
        drop(reader);

        let err = writer.write_all(b"frame\n").await.unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::BrokenPipe);
    }
}
