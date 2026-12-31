namespace retrieval;
import aster_vec;
import aster_os;
import aster_embedding;
import std;
import os;
import path;
import json;
import hash;
import crypto;
import binary;
import text.unicode;
import encoding.msgpack;
import channel;
import math;
import sync;
import .ignore;
import .turn;
import .workspace;
import .value;
import .config;
import .store;
import .phase_log;
import .policy;

// Paths and payloads use offsets into owned buffers. No pointer or slice
// survives a resize. Only the dedicated index worker mutates this state.
struct Chunk {
    path_at: i64,
    path_len: i64,
    text_at: i64,
    size: i64,
    start: i64,
    line: i64,
    last: i64,
    terms_at: i64,
    terms_len: i64,
    words: i64,
    digest: u8[71],
    identity: u8[71],
}

struct IndexedSource {
    first: i64,
    count: i64,
    version: u64[6],
}

root struct Index {
    sources: IndexedSource[>..],
    reads: i64 = 0,
    omitted: i64 = 0,
    chunks: Chunk[>..],
    paths: u8[>..],
    texts: u8[>..],
    terms: u8[>..],
    vectors: f32[>..],
    owner: u8[>..],
    fingerprint: u8[>..],
    generation: u8[>..],
    revision: i64 = 0,
    files: i64 = 0,
    scanned: i64 = 0,
    words: i64 = 0,
    valid_until: i64 = 0,
    partial: bool = false,
    durable: bool = false,
}

fn digest(bytes: const u8[:]) -> u8[71] {
    var hex: u8[>..] = [];
    crypto::sha256_hex(bytes, hex);
    var out: u8[71] = [0; 71];
    for c, i in "sha256:" { out[i] = c; }
    for c, i in hex { out[i+7] = c; }
    return out;
}

fn identity(file: const u8[:], sha: const u8[:], start: i64, end: i64) -> u8[71] {
    var raw = str("aster.workspace.chunk.v1\x00", file, "\x00", sha, "\x00");
    binary::write_u64le(raw, start as! u64);
    binary::write_u64le(raw, end as! u64);
    return digest(raw);
}

fn filename(idx: const Index&, c: const Chunk&) -> const u8[:] {
    return idx.paths[c.path_at..c.path_at + c.path_len];
}

fn content(idx: const Index&, c: const Chunk&) -> const u8[:] {
    return idx.texts[c.text_at..c.text_at + c.size];
}

fn lexical(idx: const Index&, c: const Chunk&) -> const u8[:] {
    return idx.terms[c.terms_at..c.terms_at + c.terms_len];
}

fn excluded(name: const u8[:]) -> bool {
    if name.len == 0 || name == ".." || name == "." || contains(name, '/') || contains(name, '\\') ||
       contains(name, ':') || !config::clean(name) || !unicode::valid_utf8(name) { return true; }
    var low = str(name);
    to_lower(low[..]);
    let s = low[..];
    for denied in split(".git .aster .aster-agent-retrievals .ssh .aws .azure .claude .codex .docker .gnupg .kube node_modules target .next dist build coverage .venv .cache __pycache__ .netrc .npmrc .pypirc .git-credentials auth.json credentials service-account.json service_account.json config.acl", ' ') {
        if s == denied { return true; }
    }
    for ext in split(".pem .key .ppk .p12 .pfx .jks .keystore", ' ') { if ends_with(s, ext) { return true; } }
    for stem in split("id_rsa id_dsa id_ed25519 id_ecdsa", ' ') {
        if s == stem || (starts_with(s, stem) && s.len > stem.len && s[stem.len] == '.') { return true; }
    }
    return (starts_with(s, ".env") || starts_with(s, "credentials.") || starts_with(s, "secrets.")) &&
        !ends_with(s, ".example") && !ends_with(s, ".sample");
}

// Keep generated toolchains out of the retrieval corpus while retaining
// ordinary files placed beside them in a workspace-owned staging directory.
fn generated_subtree(rel: const u8[:]) -> bool {
    for root in [".work/go", ".work/lean", ".work/zig", ".work/rust", ".lake"] {
        if rel == root || (rel.len > root.len && starts_with(rel, root) && rel[root.len] == '/') { return true; }
    }
    return false;
}

fn scan_priority(name: const u8[:]) -> i64 {
    for low in [".work", ".lake", "vendor", "target", "build", "dist", "node_modules"] {
        if name == low { return 1; }
    }
    return 0;
}

// Recheck each component for every read, including reads of previously
// admitted records. Never follow locator metadata or a symlink into a file.
fn read_source(root: const u8[:], rel: const u8[:], out: u8[>..]&) -> bool {
    if rel.len > 4096 || rel == "meta/aster-session.json" || ends_with(rel, "/meta/aster-session.json") ||
        starts_with(rel, "docs/evidence/") { return false; }
    var target = str(root);
    let parts = split(rel, '/');
    for part, i in parts {
        if excluded(part) { return false; }
        target.push('/');
        target.append(part);
        if i + 1 < parts.len && stat_kind(target, false) != 2 { return false; }
    }
    if !store::read_bounded(target, 524288, out) || out.len == 0 || contains(out[..], 0) { return false; }
    return unicode::valid_utf8(out);
}

fn reset(idx: Index&) {
    idx.sources.clear();
    idx.chunks.clear();
    idx.paths.clear();
    idx.texts.clear();
    idx.terms.clear();
    idx.files = 0;
    idx.scanned = 0;
    idx.words = 0;
    idx.partial = false;
    idx.durable = false;
}

