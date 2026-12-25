// v4 full and v5 delta snapshots + v5 WAL. Data is decoded into one bounded,
// append-only byte arena. References are offsets, including after a patch.
namespace avec;
import std;
import encoding.msgpack;
import binary;
import hash;
import text.unicode;

struct Span { start: i64 = 0, end: i64 = 0 }
struct Document {
    id: u8[..256] = [],
    content: Span = Span { .. },
    tags: Span = Span { .. },
    kind: Span = Span { .. },
    stamp: Span = Span { .. },
    meta: Span = Span { .. },
    importance: f32 = 0.0,
    active: bool = false,
    dirty: bool = false,
}
root struct Collection {
    docs: Document[>..] = [],
    data: u8[>..] = [],
    revision: i64 = 0,
    generation: i64 = 0,
    sequence: i64 = 0,
    base_crc: i64 = -1,
    base_revision: i64 = -1,
    base_items: i64 = 0,
    chain_bytes: i64 = 0,
}

fn field(c: const Collection&, s: Span) -> const u8[:] { return c.data[s.start..s.end]; }

fn put(c: Collection&, text: const u8[:]) -> Span {
    let start = c.data.len;
    c.data.append(text);
    return Span { start: start, end: c.data.len };
}

fn find_id(c: const Collection&, id: const u8[:]) -> i64 {
    for d, i in c.docs { if d.id[..] == id { return i; } }
    return -1;
}

fn valid_id(s: const u8[:]) -> bool {
    return s.len > 0 && s.len <= 256 && !contains(s, 0) && unicode::valid_utf8(s);
}

fn add_document(c: Collection&, item: const Document&) -> bool {
    if c.docs.len >= 10000 || !valid_id(item.id) { return false; }
    c.docs.push(copy(item));
    return true;
}

fn read_document(c: Collection&, dec: msgpack::Decoder&, operation: const u8[:]) -> bool {
    var n: u32 = 0;
    var id: u8[>..] = [];
    var score: f32 = 0.0;
    if !msgpack::decode_array_hdr(dec, n) || n != 5 || !msgpack::decode_str(dec, id) || !valid_id(id) ||
        !msgpack::decode_f32(dec, score) || score != 0.0 || !msgpack::decode_nil(dec) ||
        !msgpack::decode_map_hdr(dec, n) || n > 6 { return false; }
    let i = find_id(c, id);
    let exists = i >= 0 && c.docs[i].active;
    let patch = operation == "Update";
    if (operation == "Insert" && exists) || (patch && !exists) { return false; }
    var item = Document { active: true, .. };
    if patch { item = copy(c.docs[i]); }
    else { item.id.append(id); }
    var mask: i64 = 0;
    let start = c.data.len;
    for j in 0..n {
        var key: u8[>..] = [];
        var count: u32 = 0;
        if !msgpack::decode_str(dec, key) || !msgpack::decode_map_hdr(dec, count) || count != 1 { return false; }
        var flag = 0;
        if key[..] == "importance" {
            if !matches(dec, "Float") || !msgpack::decode_f32(dec, item.importance) ||
                !(item.importance >= 0.0 && item.importance <= 1.0) { return false; }
            flag = 1;
        } else {
            var value: u8[>..] = [];
            if !matches(dec, "String") || !msgpack::decode_str(dec, value) ||
                value.len > 65536 || !unicode::valid_utf8(value) { return false; }
            let span = put(c, value);
            if key[..] == "content" { item.content = span; flag = 2; }
            else if key[..] == "tags" { item.tags = span; flag = 4; }
            else if key[..] == "timestamp" { item.stamp = span; flag = 8; }
            else if key[..] == "memory_type" { item.kind = span; flag = 16; }
            else if key[..] == "meta" { item.meta = span; flag = 32; }
            else { return false; }
        }
        if (mask & flag) != 0 { return false; }
        mask = mask | flag;
    }
    if (!patch && mask != 63) || !msgpack::decode_map_hdr(dec, n) || n != 0 ||
        c.data.len - start > 66048 || c.data.len > 33554432 { return false; }
    if i < 0 { return add_document(c, item); }
    c.docs[i] = copy(item);
    return true;
}

