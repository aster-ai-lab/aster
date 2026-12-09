use std::cell::RefCell;
use std::future::{poll_fn, Future};
use std::io;
use std::pin::Pin;
use std::rc::Rc;
use std::task::{Context, Poll};
use std::time::Duration;

use aster_acp_lib::RetryTransientWrite;
use tokio::io::AsyncWrite;
use tokio_util::compat::{FuturesAsyncWriteCompatExt, TokioAsyncWriteCompatExt};

struct Output<W> {
    writer: W,
    flush_frame: bool,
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
        if bytes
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

/// Poll the monitor and connection together on one task. The same waker
/// drives both polls of the underlying Tokio writer.
pub(super) fn monitor(
    writer: impl AsyncWrite + Unpin,
    stall_limit: Duration,
) -> (
    impl AsyncWrite + Unpin,
    impl Future<Output = io::Result<()>>,
    impl Future<Output = io::Error>,
) {
    let (writer, failed) =
        RetryTransientWrite::new(writer.compat_write()).with_stall_watch(stall_limit);
    let state = Rc::new(RefCell::new(Output {
        writer: writer.compat_write(),
        flush_frame: false,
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
    (frames, finish, watch)
}