fn add_chunk(idx: Index&, file: const u8[:], data: const u8[:], start: i64, end: i64, line: i64, last: i64, sha: const u8[:], keep_empty: bool = false) {
    let slice = data[start..end];
    let tokens = avec::tokenize(slice);
    if tokens.len == 0 && !keep_empty { return; }
    if idx.terms.len + tokens.len > 134217728 || idx.paths.len + file.len > 16777216 {
        idx.partial = true;
        return;
    }
    var words = 1;
    for c in tokens { if c == ' ' { words++; } }
    var d: u8[71] = [0; 71];
    for c, i in sha { d[i] = c; }
    let chunk = Chunk {
        path_at: idx.paths.len, path_len: file.len, text_at: idx.texts.len, size: slice.len,
        start: start, line: line, last: last, terms_at: idx.terms.len, terms_len: tokens.len,
        words: words, digest: d, identity: identity(file, sha, start, end)
    };
    idx.chunks.push(chunk);
    idx.paths.append(file);
    idx.texts.append(slice);
    idx.terms.append(tokens);
    idx.words += words;
}

fn add_file(idx: Index&, file: const u8[:], bytes: const u8[:]) {
    let sha = digest(bytes);
    let before = idx.chunks.len;
    var start = 0;
    var line = 1;
    while start < bytes.len {
        if idx.chunks.len >= 100000 || idx.texts.len >= 67108864 || idx.terms.len >= 134217728 { idx.partial = true; break; }
        var end = start;
        var next = line;
        while end < bytes.len && end - start < 65536 && next - line < 80 {
            if bytes[end] == '\n' { next++; }
            end++;
        }
        while end < bytes.len && end > start && unicode::is_cont(bytes[end]) { end--; }
        if idx.texts.len + end - start > 67108864 {
            idx.partial = true;
            break;
        }
        let last = if bytes[end - 1] == '\n' { next - 1 } else { next };
        add_chunk(idx, file, bytes, start, end, line, last, sha);
        start = end;
        line = next;
    }
    if idx.chunks.len != before { idx.files++; }
}

fn scan(idx: Index&, root: const u8[:], walker: Scanner&, n: i64) {
    let current = walker.dirs[n];
    let depth = current.depth;
    let prefix = str(walker.paths[current.offset..current.offset + current.length]);
    if depth > 48 || prefix.len > 3800 { idx.partial = true; return; }
    let dir = config::join_path(root, prefix);
    var entries: dirscan::Entry[>..] = [];
    if stat_kind(dir, false) != 2 || !dirscan::read(dir, entries) { idx.partial = true; return; }
    sort(entries[..]) { a, b =>
        let ap = scan_priority(a.name[..]);
        let bp = scan_priority(b.name[..]);
        ap < bp || (ap == bp && compare(a.name, b.name) < 0)
    }
    var local: u8[>..] = [];
    if store::read_bounded(config::join_path(dir, ".gitignore"), 65536, local) && walker.rules.len + local.len < 4194304 {
        walker.dirs[n].ignore_at = walker.rules.len;
        walker.dirs[n].ignore_len = local.len;
        walker.rules.append(local[..]);
    }
    for entry in entries {
        if idx.scanned >= 100000 {
            idx.partial = true;
            break;
        }
        let name = entry.name[..];
        if (entry.kind != 1 && entry.kind != 2) || excluded(name) { continue; }
        if walker.wiki_only && (name[0] == '.' || (depth == 0 && (name != "concepts" || entry.kind != 2)) ||
            (entry.kind == 1 && !ends_with(name, ".md"))) { continue; }
        let rel = if prefix.len == 0 { str(name) } else { str(prefix, "/", name) };
        if generated_subtree(rel[..]) { continue; }
        var ignore = rel[..] == "docs/evidence";
        var ancestor = n;
        while ancestor >= 0 && !ignore {
            let rule = walker.dirs[ancestor];
            if rule.ignore_len > 0 {
                let base = if rule.length == 0 { 0 } else { rule.length + 1 };
                ignore = ignored(walker.rules[rule.ignore_at..rule.ignore_at + rule.ignore_len], rel[base..], name);
            }
            ancestor = rule.parent;
        }
        if ignore { continue; }
        if entry.kind == 2 {
            if walker.dirs.len >= 30000 || walker.paths.len >= 16777216 { idx.partial = true; continue; }
            walker.dirs.push(Directory { offset: walker.paths.len, length: rel.len, depth: depth + 1, parent: n, .. });
            walker.paths.append(rel[..]);
        }
        else {
            idx.scanned++;
            if walker.paths.len + rel.len > 16777216 { idx.partial = true; continue; }
            let path = config::join_path(root, rel);
            let info, ok = os::lstat(path);
            if !ok || info.kind != 1 || info.size < 1 || info.size > 524288 { continue; }
            var stamp: u64[6] = [0; 6];
            let valid = filelock::node_stamp(path, info.size, info.mtime, stamp);
            walker.sources.push(Source { offset: walker.paths.len, length: rel.len, size: info.size,
                modified: info.mtime, nanos: filelock::mtime_nanos(stamp), version: stamp, versioned: valid, .. });
            walker.paths.append(rel[..]);
            walker.total += info.size;
        }
    }
}

