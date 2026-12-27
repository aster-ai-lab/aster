// Keep only paths under the managed store. The native readers discard
// argument buffers after each process and never expose environment fields.
namespace activepaths;
import std;
import os;
import path;

const MAX_ARGS = 2097152;

fn collect(root: const u8[:], name: const u8[:], out: u8[>..]&) {
    if name.len == 0 || !path::is_abs(name) { return; }
    var resolved: u8[>..] = [];
    let ok = realpath(name, resolved);
    let value = if ok { resolved[..] } else { name };
    if value.len > root.len && starts_with(value, root) && path::is_sep(value[root.len]) {
        out.append(value);
        out.push(0);
    }
}

fn unix_argv(root: const u8[:], bytes: const u8[:], count: i64, out: u8[>..]&) {
    var pos = 0;
    var seen = 0;
    while pos < bytes.len && seen < count {
        let start = pos;
        while pos < bytes.len && bytes[pos] != 0 { pos++; }
        collect(root, bytes[start..pos], out);
        seen++;
        pos++;
    }
}
