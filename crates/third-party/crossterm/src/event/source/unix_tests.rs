use std::{io, os::unix::net::UnixStream, sync::mpsc, thread, time::Duration};

use super::UnixInternalEventSource;
use crate::{event::source::EventSource, terminal::sys::file_descriptor::FileDesc};

#[test]
fn closed_input_is_reported_as_eof() {
    let (peer, input) = UnixStream::pair().unwrap();
    input.set_nonblocking(true).unwrap();
    drop(peer);
    let (send, receive) = mpsc::channel();
    thread::spawn(move || {
        #[cfg(feature = "libc")]
        let input = {
            use std::os::fd::IntoRawFd;
            FileDesc::new(input.into_raw_fd(), true)
        };
        #[cfg(not(feature = "libc"))]
        let input = FileDesc::Owned(input.into());
        let mut source = UnixInternalEventSource::from_file_descriptor(input).unwrap();
        let _ = send.send(source.try_read(Some(Duration::from_millis(50))));
    });
    let error = receive
        .recv_timeout(Duration::from_secs(2))
        .expect("input read returned within its budget")
        .expect_err("a closed input descriptor reports EOF");
    assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
}