// Compact forward in the existing buffers. A refresh must not allocate a second corpus.
fn retain(idx: Index&, keep: const bool[:]) {
    var chunks = 0;
    var paths = 0;
    var texts = 0;
    var terms = 0;
    idx.words = 0;
    idx.files = 0;
    for n in idx.sources.len {
        if !keep[n] { continue; }
        let source = idx.sources[n];
        idx.sources[idx.files] = IndexedSource { first: chunks, count: source.count, version: source.version };
        idx.files++;
        for i in source.first..source.first + source.count {
            var c = idx.chunks[i];
            if c.path_at != paths { for j in c.path_len { idx.paths[paths+j] = idx.paths[c.path_at+j]; } }
            if c.text_at != texts { for j in c.size { idx.texts[texts+j] = idx.texts[c.text_at+j]; } }
            if c.terms_at != terms { for j in c.terms_len { idx.terms[terms+j] = idx.terms[c.terms_at+j]; } }
            c.path_at = paths;
            c.text_at = texts;
            c.terms_at = terms;
            paths += c.path_len;
            texts += c.size;
            terms += c.terms_len;
            idx.words += c.words;
            idx.chunks[chunks] = c;
            chunks++;
        }
    }
    while idx.sources.len > idx.files { idx.sources.pop(); }
    while idx.chunks.len > chunks { idx.chunks.pop(); }
    idx.paths.resize(paths, 0);
    idx.texts.resize(texts, 0);
    idx.terms.resize(terms, 0);
}

fn select_sources(idx: Index&, walker: Scanner&, reuse: bool) {
    if walker.total > 67108864 {
        sort(walker.sources[..]) { a,b =>
            a.modified > b.modified || (a.modified == b.modified &&
                (a.nanos > b.nanos || (a.nanos == b.nanos && a.offset < b.offset)))
        }
    }
    var order: i64[>..] = [];
    var keep: bool[>..] = [];
    keep.resize(idx.sources.len, false);
    if reuse {
        for i in idx.sources.len { order.push(i); }
        sort(order[..]) { a,b =>
            compare(filename(idx, idx.chunks[idx.sources[a].first]), filename(idx, idx.chunks[idx.sources[b].first])) < 0
        }
    }
    var available = 67108864;
    for i in walker.sources.len {
        let file = walker.sources[i];
        if file.size > available {
            walker.sources[i].skipped = true;
            idx.omitted++;
            idx.partial = true;
            continue;
        }
        available -= file.size;
        if !file.versioned || order.len == 0 { continue; }
        let rel = walker.paths[file.offset..file.offset + file.length];
        var lo = 0;
        var hi = order.len;
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let old = idx.sources[order[mid]];
            let cmp = compare(filename(idx, idx.chunks[old.first]), rel);
            if cmp == 0 {
                if old.version[..] == file.version[..] {
                    keep[order[mid]] = true;
                    walker.sources[i].reuse = true;
                }
                break;
            }
            if cmp < 0 { lo = mid + 1; } else { hi = mid; }
        }
    }
    retain(idx, keep);
}

fn capture(idx: Index&, root: const u8[:], wiki_only: bool = false) -> u8[71] {
    let reuse = idx.omitted > 0 && root == idx.owner[..] && !wiki_only;
    if !reuse { reset(idx); }
    idx.reads = 0;
    idx.scanned = 0;
    idx.omitted = 0;
    idx.partial = false;
    idx.durable = false;
    var walker = Scanner { wiki_only: wiki_only, .. };
    walker.dirs.push(Directory { offset: 0, length: 0, depth: 0, parent: -1, .. });
    var n = 0;
    while n < walker.dirs.len {
        scan(idx, root, walker, n);
        n++;
    }
    select_sources(idx, walker, reuse);
    var bytes: u8[>..] = [];
    for file in walker.sources {
        if file.skipped || file.reuse { continue; }
        if idx.chunks.len >= 100000 || idx.terms.len >= 134217728 { idx.partial = true; break; }
        let rel = walker.paths[file.offset..file.offset + file.length];
        bytes.clear();
        idx.reads++;
        if !read_source(root, rel, bytes) { continue; }
        let first = idx.chunks.len;
        add_file(idx, rel, bytes);
        if idx.chunks.len > first {
            idx.sources.push(IndexedSource { first: first, count: idx.chunks.len - first, version: file.version });
        }
    }
    var ids: u8[>..] = [];
    for chunk in idx.chunks { ids.append(chunk.identity[..]); }
    return digest(ids);
}

fn write_generation(idx: const Index&, gen: const u8[:]) -> bool {
    let collection = config::join_path(gen, "collection");
    let segments = config::join_path(collection, "segments");
    if !store::private_dir(collection) || !store::private_dir(segments) || !store::private_dir(config::join_path(collection, "wal")) ||
        !store::private_dir(config::join_path(collection, "indexes")) { return false; }
    let rev = (idx.chunks.len + 255) / 256;
    var blob: u8[>..] = [];
    avec::begin(blob, 2, rev, idx.chunks.len);
    var manifest = str("{\"schemaVersion\":3,\"lexicalEngine\":\"aster_vec_fts_v1\",\"catalogRevision\":", idx.revision, ",\"sourceRevision\":", idx.revision, ",\"chunks\":[");
    for c, i in idx.chunks {
        let pk = str("d", i);
        let text = content(idx, c);
        let file = filename(idx, c);
        let sha = digest(text);
        avec::append_body(blob, pk, lexical(idx, c));
        if i > 0 { manifest.push(','); }
        format(manifest, "{\"id\":\"", c.identity[..], "\",\"pk\":\"", pk[..], "\",\"path\":", value::quoted(file)[..],
            ",\"language\":null,\"startLine\":", c.line, ",\"endLine\":", c.last, ",\"startByte\":", c.start, ",\"endByte\":", c.start + c.size,
            ",\"contentDigest\":\"", c.digest[..], "\",\"textDigest\":\"", sha[..], "\",\"sourceRevision\":", idx.revision, ",\"text\":");
        json::format_string(manifest, text);
        manifest.push('}');
    }
    manifest.append("]}");
    if manifest.len > 268435456 { return false; }
    return store::write_private(config::join_path(collection, ".aster-vec.lock"), "") &&
        store::write_private(config::join_path(segments, "snapshot-00000000000000000002.bin"), blob) &&
        store::write_private(config::join_path(collection, "manifest.json"), avec::manifest(blob, 2, rev)) &&
        store::write_private(config::join_path(gen, "manifest.json"), manifest);
}

