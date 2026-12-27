//! Test-only adapter to the pager's actual text area. Each input line
//! describes a fresh, single-line editor and a sequence of edit operations.
use aster_ratatui_textarea::TextArea;
use std::io::{self, BufRead, Write};

fn main() -> io::Result<()> {
    let mut out = io::BufWriter::new(io::stdout().lock());
    for line in io::stdin().lock().lines() {
        let line = line?;
        let trace = line
            .strip_prefix('.')
            .ok_or_else(|| io::Error::other("missing trace marker"))?;
        let mut editor = TextArea::new();
        for event in trace.bytes() {
            match event {
                b'A' => editor.insert_str("a"),
                b'I' => editor.insert_str("界"),
                b'G' => editor.insert_str("e\u{301}"),
                b'L' => editor.move_cursor_left(),
                b'R' => editor.move_cursor_right(),
                b'B' => editor.delete_backward(1),
                b'D' => editor.delete_forward(1),
                _ => return Err(io::Error::other("unknown editor operation")),
            }
        }
        writeln!(
            out,
            "{line}\t{}\t{}\t\tcomposer",
            editor.cursor(),
            editor.text()
        )?;
    }
    out.flush()
}
