// Existing Windows leaders name the pipe using the 64-bit Rust Path hash
// and the fixed SipHash-1-3 keys in aster-shell's leader transport.
namespace leaderpipe;
import std;
import binary;
import hash;
import hex;

fn segment(data: u8[>..]&, text: const u8[:]) {
    binary::write_u64le(data, text.len as! u64);
    data.append(text);
}

fn end_component(path: const u8[:], start: i64, verbatim: bool) -> i64 {
    var end = start;
    while end < path.len && path[end] != '\\' && (verbatim || path[end] != '/') { end++; }
    return end;
}

fn prefix(data: u8[>..]&, path: const u8[:]) -> i64, bool {
    let verbatim = starts_with(path, "\\\\?\\");
    let offset = if verbatim { 4 } else { 0 };
    if path.len >= offset + 2 && ascii::is_alpha(path[offset]) && path[offset + 1] == ':' {
        binary::write_u64le(data, if verbatim { 2 } else { 5 });
        data.push(path[offset] & 0xdf);
        return offset + 2, verbatim;
    }
    let network = starts_with(path, "\\\\?\\UNC\\");
    if (verbatim && !network) || starts_with(path, "\\\\.\\") {
        let end = end_component(path, 4, verbatim);
        binary::write_u64le(data, if verbatim { 0 } else { 3 });
        segment(data, path[4..end]);
        return end, verbatim;
    }
    if network || starts_with(path, "\\\\") || starts_with(path, "//") {
        let start = if network { 8 } else { 2 };
        let host = end_component(path, start, verbatim);
        if host > start && host < path.len {
            let share = end_component(path, host + 1, verbatim);
            if share > host + 1 {
                binary::write_u64le(data, if network { 1 } else { 4 });
                segment(data, path[start..host]);
                segment(data, path[host + 1..share]);
                return share, verbatim;
            }
        }
    }
    return 0, false;
}

fn name(path: const u8[:]) -> u8[>..] {
    var data: u8[>..] = [];
    let offset, verbatim = prefix(data, path);
    var pos = offset;
    var bits: u64 = 0;
    while pos < path.len {
        let end = end_component(path, pos, verbatim);
        if end > pos && (pos == offset || verbatim || path[pos..end] != ".") {
            data.append(path[pos..end]);
            bits = rotr(bits + ((end - pos) as! u64), 2);
        }
        pos = end + 1;
    }
    binary::write_u64le(data, bits);
    let k0: u64 = 0x67726f6b6c656164;
    let k1: u64 = 0x65725f7069706521;
    var a: u64 = 0x736f6d6570736575 ^ k0;
    var b: u64 = 0x646f72616e646f6d ^ k1;
    var c: u64 = 0x6c7967656e657261 ^ k0;
    var d: u64 = 0x7465646279746573 ^ k1;
    let len = data.len;
    for _ in 7 - (len % 8) { data.push(0); }
    data.push((len & 255) as! u8);
    for i in data.len / 8 {
        let part = binary::u64le(data, i * 8);
        d ^= part;
        hash::sip_round(a, b, c, d);
        a ^= part;
    }
    c ^= 0xff;
    for _ in 3 { hash::sip_round(a, b, c, d); }
    var digest: u8[>..] = [];
    binary::write_u64be(digest, a ^ b ^ c ^ d);
    var out = str("\\\\.\\pipe\\grok-leader-");
    hex::encode(out, digest);
    return out;
}