fn safe_generation(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 128 { return false; }
    for c in name { if !ascii::is_alnum(c) && c != '-' && c != '_' { return false; } }
    return true;
}

fn pointer(root: const u8[:]) -> u8[>..] {
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(root, "CURRENT"), 160, raw) { return str(""); }
    if !safe_generation(trim(raw[..])) { return str(""); }
    return str(trim(raw[..]));
}

fn segment_name(generation: i64) -> u8[>..] {
    let digits = str(generation);
    return str("snapshot-", "00000000000000000000"[..20 - digits.len], digits[..], ".bin");
}

// Only use disk postings matched against freshly admitted local sources.
// A corrupt or unrecognized snapshot cannot widen the admission set.
fn read_generation(idx: Index&, gen: const u8[:]) -> bool {
    if !policy::index_complete(idx.partial, idx.chunks.len) || stat_kind(gen, false) != 2 { return false; }
    let dir = config::join_path(gen, "collection");
    let segments = config::join_path(dir, "segments");
    if stat_kind(dir, false) != 2 || stat_kind(segments, false) != 2 { return false; }
    let handle = filelock::acquire(config::join_path(dir, ".aster-vec.lock"), false);
    if handle == 0 { return false; }
    defer filelock::release(handle);
    var outer: u8[>..] = [];
    var inner: u8[>..] = [];
    if !store::read_bounded(config::join_path(gen, "manifest.json"), 268435456, outer) ||
        !store::read_bounded(config::join_path(dir, "manifest.json"), 65536, inner) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let record, err = json::parse(inner, nodes, strings);
    if err.len > 0 || value::number(record, "format_version") != 4 || value::text(record, "collection_name") != "workspace_lexical" ||
        value::text(record, "schema_digest") != "3c35201b" || value::number(record, "wal_ops_since_checkpoint") != 0 { return false; }
    let g = value::number(record, "generation");
    let rev = value::number(record, "revision");
    if g < 1 || rev < 0 || rev != value::number(record, "checkpoint_revision") { return false; }
    var blob: u8[>..] = [];
    if !store::read_bounded(config::join_path(segments, segment_name(g)), 167772160, blob) ||
        hash::crc32(blob) != value::number(record, "docs_checksum", -1) { return false; }
    var dec = msgpack::decoder_new(blob);
    if avec::read_header(dec, g, rev) != idx.chunks.len { return false; }
    var doc: json::Node[>..] = [];
    var raw: u8[>..] = [];
    let manifest, fail = json::parse(outer, doc, raw);
    let chunks = json::member(manifest, "chunks");
    guard chunks else { return false; }
    if fail.len > 0 || value::number(manifest, "schemaVersion") != 3 || value::text(manifest, "lexicalEngine") != "aster_vec_fts_v1" ||
       !value::is_array(chunks) { return false; }
    var i = 0;
    json::each(chunks) { item =>
        if i >= idx.chunks.len { return false; }
        let c = idx.chunks[i];
        let text = content(idx, c);
        let h = digest(text);
        if value::text(item, "id") != c.identity[..] || value::text(item, "path") != filename(idx, c) ||
            value::text(item, "textDigest") != h[..] || value::text(item, "text") != text ||
            value::text(item, "contentDigest") != c.digest[..] || value::number(item, "startByte", -1) != c.start ||
            value::number(item, "endByte") != c.start + c.size || value::text(item, "pk") != str("d", i)[..] { return false; }
        i++;
    }
    if i != idx.chunks.len { return false; }
    var seen: u8[>..] = [];
    for _ in i { seen.push(0); }
    for _ in i {
        var pk: u8[>..] = [];
        var body: u8[>..] = [];
        if !avec::read_body(dec, pk, body) || pk.len < 2 || pk.len > 7 || pk[0] != 'd' { return false; }
        var n = 0;
        for ch in pk[1..] {
            if !ascii::is_digit(ch) { return false; }
            n = n * 10 + ch - '0';
        }
        if n >= i || seen[n] != 0 || body[..] != lexical(idx, idx.chunks[n]) { return false; }
        seen[n] = 1;
    }
    if dec.pos != blob.len { return false; }
    idx.revision = value::number(manifest, "catalogRevision");
    return idx.revision > 0 && idx.revision < 9223372036854775807;
}