fn snapshot(c: Collection&, raw: const u8[:], checksum: i64) -> bool {
    if hash::crc32(raw) != checksum { return false; }
    var dec = msgpack::decoder_new(raw);
    let count = read_header(dec, c.generation, c.revision, true);
    if count < 0 || count > 10000 { return false; }
    for i in 0..count { if !read_document(c, dec, "Insert") { return false; } }
    return dec.pos == raw.len;
}

struct Layer {
    revision: i64 = 0,
    parent: i64 = 0,
    checksum: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
}

// A v5 delta has the same embedded collection schema as its predecessor.
// Resolve only earlier generations. This simultaneously excludes cycles
// and prevents a damaged reference from selecting a future checkpoint.
fn inspect_layer(raw: const u8[:], generation: i64, checksum: i64, layer: Layer&, durable: bool = true) -> bool {
    if hash::crc32(raw) != checksum { return false; }
    var dec = msgpack::decoder_new(raw);
    var n: u32 = 0;
    var version = 0;
    var g = 0;
    if !msgpack::decode_array_hdr(dec, n) || !msgpack::decode_int(dec, version) ||
        !((version == 4 && n == 5) || (version == 5 && n == 8)) ||
        !msgpack::decode_int(dec, g) || g != generation ||
        !msgpack::decode_int(dec, layer.revision) || layer.revision < 0 { return false; }
    var expected: u8[>..] = [];
    schema(expected, durable);
    if expected.len > raw.len - dec.pos || expected[..] != raw[dec.pos..dec.pos + expected.len] { return false; }
    dec.pos += expected.len;
    if version == 5 {
        if !msgpack::decode_int(dec, layer.parent) || layer.parent <= 0 || layer.parent >= generation ||
            !msgpack::decode_int(dec, layer.checksum) || layer.checksum < 0 || layer.checksum > 4294967295 { return false; }
    }
    layer.start = dec.pos;
    layer.end = raw.len;
    return true;
}

fn apply_layer(c: Collection&, raw: const u8[:], delta: bool) -> bool {
    var dec = msgpack::decoder_new(raw);
    var n: u32 = 0;
    if delta {
        if !msgpack::decode_array_hdr(dec, n) || n > 10000 { return false; }
        for i in 0..n {
            var key: u8[>..] = [];
            if !msgpack::decode_str(dec, key) || !valid_id(key) { return false; }
            let pos = find_id(c, key);
            if pos >= 0 { c.docs[pos].active = false; }
        }
    }
    if !msgpack::decode_array_hdr(dec, n) || n > 10000 { return false; }
    for i in 0..n {
        if !read_document(c, dec, if delta { "Upsert" } else { "Insert" }) { return false; }
    }
    return raw.len == dec.pos;
}

fn replay_record(c: Collection&, payload: const u8[:]) -> bool {
    var dec = msgpack::decoder_new(payload);
    var n: u32 = 0;
    var revision = 0;
    var op_id = 0;
    var op: u8[>..] = [];
    if !msgpack::decode_array_hdr(dec, n) || n != 3 || !msgpack::decode_int(dec, revision) || revision != c.revision + 1 ||
        !msgpack::decode_int(dec, op_id) || op_id != revision || !msgpack::decode_map_hdr(dec, n) || n != 1 ||
        !msgpack::decode_str(dec, op) || !msgpack::decode_array_hdr(dec, n) || n != 1 ||
        !msgpack::decode_array_hdr(dec, n) || n > 10000 { return false; }
    if op[..] != "Insert" && op[..] != "Update" && op[..] != "Upsert" && op[..] != "Delete" { return false; }
    for j in 0..n {
        if op[..] == "Delete" {
            var id: u8[>..] = [];
            if !msgpack::decode_str(dec, id) || !valid_id(id) { return false; }
            let i = find_id(c, id);
            if i >= 0 { c.docs[i].active = false; }
        } else if !read_document(c, dec, op) { return false; }
    }
    c.revision = revision;
    return dec.pos == payload.len;
}

