/// Maximum size of a single NDJSON line, including its delimiter.
pub(super) const MAX_LINE_SIZE: usize = 64 * 1024 * 1024;

/// Admit a chunk only when its inclusion stays within the line budget.
pub(super) fn frame_fits(buffered: usize, incoming: usize) -> bool {
    buffered
        .checked_add(incoming)
        .is_some_and(|size| size <= MAX_LINE_SIZE)
}