fn publish(idx: Index&, root: const u8[:], trace: const u8[:] = "", session: const u8[:] = "") -> bool {
    if !policy::index_complete(idx.partial, idx.chunks.len) || !store::private_dir(root) { return false; }
    let lock_path = config::join_path(root, ".index.lock");
    if stat_kind(lock_path, false) == 0 && !append_file(lock_path, "") { return false; }
    let guard_handle = filelock::acquire(lock_path, true);
    if guard_handle == 0 { return false; }
    defer filelock::release(guard_handle);
    let lookup = clock_ns();
    let old = pointer(root);
    phases::finish(trace, "catalog_read", lookup, session, "", str("found=", old.len > 0));
    let current = config::join_path(root, "CURRENT");
    if old.len > 0 {
        let path = config::join_path(root, old);
        if read_generation(idx, path) {
            idx.generation.clear();
            idx.generation.append(old[..]);
            return true;
        }
        // An existing Rust generation is left untouched during comparisons.
        if !starts_with(old[..], "generation-k-") { return false; }
    } else if stat_kind(current, false) != 0 { return false; }
    idx.revision++;
    let name = str("generation-k-", idx.revision, "-", store::unique()[..]);
    let folder = config::join_path(root, name);
    if !os_detail::make_dir_exclusive(folder) { return false; }
    if !chmod(folder, 448) || !write_generation(idx, folder) || !read_generation(idx, folder) ||
        pointer(root)[..] != old[..] || !store::write_private(current, str(name[..], "\n")) {
        remove_dir_all(folder);
        return false;
    }
    idx.generation.clear();
    idx.generation.append(name[..]);
    return true;
}

struct Rank {
    doc: i64,
    score: f64,
}

fn sort_rank(items: Rank[>..]&) {
    sort(items[..]) { a, b => a.score > b.score || (a.score == b.score && a.doc < b.doc) }
}

fn refresh_catalog(idx: Index&, root: const u8[:], location: const u8[:], trace: const u8[:], session: const u8[:]) {
    let prev = idx.durable;
    let began = clock_ns();
    let hash = capture(idx, root);
    phases::finish(trace, "catalog_build_compute", began, session, "", str("files=", idx.files, " chunks=", idx.chunks.len));
    // Recheck partial membership on every query. Reuse vectors only when
    // the ordered chunk identities still match and no durable catalog exists.
    if !prev && idx.partial && root == idx.owner[..] && hash[..] == idx.fingerprint[..] { return; }
    let base = if location.len > 0 { str(location) } else { config::join_path(root, ".aster/index") };
    // A skipped subtree may leave every visible chunk unchanged.
    if prev && policy::index_complete(idx.partial, idx.chunks.len) && root == idx.owner[..] &&
        hash[..] == idx.fingerprint[..] && idx.generation[..] == pointer(base)[..] {
        idx.durable = true;
        return;
    }
    idx.owner.clear();
    idx.owner.append(root);
    idx.fingerprint.clear();
    idx.fingerprint.append(hash[..]);
    idx.generation.clear();
    idx.vectors.clear();
    idx.durable = publish(idx, base, trace, session);
}

fn refresh(idx: Index&, root: const u8[:], model: const embedding::Model&, location: const u8[:] = "",
           trace: const u8[:] = "", session: const u8[:] = "", embed: bool = true) {
    let scan = idx.partial || root != idx.owner[..] || clock_ns() >= idx.valid_until;
    if scan { refresh_catalog(idx, root, location, trace, session); }
    let encode = embed && model.ready && idx.vectors.len != idx.chunks.len * 256;
    if encode {
        idx.vectors.clear();
        for c in idx.chunks {
            var vec: f32[256] = [0.0; 256];
            if !embedding::encode(model, content(idx, c), vec[..]) { idx.vectors.clear(); return; }
            idx.vectors.append(vec[..]);
        }
    }
    if scan {
        idx.valid_until = clock_ns() + 2000000000;
    }
}

// Score terms in two passes. Document frequency counts each matching
// chunk once even if a term occurs many times in a code identifier.
fn in_scope(file: const u8[:], scope: const u8[:]) -> bool {
    return scope.len == 0 || file == scope || (file.len > scope.len && starts_with(file, scope) && path::is_sep(file[scope.len]));
}

fn bm25(idx: const Index&, query: const u8[:], out: Rank[>..]&, scope: const u8[:] = "") {
    let tokens = avec::tokenize(query);
    let words = split(tokens[..], ' ');
    let count = min(words.len, 32);
    if count == 0 || idx.chunks.len == 0 || idx.words == 0 { return; }
    var df: i64[32] = [0; 32];
    var weights: i64[32][>..] = [];
    for c in idx.chunks {
        var freq: i64[32] = [0; 32];
        each_split(lexical(idx, c), ' ') { word =>
            for i in count {
                if words[i] == word {
                    if freq[i] == 0 { df[i]++; }
                    freq[i]++;
                    break;
                }
            }
        }
        weights.push(freq);
    }
    let n = idx.chunks.len;
    let avg: f64 = (idx.words as f64) / n;
    for c, i in idx.chunks {
        if !in_scope(filename(idx, c), scope) { continue; }
        var score: f64 = 0.0;
        let size = 1.2 * (0.25 + 0.75 * c.words / avg);
        for j in count {
            let tf = weights[i][j];
            if tf != 0 {
                let idf = log(1.0 + (n - df[j] + 0.5) / (df[j] + 0.5));
                score += idf * (tf * 2.2) / (tf + size);
            }
        }
        if score > 0.0 { out.push(Rank { doc: i, score: score }); }
    }
    sort_rank(out);
}