fn replay_wal(c: Collection&, data: const u8[:]) -> bool {
    var pos = 0;
    while pos < data.len {
        if data.len - pos < 14 || data[pos..pos + 4] != "A3VW" || binary::u16le(data, pos + 4) != 5 { return false; }
        let size = binary::u32le(data, pos + 6) as i64;
        let checksum = binary::u32le(data, pos + 10);
        pos += 14;
        if size > data.len - pos || hash::crc32(data[pos..pos + size]) != checksum ||
            !replay_record(c, data[pos..pos + size]) { return false; }
        pos += size;
    }
    return true;
}

fn string_field(out: u8[>..]&, key: const u8[:], s: const u8[:]) {
    msgpack::encode_str(key, out);
    msgpack::encode_map_hdr(1, out);
    msgpack::encode_str("String", out);
    msgpack::encode_str(s, out);
}

fn encode_document(out: u8[>..]&, c: const Collection&, item: const Document&) {
    msgpack::encode_array_hdr(5, out);
    msgpack::encode_str(item.id, out);
    msgpack::encode_f32(0.0, out);
    msgpack::encode_nil(out);
    msgpack::encode_map_hdr(6, out);
    string_field(out, "content", field(c, item.content));
    msgpack::encode_str("importance", out);
    msgpack::encode_map_hdr(1, out);
    msgpack::encode_str("Float", out);
    msgpack::encode_f32(item.importance, out);
    string_field(out, "memory_type", field(c, item.kind));
    string_field(out, "meta", field(c, item.meta));
    string_field(out, "tags", field(c, item.tags));
    string_field(out, "timestamp", field(c, item.stamp));
    msgpack::encode_map_hdr(0, out);
}

fn checkpoint(c: const Collection&) -> u8[>..] {
    var n = 0;
    for item in c.docs { if item.active { n++; } }
    var out: u8[>..] = [];
    begin(out, c.generation + 1, c.revision + 1, n, true);
    for item in c.docs { if item.active { encode_document(out, c, item); } }
    return out;
}

fn active_count(c: const Collection&) -> i64 {
    var count = 0;
    for d in c.docs { if d.active { count++; } }
    return count;
}

// A delta points at the immutable checkpoint, never at a WAL tail. When
// replay advanced the revision we must materialize the entire view first.
fn can_delta(c: const Collection&) -> bool {
    if c.generation <= 0 || (c.generation + 1) % 32 == 0 || c.base_items == 0 ||
        c.base_crc < 0 || c.base_crc > 4294967295 || c.base_revision != c.revision ||
        c.chain_bytes > 100663296 || c.data.len > 16777216 { return false; }
    for d in c.docs { if d.dirty { return true; } }
    return false;
}

fn delta(c: const Collection&) -> u8[>..] {
    var removed = 0;
    var upserted = 0;
    for d in c.docs {
        if !d.dirty { continue; }
        if d.active { upserted++; } else { removed++; }
    }
    var out: u8[>..] = [];
    msgpack::encode_array_hdr(8, out);
    msgpack::encode_int(5, out);
    msgpack::encode_int(c.generation + 1, out);
    msgpack::encode_int(c.revision + 1, out);
    schema(out, true);
    msgpack::encode_int(c.generation, out);
    msgpack::encode_int(c.base_crc, out);
    msgpack::encode_array_hdr(removed as! u32, out);
    for d in c.docs { if d.dirty && !d.active { msgpack::encode_str(d.id, out); } }
    msgpack::encode_array_hdr(upserted as! u32, out);
    for d in c.docs { if d.dirty && d.active { encode_document(out, c, d); } }
    return out;
}
