// Local Model2Vec inference. The pins, WordPiece parameters and tensor
// layout refer to a single distribution. Do not parse unverified weights.
namespace embedding;
import std;
import os;
import path;
import crypto;
import binary;
import math;
import json;
import text.unicode;
import .ucd;
import .directory;

const NAME = "potion-code-16M-v2";
const WEIGHTS = "75cf7a6c2171b230ad19b1e7d8e0b1aee86da5a02af8e7cacedd9921d227623c";
const TOKENS = "107bbdcbad4bff1d299b7a4c3a2fb17c52890688b7dd0e4c9deab79d3c4f3d45";
const CONFIG = "148e5691a6fcc553437156859701fba017a1ba5d340b170f17e0f3668fb861a7";
const DIM = 256;
const ROWS = 63457;
const CAPACITY = 131072;
const DATA = 88;

struct Slot {
    offset: i32 = 0,
    length: i32 = 0,
    id: i32 = -1,
}

root struct Model {
    weights: u8[>..],
    slots: Slot[>..],
    names: u8[>..],
    half: f32[>..],
    ready: bool = false,
}

fn asset(dir: const u8[:], ext: const u8[:], size: i64, expected: const u8[:], data: u8[>..]&, error: u8[>..]&) -> bool {
    var file: u8[>..] = [];
    path::join(dir, str(NAME, ".", ext), file);
    data.clear();
    if dir.len == 0 {
        let raw = embedding_assets::resource(ext);
        if raw.len != size { format(error, "Missing embedding asset: ", NAME, ".", ext); return false; }
        var hash: u8[>..] = [];
        crypto::sha256_hex(raw, hash);
        if hash[..] != expected { format(error, "SHA-256 mismatch: ", NAME, ".", ext); return false; }
        data.append(raw);
        return true;
    }
    if stat_kind(file, false) != 1 || stat_size(file, false) != size {
        format(error, "Missing asset or wrong size: ", NAME, ".", ext);
        return false;
    }
    let reader = os_reader::open(file);
    if reader == 0 { error.append("Cannot open embedding asset"); return false; }
    defer os_reader::close(reader);
    while data.len <= size {
        let n = os_reader::read(reader, data, min(262144, size + 1 - data.len));
        if n < 0 { error.append("Cannot read embedding asset"); return false; }
        if n == 0 { break; }
    }
    var actual: u8[>..] = [];
    crypto::sha256_hex(data, actual);
    if data.len != size || actual[..] != expected {
        format(error, "SHA-256 mismatch: ", NAME, ".", ext);
        return false;
    }
    return true;
}

// IEEE 754 binary16 expanded once for every possible input word.
fn expand(h: u32) -> f32 {
    let sign = (h & 32768) << 16;
    let exp = (h >> 10) & 31;
    let frac = h & 1023;
    if exp == 0 {
        let v = (frac as f32) / 16777216.0;
        if sign != 0 { return -v; }
        return v;
    }
    if exp == 31 { return binary::f32_of_bits(sign | 0x7f800000 | (frac << 13)); }
    return binary::f32_of_bits(sign | ((exp + 112) << 23) | (frac << 13));
}

fn index_of(name: const u8[:]) -> i64 {
    return (hash(name) & 131071) as! i64;
}