fn semantic(idx: const Index&, model: const embedding::Model&, query: const u8[:], out: Rank[>..]&, scope: const u8[:] = "") -> bool {
    if !model.ready || idx.vectors.len != idx.chunks.len * 256 { return false; }
    var q: f32[256] = [0.0; 256];
    if !embedding::encode(model, query, q[..]) { return false; }
    for i in idx.chunks.len {
        if !in_scope(filename(idx, idx.chunks[i]), scope) { continue; }
        let score = embedding::dot(q[..], idx.vectors[i * 256..i * 256 + 256]);
        if score > 0.0 { out.push(Rank { doc: i, score: score }); }
    }
    sort_rank(out);
    return true;
}

struct Hit {
    exact: i64 = 0,
    lexical: i64 = 0,
    semantic: i64 = 0,
    score: f64 = 0.0,
}

fn channel_rank(data: u8[>..]&, name: const u8[:], rank: i64) {
    if rank == 0 { return; }
    if data.len > 0 { data.push(','); }
    format(data, "{\"channel\":\"", name, "\",\"rank\":", rank, "}");
}

struct SourceReads {
    files: i64 = 0,
    bytes: i64 = 0,
    failed: i64 = 0,
}

// Number the exact verified lines. Ellipses only mark cuts inside a line,
// including cuts at the byte limit of a chunk or a multibyte code point.
fn numbered(live: const u8[:], at: i64, snippet: const u8[:], start: i64, out: u8[>..]&) -> bool {
    var pos = 0;
    var line = start;
    var clipped = false;
    while pos < snippet.len {
        let begin = pos;
        while pos < snippet.len && snippet[pos] != '\n' { pos++; }
        var end = pos;
        if end > begin && snippet[end - 1] == '\r' { end--; }
        let digits = str(line);
        format(out, "\n", "      "[..max(0, 6 - digits.len)], digits[..], " | ");
        if begin == 0 && at > 0 && live[at - 1] != '\n' { out.append("..."); clipped = true; }
        out.append(snippet[begin..end]);
        if pos == snippet.len && at + pos < live.len && live[at+pos] != '\n' && live[at+pos] != '\r' {
            out.append("...");
            clipped = true;
        }
        pos++; line++;
    }
    return clipped;
}

fn render_hit(idx: const Index&, job: const agent::SearchJob&, c: const Chunk&, hit: Hit, order: i64,
        body: u8[>..]&, rows: u8[>..]&, reads: SourceReads&) -> bool {
    let file = filename(idx, c);
    var live: u8[>..] = [];
    let ok = read_source(job.workspace, file, live);
    reads.files++;
    reads.bytes += live.len;
    if !ok || digest(live)[..] != c.digest[..] { reads.failed++; return false; }
    let text = content(idx, c);
    let found = find(text, job.query[..]);
    var from = max(0, found - 512);
    while from > 0 && unicode::is_cont(text[from]) { from--; }
    let snippet = unicode::truncate_utf8(text[from..], 3072);
    var start = c.line;
    for b in text[..from] { if b == '\n' { start++; } }
    var end = start;
    for b, i in snippet { if b == '\n' && i + 1 < snippet.len { end++; } }
    let discarded = unicode::rune_count(text) - unicode::rune_count(snippet);
    var evidence: u8[>..] = [];
    let clipped = numbered(live, c.start + from, snippet, start, evidence);
    var channels: u8[>..] = [];
    channel_rank(channels, "exact", hit.exact);
    channel_rank(channels, "lexical", hit.lexical);
    channel_rank(channels, "semantic", hit.semantic);
    if order > 0 { rows.push(','); }
    else if job.lexical { format(body, "BM25 results for: ", job.query[..]); }
    else if job.vector_only { body.append("Semantic results"); }
    else { body.append("Hybrid results"); }
    format(body, "\n\n", order + 1, ". ", file, ":", start, "-", end, evidence[..]);
    format(rows, "{\"chunk_id\":\"", c.identity[..], "\",\"path\":", value::quoted(file)[..], ",\"start_line\":", start,
        ",\"end_line\":", end, ",\"chunk_start_line\":", c.line, ",\"chunk_end_line\":", c.last, ",\"snippet_truncated\":",
        clipped || discarded > 0, ",\"discarded_chars\":", discarded, ",\"source_revision\":", idx.revision, ",\"fused_score\":");
    json::format_number(rows, hit.score);
    format(rows, ",\"rerank_score\":null,\"redundancy_score\":null,\"exact_identifier\":", hit.exact > 0,
        ",\"channels\":[", channels[..], "],\"digest_verified\":true,\"content_digest\":\"", c.digest[..], "\",\"text\":");
    json::format_string(rows, evidence);
    rows.push('}');
    return true;
}

fn status(data: u8[>..]&, name: const u8[:], count: i64) {
    if data.len > 0 { data.push(','); }
    format(data, "{\"channel\":\"", name, "\",\"candidateCount\":", min(count, 64), ",\"truncated\":", count > 64, ",\"fallback\":null}");
}

