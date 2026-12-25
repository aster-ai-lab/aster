namespace frames;
import std;
import .policy;

// A fragment can end inside a UTF-8 sequence. Decode only at dispatch.
// Return -1 before exceeding the wire limit, 0 for a fragment, 1 for LF.
fn consume(line: u8[>..]&, chunk: const u8[:], cursor: i64&) -> i64 {
    if cursor < 0 || cursor >= chunk.len { return -1; }
    let split_at = find(chunk[cursor..], "\n");
    let end = if split_at < 0 { chunk.len } else { cursor + split_at + 1 };
    if !policy::frame_fits(line.len, end - cursor) { return -1; }
    line.append(chunk[cursor..end]);
    cursor = end;
    return if split_at < 0 { 0 } else { 1 };
}
