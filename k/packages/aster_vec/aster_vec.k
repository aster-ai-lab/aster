namespace avec;
import std;
import encoding.msgpack;
import hash;
import math;
import text.unicode;
import .lexical;
import .durable;

// The four fields of the canonical Aster Vec schema. A format version,
// generation and revision always precede the schema in a full snapshot.
fn schema(out: u8[>..]&, durable: bool = false) {
    msgpack::encode_array_hdr(4, out);
    msgpack::encode_str(if durable { "durable_memory" } else { "workspace_lexical" }, out);
    msgpack::encode_array_hdr(if durable { 6 } else { 1 }, out);
    msgpack::encode_array_hdr(5, out);
    msgpack::encode_str(if durable { "content" } else { "body" }, out);
    msgpack::encode_str("String", out);
    msgpack::encode_bool(false, out);
    msgpack::encode_uint(0, out);
    msgpack::encode_array_hdr(4, out);
    msgpack::encode_str("Fts", out);
    msgpack::encode_str("Undefined", out);
    msgpack::encode_str("Undefined", out);
    msgpack::encode_map_hdr(2, out);
    msgpack::encode_str("filters", out);
    msgpack::encode_array_hdr(1, out);
    msgpack::encode_str("lowercase", out);
    msgpack::encode_str("tokenizer_name", out);
    msgpack::encode_str("whitespace", out);
    if durable {
        for key in ["tags", "importance", "memory_type", "timestamp", "meta"] {
            msgpack::encode_array_hdr(5, out);
            msgpack::encode_str(key, out);
            msgpack::encode_str(if key == "importance" { "Float" } else { "String" }, out);
            msgpack::encode_bool(true, out);
            msgpack::encode_uint(0, out);
            msgpack::encode_nil(out);
        }
    }
    msgpack::encode_array_hdr(0, out);
    msgpack::encode_uint(0, out);
}

fn begin(out: u8[>..]&, generation: i64, revision: i64, count: i64, durable: bool = false) {
    msgpack::encode_array_hdr(5, out);
    msgpack::encode_int(4, out);
    msgpack::encode_int(generation, out);
    msgpack::encode_int(revision, out);
    schema(out, durable);
    msgpack::encode_array_hdr(count as! u32, out);
}

fn append_body(out: u8[>..]&, pk: const u8[:], text: const u8[:]) {
    msgpack::encode_array_hdr(5, out);
    msgpack::encode_str(pk, out);
    msgpack::encode_f32(0.0, out);
    msgpack::encode_nil(out);
    msgpack::encode_map_hdr(1, out);
    msgpack::encode_str("body", out);
    msgpack::encode_map_hdr(1, out);
    msgpack::encode_str("String", out);
    msgpack::encode_str(text, out);
    msgpack::encode_map_hdr(0, out);
}

fn manifest(blob: const u8[:], generation: i64, revision: i64) -> u8[>..] {
    return str("{\"format_version\":4,\"collection_name\":\"workspace_lexical\",\"schema_digest\":\"3c35201b\",\"generation\":", generation,
        ",\"revision\":", revision, ",\"checkpoint_revision\":", revision, ",\"wal_active_seq\":2,\"wal_checkpoint_seq\":1,",
        "\"wal_ops_since_checkpoint\":0,\"wal_bytes_since_checkpoint\":0,\"docs_checksum\":", hash::crc32(blob), "}");
}

fn matches(dec: msgpack::Decoder&, s: const u8[:]) -> bool {
    var n = 0;
    if !msgpack::read_str_len(dec, n) || n != s.len || n > dec.data.len - dec.pos ||
        dec.data[dec.pos..dec.pos + n] != s { return false; }
    dec.pos += n;
    return true;
}

fn read_header(dec: msgpack::Decoder&, generation: i64, revision: i64, durable: bool = false) -> i64 {
    var n: u32 = 0;
    var v = 0;
    if !msgpack::decode_array_hdr(dec, n) || n != 5 || !msgpack::decode_int(dec, v) || v != 4 ||
        !msgpack::decode_int(dec, v) || v != generation || !msgpack::decode_int(dec, v) || v != revision { return -1; }
    var raw: u8[>..] = [];
    schema(raw, durable);
    if raw.len > dec.data.len - dec.pos || raw[..] != dec.data[dec.pos..dec.pos + raw.len] { return -1; }
    dec.pos += raw.len;
    if !msgpack::decode_array_hdr(dec, n) { return -1; }
    return n;
}

fn read_body(dec: msgpack::Decoder&, pk: u8[>..]&, text: u8[>..]&) -> bool {
    var n: u32 = 0;
    var score: f32 = 0.0;
    return msgpack::decode_array_hdr(dec, n) && n == 5 && msgpack::decode_str(dec, pk) &&
        msgpack::decode_f32(dec, score) && msgpack::skip_value(dec) &&
        msgpack::decode_map_hdr(dec, n) && n == 1 && matches(dec, "body") &&
        msgpack::decode_map_hdr(dec, n) && n == 1 && matches(dec, "String") && msgpack::decode_str(dec, text) &&
        msgpack::decode_map_hdr(dec, n) && n == 0 && unicode::valid_utf8(text);
}