fn search(idx: Index&, model: const embedding::Model&, enabled: bool, job: const agent::SearchJob&,
        output: u8[>..]&, metadata: u8[>..]&, trace: const u8[:] = "") {
    let channels_start = clock_ns();
    var lexical_hits: Rank[>..] = [];
    var vector_hits: Rank[>..] = [];
    if !job.vector_only { bm25(idx, job.query, lexical_hits, job.scope); }
    phases::finish(trace, "lexical_query", channels_start, job.session, job.operation, str("candidates=", lexical_hits.len));
    let embedding_start = clock_ns();
    let ready = !job.lexical && semantic(idx, model, job.query, vector_hits, job.scope);
    if !job.lexical && model.ready {
        phases::finish(trace, "embedding_request", embedding_start, job.session, job.operation, str("success=", ready));
    }
    var hits: Hit[>..] = [];
    var exact = 0;
    for c in idx.chunks {
        var hit = Hit { .. };
        if !job.vector_only && !job.lexical && in_scope(filename(idx, c), job.scope) && find(content(idx, c), job.query[..]) >= 0 {
            exact++;
            if exact <= 64 { hit.exact = exact; hit.score = 1.0 / (60 + exact); }
        }
        hits.push(hit);
    }
    phases::finish(trace, "candidate_channels", channels_start, job.session, job.operation,
                   str("exact=", exact, " lexical=", lexical_hits.len, " semantic=", vector_hits.len));
    let fusion = clock_ns();
    for r, i in lexical_hits {
        if i == 64 { break; }
        hits[r.doc].lexical = i + 1;
        hits[r.doc].score += 1.0 / (61 + i);
    }
    for r, i in vector_hits {
        if i == 64 { break; }
        hits[r.doc].semantic = i + 1;
        hits[r.doc].score += 1.0 / (61 + i);
    }
    var fused: Rank[>..] = [];
    for hit, i in hits { if hit.score > 0.0 { fused.push(Rank { doc: i, score: hit.score }); } }
    sort_rank(fused);
    phases::finish(trace, "fusion_rerank", fusion, job.session, job.operation, str("fused=", fused.len));
    let verify_start = clock_ns();
    var reads = SourceReads { .. };
    var rows: u8[>..] = [];
    var anchors: u8[>..] = [];
    var selected: i64[>..] = [];
    var count = 0;
    for r in fused {
        if count >= job.limit || output.len > 28000 { break; }
        let c = idx.chunks[r.doc];
        let path = filename(idx, c);
        var duplicates = 0;
        for old in selected { if filename(idx, idx.chunks[old]) == path { duplicates++; } }
        if duplicates >= 2 { continue; }
        if !render_hit(idx, job, c, hits[r.doc], count, output, rows, reads) {
            idx.valid_until = 0;
            continue;
        }
        if duplicates == 0 {
            if anchors.len > 0 { anchors.push(','); }
            json::format_string(anchors, path);
        }
        selected.push(r.doc);
        count++;
    }
    phases::finish(trace, "source_verification", verify_start, job.session, job.operation,
        str("read_files=", reads.files, " read_bytes=", reads.bytes, " failed_reads=", reads.failed, " returned_hits=", count));
    if count == 0 && job.lexical { format(output, "BM25 results for: ", job.query[..], "\nNo verified matches."); }
    else if count == 0 && job.vector_only {
        output.append(if ready { "Semantic search returned no verified matches." } else { "Local embedding unavailable. Use hybrid search." });
    } else if count == 0 { output.append("Hybrid search returned no verified matches."); }
    else { format(output, "\n\n", count, " current-source-verified result(s)"); }
    var channels: u8[>..] = [];
    status(channels, "exact", exact);
    status(channels, "lexical", lexical_hits.len);
    if ready { status(channels, "semantic", vector_hits.len); }
    let phase = if ready { "ready" } else if enabled { "unavailable" } else { "disabled" };
    let provider = if ready { """{"provider":"light","modelId":"potion-code-16M-v2","dimensions":256}""" } else { "null" };
    let engine = if idx.durable { "aster_vec_fts_v1" } else { "portable_bm25_v1" };
    let kind = if idx.durable { "persistent_aster_vec_fts" } else { "memory" };
    format(metadata, "{\"algorithm\":\"rrf_k60\",\"lexical_engine\":\"", engine, "\",\"index_kind\":\"", kind,
        "\",\"catalog_revision\":", idx.revision, ",\"source_revision\":", idx.revision,
        ",\"semantic_status\":{\"phase\":\"", phase, "\",\"model\":", provider, ",\"indexedFiles\":", if ready { idx.files } else { 0 },
        ",\"coverageBps\":", if ready && idx.files > 0 && !idx.partial { 10000 } else { 0 }, ",\"totalFiles\":", idx.files,
        ",\"scannedFiles\":", idx.scanned,
        ",\"readFiles\":", idx.reads, ",\"omittedFiles\":", idx.omitted, ",\"textBudgetBytes\":67108864",
        "},\"channels\":[", channels[..], "],\"truncated\":", idx.partial || count < fused.len, ",\"source_anchors\":[", anchors[..],
        "],\"results\":[", rows[..], "],\"returned_results\":", count, "}");
}

const SCHEMA = "aster.acp.workspace-search.v1";

fn valid_query(q: const u8[:]) -> bool {
    return q.len <= 2048 && !contains(q, 0) && trim(q).len != 0;
}

