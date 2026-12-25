// The dispatcher can reuse a decoded collection across read requests. A
// manifest match alone is insufficient: check every source byte under the
// same collection lock, even on filesystems with coarse timestamps.
namespace memory;
import std;
import os;
import aster_vec;
import aster_os;
import .config;
import .store;
import .memory_record;

struct Source {
    path: avec::Span,
    bytes: avec::Span,
    missing: bool,
}

struct Posting { start: i64, end: i64, doc: i64 }

struct TermGroup { start: i64, end: i64, through: i64 }
struct TermScore { doc: i64, value: f64 }

root struct View {
    root: u8[>..] = [],
    observing: bool = false,
    keep_files: bool = false,
    pins: u64[>..] = [],
    sources: Source[>..] = [],
    bytes: u8[>..] = [],
    projection: u8[>..] = [],
    spans: avec::Span[>..] = [],
    groups: TermGroup[>..] = [],
    scores: TermScore[>..] = [],
    postings: Posting[>..] = [],
    terms: u8[>..] = [],
    lengths: i64[>..] = [],
    total: i64 = 0,
    indexed: bool = false,
}

fn close_sources(view: View&) {
    for pin in view.pins { filelock::close_source(pin); }
    view.pins.clear();
}

fn invalidate(view: View&, c: avec::Collection&) {
    close_sources(view);
    view.root.clear();
    view.sources.clear();
    view.bytes.clear();
    view.projection.clear();
    view.spans.clear();
    view.groups.clear();
    view.scores.clear();
    view.postings.clear();
    view.terms.clear();
    view.lengths.clear();
    view.total = 0;
    view.indexed = false;
    view.observing = false;
    c.docs.clear();
    c.data.clear();
    c.revision = 0;
    c.generation = 0;
    c.sequence = 0;
    c.base_crc = -1;
    c.base_revision = -1;
    c.base_items = 0;
    c.chain_bytes = 0;
}

fn remember(view: View&, file: const u8[:], data: const u8[:], missing: bool = false) {
    if !view.observing { return; }
    if view.sources.len >= 64 || view.bytes.len + file.len + data.len > 4194304 {
        view.observing = false;
        return;
    }
    let a = view.bytes.len;
    view.bytes.append(file);
    let b = view.bytes.len;
    view.bytes.append(data);
    view.sources.push(Source { path: avec::Span { start: a, end: b },
        bytes: avec::Span { start: b, end: view.bytes.len }, missing: missing });
}

fn unchanged(view: View&, root: const u8[:]) -> bool {
    if view.sources.len == 0 || view.root[..] != root ||
        stat_kind(config::join_path(root, "segments"), false) != 2 ||
        stat_kind(config::join_path(root, "wal"), false) != 2 { return false; }
    var raw: u8[>..] = [];
    for src, i in view.sources {
        let path = view.bytes[src.path.start..src.path.end];
        if src.missing {
            if stat_kind(path, false) != 0 { return false; }
        } else {
            if view.keep_files && i < 8 {
                if view.pins.len <= i { view.pins.resize(i + 1, 0); }
                if view.pins[i] == 0 { view.pins[i] = filelock::pin_source(path); }
                if view.pins[i] != 0 {
                    if !filelock::source_matches(view.pins[i], path, view.bytes[src.bytes.start..src.bytes.end]) { return false; }
                    continue;
                }
            }
            raw.clear();
            if !store::read_bounded(path, src.bytes.end - src.bytes.start, raw) ||
                raw[..] != view.bytes[src.bytes.start..src.bytes.end] { return false; }
        }
    }
    return true;
}

fn project(view: View&, root: const u8[:], c: const avec::Collection&, i: i64) -> u8[>..] {
    if view.root.len == 0 { return inspect(root, c, c.docs[i]); }
    if view.spans.len == 0 { view.spans.resize(c.docs.len, avec::Span { .. }); }
    let cached = view.spans[i];
    if cached.end > cached.start { return str(view.projection[cached.start..cached.end]); }
    let raw = inspect(root, c, c.docs[i]);
    if view.projection.len + raw.len <= 4194304 {
        let start = view.projection.len;
        view.projection.append(raw);
        view.spans[i] = avec::Span { start: start, end: view.projection.len };
    }
    return raw;
}
