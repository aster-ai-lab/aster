//! Shared welcome and resumed-composer readiness for the shipped TUI tests.

/// VT100 updates its cells on every read, including reads that stop inside
/// a synchronized repaint. A terminal presents those cells only at the end.
pub fn frame_is_complete(raw: &[u8]) -> bool {
    const BEGIN: &[u8] = b"\x1b[?2026h";
    const END: &[u8] = b"\x1b[?2026l";
    raw.windows(BEGIN.len())
        .rev()
        .find(|part| *part == BEGIN || *part == END)
        != Some(BEGIN)
}

pub fn is_input_frame(screen: &str) -> bool {
    (screen.contains("Aster") && screen.contains("Type a message..."))
        || (screen.contains("Add a follow-up") && screen.contains("Shift+Tab:mode"))
}

#[path = "../boundary_e2e/readiness_tests.rs"]
mod tests;