// Take counts on the same worker that owns the catalog and vector buffers.
// Report partial scans explicitly, without inferring full source coverage.
fn catalog_status(idx: const Index&, enabled: bool, loaded: bool, queued: i64 = 0) -> u8[>..] {
    let ready = enabled && loaded && idx.vectors.len == idx.chunks.len * 256;
    let phase = if !enabled { "disabled" } else if ready { "ready" } else { "unavailable" };
    let engine = if idx.durable { "aster_vec_fts_v1" } else { "portable_bm25_v1" };
    return str("{\"phase\":\"", phase, "\",\"catalog_revision\":", idx.revision,
        ",\"source_revision\":", idx.revision, ",\"vector_revision\":", if ready { idx.revision } else { 0 },
        ",\"eligible_files\":", idx.files, ",\"catalog_files\":", idx.files, ",\"catalog_chunks\":", idx.chunks.len,
        ",\"indexed_files\":", if ready { idx.files } else { 0 },
        ",\"indexed_chunks\":", if ready { idx.chunks.len } else { 0 },
        ",\"coverage_bps\":", if ready && idx.files > 0 && !idx.partial { 10000 } else { 0 },
        ",\"queue_depth\":", queued, ",\"vector_records\":", idx.vectors.len / 256, ",\"vector_bytes\":", idx.vectors.len * 4,
        ",\"partial\":", idx.partial, ",\"lexical_engine\":\"", engine, "\"}");
}

thread_fn worker(ch: channel::Channel<agent::SearchJob>, enabled: bool, location: u8[..4096], trace: u8[..4096]) {
    var idx = Index { .. };
    var model = embedding::Model { .. };
    var load_error: u8[>..] = [];
    loop {
        // K 0.9.2 limits native task frames. Suspend on the encoded bytes
        // and expand the fixed-size job only after the receive completes.
        var bytes: u8[>..] = [];
        if !channel::recv_async(channel::ByteChannel { id: ch.id }, bytes).join() { break; }
        let jobs, ok = from_bytes<agent::SearchJob[>..]>(bytes);
        if !ok || jobs.len != 1 { break; }
        let job = jobs[0];
        if job.query.len == 0 && channel::is_closed(ch) { continue; }
        let admitted = clock_ns();
        if job.query.len == 0 || idx.owner[..] != job.workspace[..] || admitted >= idx.valid_until {
            phases::finish(trace, "catalog_build_queue", job.queued, job.session);
        }
        // Session warm-up publishes the lexical catalog. Only a semantic
        // query or an explicit SDK status request needs model weights.
        let embed = enabled && !job.lexical && (job.query.len > 0 || job.replies.id != 0);
        if embed && !model.ready && load_error.len == 0 {
            let load_start = clock_ns();
            embedding::load(model, load_error);
            phases::finish(trace, "bundled_model_load", load_start, job.session, "", str("success=", model.ready));
        }
        refresh(idx, job.workspace, model, location, trace, job.session, embed);
        if job.query.len == 0 {
            if job.replies.id != 0 { channel::try_send(job.replies, catalog_status(idx, enabled, model.ready, channel::len(ch))); }
            continue;
        }
        var output: u8[>..] = [];
        var metadata: u8[>..] = [];
        phases::finish(trace, "catalog_admission", admitted, job.session, job.operation, str("persistent=", idx.durable));
        search(idx, model, enabled, job, output, metadata, trace);
        phases::finish(trace, "workspace_search", job.queued, job.session, job.operation);
        if job.replies.id != 0 { channel::try_send(job.replies, output); }
        else {
            let result = str("{\"schema\":\"", SCHEMA, "\",\"sessionId\":", value::quoted(job.session)[..],
                ",\"operationId\":", value::quoted(job.operation)[..], ",\"cwd\":", value::quoted(job.workspace)[..],
                ",\"output\":", value::quoted(output)[..], ",\"metadata\":", metadata[..], "}");
            agent::post(agent::Event { kind: agent::SEARCH_RESULT, key: job.key[..], data: result[..], .. });
        }
    }
}

fn invoke(run: const agent::Run&, args: json::Node?, out: u8[>..]&) -> bool {
    let q = value::text(args, "query");
    let limit = value::number(args, "limit", 8);
    if !valid_query(q) || limit < 1 || limit > 50 { out.append("Invalid workspace search request"); return false; }
    if run.search.id == 0 { out.append("Permission denied for workspace search"); return false; }
    let replies = channel::open_bytes(1);
    defer channel::release(replies);
    defer channel::close(replies);
    var job = agent::SearchJob { queued: clock_ns(), session: run.session, limit: limit, replies: replies, .. };
    job.lexical = value::text(args, "mode") == "bm25";
    job.vector_only = value::text(args, "mode") == "semantic";
    if job.vector_only && !run.host.semantic { out.append("Semantic search disabled. Use hybrid search."); return false; }
    let path_arg = value::text(args, "path");
    if path_arg.len != 0 && path_arg != "." {
        var resolved: u8[>..] = [];
        // The session index contains only workspace files. Never truncate
        // an external path into an unrelated scope or a whole-index search.
        if !tools::resolve_for(run, path_arg, false, resolved) || !tools::inside(run.workspace, resolved) ||
           resolved.len > run.workspace.len + job.scope.cap + 1 {
            out.append("Invalid search scope"); return false;
        }
        if resolved.len > run.workspace.len { job.scope.append(resolved[run.workspace.len+1..]); }
    }
    job.workspace.append(run.workspace[..]);
    job.query.append(q);
    if channel::try_send(run.search, job) != 1 { out.append("Workspace index busy"); return false; }
    let start = clock_ns();
    while !sync::cancel_token_is_canceled(run.cancel) && clock_ns() - start < 60000000000 {
        let status = channel::try_recv(replies, out);
        if status > 0 { return !job.vector_only || !starts_with(out[..], "Local embedding unavailable."); }
        if status < 0 { break; }
        sleep_ms(5);
    }
    out.append("Workspace search interrupted");
    return false;
}
