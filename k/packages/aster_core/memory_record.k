namespace memory;
import std;
import json;
import binary;
import crypto;
import time;
import aster_vec;
import .value;

// Preserve the *stored* strings when deriving a revision. Re-serializing the
// inner metadata or the memory type would invalidate an existing client's token.
fn digest(raw: const u8[:]) -> u8[>..] {
    var hex: u8[>..] = [];
    crypto::sha256_hex(raw, hex);
    return hex;
}

fn revision(path: const u8[:], c: const avec::Collection&, item: const avec::Document&) -> u8[>..] {
    let raw = str("[", value::quoted(path)[..], ",", value::quoted(item.id)[..], ",", value::quoted(avec::field(c, item.content))[..],
        ",", value::quoted(avec::field(c, item.tags))[..], ",", binary::bits_of_f32(item.importance),
        ",", value::quoted(avec::field(c, item.kind))[..], ",", value::quoted(avec::field(c, item.stamp))[..],
        ",", value::quoted(avec::field(c, item.meta))[..], "]");
    return digest(raw);
}

fn valid_token(s: const u8[:]) -> bool {
    if s.len != 64 { return false; }
    for ch in s { if !(ch >= '0' && ch <= '9') && !(ch >= 'a' && ch <= 'f') { return false; } }
    return true;
}

fn kind_valid(name: const u8[:]) -> bool {
    return name == "working" || name == "episodic" || name == "semantic" || name == "procedural";
}

// Administrative listings retain superseded records. Automatic recall and
// the SDK must apply the status on top of the vector store's deletion bit.
fn recallable(c: const avec::Collection&, item: const avec::Document&) -> bool {
    if !item.active { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let meta, issue = json::parse(avec::field(c, item.meta), nodes, decoded);
    if issue.len != 0 || !value::is_object(meta) { return false; }
    let map = json::member(meta, "metadata");
    if map && !strings_valid(map, true) { return false; }
    let status = folded(value::text(map, "aster.memory.status"), true);
    return status[..] != "superseded" && status[..] != "tombstoned";
}

fn nullish(v: json::Node?) -> bool {
    guard v else { return true; }
    match v.val {
        Null => { return true; },
        _ => { return false; },
    }
}

fn string(v: json::Node?) -> bool {
    let _, ok = json::as_string(v);
    return ok;
}

fn strings_valid(node: json::Node?, object: bool) -> bool {
    guard node else { return false; }
    if (object && !value::is_object(node)) || (!object && !value::is_array(node)) { return false; }
    var valid = true;
    json::each(node) { item => if !string(item) { valid = false; } }
    return valid;
}

fn keys_valid(node: json::Node?, keys: const u8[:]) -> bool {
    guard node else { return false; }
    if !value::is_object(node) { return false; }
    var valid = true;
    var seen: u8[>..] = [];
    json::each(node) { item =>
        let key = str(" ", item.key, " ");
        if item.key.len == 0 || contains(item.key, ' ') || find(keys, key[..]) < 0 || find(seen[..], key[..]) >= 0 { valid = false; }
        else { seen.append(key[..]); }
    }
    return valid;
}

fn space(ch: i64) -> bool {
    return (ch >= 9 && ch <= 13) || ch == 32 || ch == 133 || ch == 160 || ch == 0x1680 ||
        (ch >= 0x2000 && ch <= 0x200a) || ch == 0x2028 || ch == 0x2029 || ch == 0x202f || ch == 0x205f || ch == 0x3000;
}

fn folded(s: const u8[:], collapse: bool = false) -> u8[>..] {
    var out: u8[>..] = [];
    var pending = false;
    each_utf8(s) { ch =>
        if collapse && space(ch) { pending = out.len > 0; }
        else {
            if pending { out.push(' '); pending = false; }
            let low, _ = avec::class_of(ch);
            push_utf8(out, low);
            if ch == 0x130 { push_utf8(out, 0x307); }
        }
    }
    return out;
}

fn tags_json(raw: const u8[:]) -> u8[>..] {
    var out = str("[");
    var word: u8[>..] = [];
    each_utf8(raw) { ch =>
        if !space(ch) { push_utf8(word, ch); }
        else if word.len != 0 {
            if out.len > 1 { out.push(','); }
            json::format_string(out, word);
            word.clear();
        }
    }
    if word.len != 0 {
        if out.len > 1 { out.push(','); }
        json::format_string(out, word);
    }
    out.push(']');
    return out;
}

fn inspect(root: const u8[:], c: const avec::Collection&, item: const avec::Document&) -> u8[>..] {
    let stamp = avec::field(c, item.stamp);
    var sec = 0;
    if !time::parse_rfc3339(stamp, sec) { return str(""); }
    var kind_raw = str(avec::field(c, item.kind));
    var kind_nodes: json::Node[>..] = [];
    var kind_bytes: u8[>..] = [];
    let kind, kind_error = json::parse(kind_raw, kind_nodes, kind_bytes);
    let label, ok = json::as_string(kind);
    if kind_error.len != 0 || !ok || !kind_valid(label) { return str(""); }
    var raw = str(avec::field(c, item.meta));
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let meta, error = json::parse(raw, nodes, decoded);
    if error.len != 0 || !keys_valid(meta, " metadata access_count last_accessed tags ") { return str(""); }
    let map = json::member(meta, "metadata");
    let count = json::member(meta, "access_count");
    let accessed = json::member(meta, "last_accessed");
    let tags = json::member(meta, "tags");
    let access = value::number(meta, "access_count", -1);
    if (map && !strings_valid(map, true)) || (count && (access < 0 || access > 4294967295)) ||
        (!nullish(accessed) && !time::parse_rfc3339(value::text(meta, "last_accessed"), sec)) ||
        (!nullish(tags) && !strings_valid(tags, false)) { return str(""); }
    let exact = if nullish(tags) { tags_json(avec::field(c, item.tags)) } else { value::encode(tags) };
    let metadata = if map { value::encode(map) } else { str("{}") };
    let encoded = str("{\"id\":", value::quoted(item.id)[..], ",\"content\":", value::quoted(avec::field(c, item.content))[..],
        ",\"tags\":", exact[..], ",\"importance\":", item.importance, ",\"memory_type\":", value::quoted(label)[..],
        ",\"timestamp\":", value::quoted(stamp)[..], ",\"metadata\":", metadata[..], ",\"access_count\":", max(0, access),
        ",\"last_accessed\":", value::encode(accessed)[..], ",\"revision\":\"", revision(root, c, item)[..], "\"}");
    if encoded.len > 65536 { return str(""); }
    return encoded;
}