fn load_dir(model: Model&, dir: const u8[:], error: u8[>..]&) -> bool {
    model.ready = false;
    var document: u8[>..] = [];
    if !asset(dir, "config.json", 59, CONFIG, document, error) ||
        !asset(dir, "tokenizer.json", 1024340, TOKENS, document, error) ||
        !asset(dir, "safetensors", DATA + ROWS * DIM * 2, WEIGHTS, model.weights, error) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(document, nodes, decoded);
    let vocab = json::member(json::member(root, "model"), "vocab");
    guard vocab else { error.append("Invalid tokenizer"); return false; }
    model.slots.clear();
    model.names.clear();
    model.half.clear();
    for _ in CAPACITY { model.slots.push(Slot { .. }); }
    var entry = vocab.first;
    var rows = 0;
    while entry {
        let id, ok = json::as_i64(entry);
        if !ok || id < 0 || id >= ROWS || rows >= ROWS { error.append("Invalid token id"); return false; }
        var i = index_of(entry.key);
        while model.slots[i].id >= 0 { i = (i + 1) % CAPACITY; }
        model.slots[i] = Slot { id: id as! i32, offset: model.names.len as! i32, length: entry.key.len as! i32 };
        model.names.append(entry.key);
        rows++;
        entry .= entry.next;
    }
    if err.len != 0 || rows != ROWS { error.append("Invalid vocabulary size"); return false; }
    for i in 65536 { model.half.push(expand(i as! u32)); }
    model.ready = true;
    return true;
}

fn load(model: Model&, error: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if env("ASTER_EMBEDDING_DIR", dir) && dir.len > 0 { return load_dir(model, dir, error); }
    path::join(resource_dir(), "embedding", dir);
    if stat_kind(dir, false) == 0 { return load_dir(model, "", error); }
    if stat_kind(dir, false) != 2 { error.append("Invalid embedding directory"); return false; }
    return load_dir(model, dir, error);
}

fn lookup(model: const Model&, key: const u8[:]) -> i64 {
    if !model.ready { return -1; }
    var i = index_of(key);
    loop {
        let slot = model.slots[i];
        if slot.id < 0 { return -1; }
        if slot.length == key.len && model.names[slot.offset..slot.offset + slot.length] == key { return slot.id; }
        i = (i + 1) % CAPACITY;
    }
}

fn classify(cp: i64) -> i64, i64 {
    if cp < 128 {
        if cp == 9 || cp == 10 || cp == 13 || cp == 32 { return cp, 2; }
        if cp < 32 || cp == 127 { return cp, 1; }
        if cp >= 'A' && cp <= 'Z' { return cp + 32, 0; }
        if !ascii::is_alnum(cp as! u8) { return cp, 3; }
        return cp, 0;
    }
    var lo = 0;
    var hi = bert_tables::RULES.len / 4;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let i = mid * 4;
        if cp < bert_tables::RULES[i] { hi = mid; }
        else if cp > bert_tables::RULES[i + 1] { lo = mid + 1; }
        else {
            let k = bert_tables::RULES[i + 3];
            let delta = bert_tables::RULES[i + 2];
            if k == 5 { return delta, k; }
            return cp + delta, k;
        }
    }
    return cp, 0;
}

fn ideogram(c: i64) -> bool {
    return (c >= 0x4e00 && c <= 0x9fff) || (c >= 0x3400 && c <= 0x4dbf) ||
        (c >= 0x20000 && c <= 0x2a6df) || (c >= 0x2a700 && c <= 0x2b73f) ||
        (c >= 0x2b740 && c <= 0x2b81f) || (c >= 0x2b920 && c <= 0x2ceaf) ||
        (c >= 0xf900 && c <= 0xfaff) || (c >= 0x2f800 && c <= 0x2fa1f);
}

fn piece(model: const Model&, word: const u8[:], ids: i32[>..]&) {
    if word.len == 0 || ids.len >= 512 { return; }
    if word.len > 400 || unicode::rune_count(word) > 100 { ids.push(1); return; }
    let start = ids.len;
    var pos = 0;
    var key: u8[..402] = "##";
    while pos < word.len {
        var end = word.len;
        var found = -1;
        while end > pos {
            if pos == 0 { found = lookup(model, word[..end]); }
            else {
                key.resize(2);
                key.append(word[pos..end]);
                found = lookup(model, key);
            }
            if found >= 0 { break; }
            end--;
            while end > pos && unicode::is_cont(word[end]) { end--; }
        }
        if found < 0 {
            ids.resize(start);
            ids.push(1);
            return;
        }
        if ids.len < 512 { ids.push(found as! i32); }
        pos = end;
    }
}

