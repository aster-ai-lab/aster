namespace packages;
import std;
import crypto;
import text.unicode;

fn sha256(bytes: const u8[:]) -> u8[>..] {
    var result = str("sha256:");
    crypto::sha256_hex(bytes, result);
    return result;
}

fn valid_sha256(digest: const u8[:]) -> bool {
    if digest.len != 71 || !starts_with(digest, "sha256:") { return false; }
    for c in digest[7..] { if !ascii::is_digit(c) && (c < 'a' || c > 'f') { return false; } }
    return true;
}

fn append_length(out: u8[>..]&, size: i64) {
    for shift in [56, 48, 40, 32, 24, 16, 8, 0] { out.push(((size >> shift) & 255) as u8); }
}

// The domain and payload have independent big-endian length prefixes.
fn canonical(domain: const u8[:], payload: const u8[:]) -> u8[>..] {
    var bytes = str("agentic-ontology-canonical-v1\0");
    append_length(bytes, domain.len);
    bytes.append(domain);
    append_length(bytes, payload.len);
    bytes.append(payload);
    return sha256(bytes);
}

fn valid_id(id: const u8[:], limit: i64) -> bool {
    if id.len == 0 || id.len > limit || !ascii::is_alnum(id[0]) { return false; }
    for ch in id { if !ascii::is_alnum(ch) && !contains("-._:/@", ch) { return false; } }
    return true;
}

fn valid_package(id: const u8[:]) -> bool {
    let publisher, name, has_name = split_once(id, '/');
    if !has_name || name.len == 0 || publisher.len == 0 { return false; }
    for part in [publisher, name] {
        for ch in part {
            if !ascii::is_digit(ch) && !(ch >= 'a' && ch <= 'z') && ch != '-' && ch != '_' { return false; }
        }
    }
    return true;
}

fn space(cp: u32) -> bool {
    return (cp >= 9 && cp <= 13) || cp == 32 || cp == 133 || cp == 160 || cp == 5760 ||
        (cp >= 8192 && cp <= 8202) || cp == 8232 || cp == 8233 || cp == 8239 || cp == 8287 || cp == 12288;
}

fn plain(text: const u8[:], limit: i64, query: bool = false, trimmed: bool = true) -> bool {
    if text.len == 0 || text.len > limit { return false; }
    var offset = 0;
    while offset < text.len {
        var cp: u32 = 0;
        var width = 0;
        if !unicode::decode_rune(text, offset, cp, width) { return false; }
        if (cp < 32 || (cp >= 127 && cp < 160)) && !(query && (cp == 9 || cp == 10)) { return false; }
        if trimmed && (offset == 0 || offset + width == text.len) && space(cp) { return false; }
        offset += width;
    }
    return true;
}
