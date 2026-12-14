use std::{
    io::{self, Error, ErrorKind, Write},
    time::Duration,
};

use crate::{
    event::{filter::CursorPositionFilter, poll_internal, read_internal, InternalEvent},
    terminal::{disable_raw_mode, enable_raw_mode, sys::is_raw_mode_enabled},
};

/// Returns the cursor position (column, row).
///
/// The top left cell is represented as `(0, 0)`.
///
/// On unix systems, this function will block and possibly time out while
/// [`crossterm::event::read`](crate::event::read) or [`crossterm::event::poll`](crate::event::poll) are being called.
pub fn position() -> io::Result<(u16, u16)> {
    position_with_timeout(Duration::from_secs(2))
}

/// Queries the terminal cursor position, waiting at most `timeout` for its reply.
/// Returns a `TimedOut` error when the terminal does not reply.
pub fn position_with_timeout(timeout: Duration) -> io::Result<(u16, u16)> {
    if is_raw_mode_enabled() {
        read_position_raw(timeout)
    } else {
        read_position(timeout)
    }
}

fn read_position(timeout: Duration) -> io::Result<(u16, u16)> {
    enable_raw_mode()?;
    let pos = read_position_raw(timeout);
    disable_raw_mode()?;
    pos
}

fn read_position_raw(timeout: Duration) -> io::Result<(u16, u16)> {
    // Use `ESC [ 6 n` to and retrieve the cursor position.
    let mut stdout = io::stdout();
    stdout.write_all(b"\x1B[6n")?;
    stdout.flush()?;

    if poll_internal(Some(timeout), &CursorPositionFilter)? {
        return match read_internal(&CursorPositionFilter)? {
            InternalEvent::CursorPosition(x, y) => Ok((x, y)),
            _ => unreachable!("cursor filter only accepts position replies"),
        };
    }
    Err(Error::new(
        ErrorKind::TimedOut,
        "terminal cursor position query timed out",
    ))
}