// Retain [UNK] until after the truncation and batch-padding steps.
fn tokenize(model: const Model&, text: const u8[:], ids: i32[>..]&) {
    ids.clear();
    if !model.ready { return; }
    var word: u8[>..] = [];
    var pos = 0;
    var chars = 0;
    while pos < text.len && chars < 3584 && ids.len < 512 {
        if pos + 5 <= text.len && chars + 5 <= 3584 && text[pos..pos+5] == "[UNK]" {
            piece(model, word, ids);
            word.clear();
            if ids.len < 512 { ids.push(1); }
            pos += 5;
            chars += 5;
            continue;
        }
        if pos + 5 <= text.len && chars + 5 <= 3584 && text[pos] == '[' &&
            (text[pos+1] | 32) == 'p' && (text[pos+2] | 32) == 'a' &&
            (text[pos+3] | 32) == 'd' && text[pos+4] == ']' &&
            (pos == 0 || !ascii::is_alnum(text[pos-1])) &&
            (pos + 5 == text.len || !ascii::is_alnum(text[pos+5])) {
            piece(model, word, ids);
            word.clear();
            if ids.len < 512 { ids.push(0); }
            pos += 5;
            chars += 5;
            continue;
        }
        var cp: u32 = 0;
        var n = 0;
        chars++;
        if !unicode::decode_rune(text, pos, cp, n) { pos++; continue; }
        pos += n;
        let r, kind = classify(cp);
        if kind == 1 { continue; }
        if kind == 2 || kind == 3 || ideogram(cp) {
            piece(model, word, ids);
            word.clear();
            if kind != 2 {
                unicode::encode_rune(r as! u32, word);
                piece(model, word, ids);
                word.clear();
            }
        } else if kind == 4 {
            let s = r - 0xac00;
            unicode::encode_rune((0x1100 + s / 588) as! u32, word);
            unicode::encode_rune((0x1161 + s % 588 / 28) as! u32, word);
            if s % 28 != 0 { unicode::encode_rune((0x11a7 + s % 28) as! u32, word); }
        } else if kind == 5 {
            let count = bert_tables::EXPANSIONS[r] as i64;
            for i in count { unicode::encode_rune(bert_tables::EXPANSIONS[r + 1 + i] as! u32, word); }
        } else { unicode::encode_rune(r as! u32, word); }
    }
    piece(model, word, ids);
}

fn pool(model: const Model&, ids: const i32[:], out: f32[:], padded: i64 = 0) -> bool {
    if !model.ready || out.len != DIM || ids.len > 512 || padded > 512 { return false; }
    for i in DIM { out[i] = 0.0; }
    var count = 0;
    for t in max(ids.len, padded) {
        let id = if t < ids.len { ids[t] as i64 } else { 0 };
        if id == 1 { continue; }
        if id < 0 || id >= ROWS { return false; }
        let base = DATA + id * DIM * 2;
        for j in DIM {
            let bits = binary::u16le(model.weights, base + 2 * j);
            out[j] += model.half[bits];
        }
        count++;
    }
    if count == 0 { return true; }
    var sq: f32 = 0.0;
    for j in DIM {
        out[j] /= count;
        sq += out[j] * out[j];
    }
    let norm = sqrt(sq);
    if norm > 0.0 {
        for j in DIM { out[j] /= norm; }
    }
    return true;
}

fn encode(model: const Model&, input: const u8[:], out: f32[:]) -> bool {
    var ids: i32[>..] = [];
    tokenize(model, input, ids);
    return pool(model, ids, out);
}

fn dot(a: const f32[:], b: const f32[:]) -> f32 {
    if a.len != b.len { return 0.0; }
    var sum: f32 = 0.0;
    for v, i in a { sum += v * b[i]; }
    return sum;
}
