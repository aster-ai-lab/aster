//! Test-only PTY observer. One big-endian (u16 rows, u16 columns, u32 length)
//! header and the exact bytes since the last checkpoint produce one JSON line.
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::io::{self, BufRead, Read, Write};

const MAX_HISTORY: usize = 4096;

fn main() -> io::Result<()> {
    let mut input = io::stdin().lock();
    let mut output = io::BufWriter::new(io::stdout().lock());
    let mut parser = vt100::Parser::new(24, 80, MAX_HISTORY + 1);
    let mut history = Vec::new();
    let mut remaining_bytes = 16 * 1024 * 1024_usize;
    let mut remaining_cells = 1_000_000_usize;
    while !input.fill_buf()?.is_empty() {
        let mut header = [0; 8];
        input.read_exact(&mut header)?;
        let [r1, r2, c1, c2, a, b, c, d] = header;
        let rows = u16::from_be_bytes([r1, r2]);
        let cols = u16::from_be_bytes([c1, c2]);
        let length = u32::from_be_bytes([a, b, c, d]) as usize;
        if !(1..=300).contains(&rows) || !(2..=300).contains(&cols) {
            return Err(io::Error::other("invalid terminal dimensions"));
        }
        remaining_bytes = remaining_bytes
            .checked_sub(length)
            .ok_or_else(|| io::Error::other("PTY input limit"))?;
        remaining_cells = remaining_cells
            .checked_sub(usize::from(rows) * usize::from(cols))
            .ok_or_else(|| io::Error::other("frame cell limit"))?;
        if parser.screen().size() != (rows, cols) {
            parser.set_size(rows, cols);
        }
        let mut bytes = vec![0; length];
        input.read_exact(&mut bytes)?;
        advance(&mut parser, &bytes, &mut history)?;
        let screen = parser.screen();
        let frame = json!({
            "size": screen.size(),
            "cursor": screen.cursor_position(),
            "hidden": screen.hide_cursor(),
            "alternate": screen.alternate_screen(),
            "application_cursor": screen.application_cursor(),
            "application_keypad": screen.application_keypad(),
            "bracketed_paste": screen.bracketed_paste(),
            "mouse": format!("{:?}", screen.mouse_protocol_mode()),
            "mouse_encoding": format!("{:?}", screen.mouse_protocol_encoding()),
            "title": screen.title(),
            "icon": screen.icon_name(),
            "bells": [screen.audible_bell_count(), screen.visual_bell_count()],
            "attributes": screen.attributes_formatted(),
            "scrollback_sha256": history,
            "rows": (0..rows).map(|r| row(screen, r)).collect::<io::Result<Vec<_>>>()?,
        });
        serde_json::to_writer(&mut output, &frame)?;
        output.write_all(b"\n")?;
    }
    output.flush()
}

fn advance(parser: &mut vt100::Parser, bytes: &[u8], history: &mut Vec<String>) -> io::Result<()> {
    // Capture each row as it leaves the viewport, before a resize can change
    // its width. vt100 0.15 cannot view offsets larger than the screen height.
    for byte in bytes {
        parser.process(std::slice::from_ref(byte));
        if parser.screen().errors() != 0 {
            return Err(io::Error::other("invalid terminal output"));
        }
        if parser.screen().alternate_screen() {
            continue;
        }
        parser.set_scrollback(MAX_HISTORY + 1);
        let depth = parser.screen().scrollback();
        if depth > MAX_HISTORY {
            return Err(io::Error::other("scrollback limit"));
        }
        history.truncate(depth);
        let added = depth - history.len();
        if added > usize::from(parser.screen().size().0) {
            return Err(io::Error::other("unobservable scrollback"));
        }
        parser.set_scrollback(added);
        for index in 0..added {
            let data = serde_json::to_vec(&row(parser.screen(), index as u16)?)?;
            history.push(format!("{:x}", Sha256::digest(data)));
        }
        parser.set_scrollback(0);
    }
    Ok(())
}

fn row(screen: &vt100::Screen, index: u16) -> io::Result<Value> {
    let mut cells = Vec::with_capacity(usize::from(screen.size().1));
    for col in 0..screen.size().1 {
        let cell = screen
            .cell(index, col)
            .ok_or_else(|| io::Error::other("missing terminal cell"))?;
        cells.push(json!({
            "text": cell.contents(),
            "wide": cell.is_wide(),
            "continuation": cell.is_wide_continuation(),
            "fg": format!("{:?}", cell.fgcolor()),
            "bg": format!("{:?}", cell.bgcolor()),
            "bold": cell.bold(),
            "italic": cell.italic(),
            "underline": cell.underline(),
            "inverse": cell.inverse(),
        }));
    }
    Ok(json!({"wrapped": screen.row_wrapped(index), "cells": cells}))
}
