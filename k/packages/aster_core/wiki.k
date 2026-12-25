namespace wiki;
import std;
import os;
import json;
import path;
import crypto;
import text.unicode;
import aster_os;
import .retrieval;
import .value;
import .store;
import .config;

const IDLE = """{"phase":"not-ready","source_revision":0,"hits":[]}""";

struct Publication {
    root: u8[..4096] = "",
    fingerprint: u8[71] = [0; 71],
    revision: i64 = 0,
}

fn valid_query(q: const u8[:]) -> bool {
    return q.len < 8001 && trim(q).len > 0 && !contains(q, 0) && unicode::rune_count(q) <= 2000;
}

// The ledger binds a saved wiki to one source root and one hashed binding
// revision. An in-progress publication is never recovered on the query path.
fn bound(root: const u8[:], scope: const u8[:]) -> bool {
    var data: u8[>..] = [];
    if !store::read_bounded(config::join_path(root, ".wiki-maintenance.json"), 8388608, data) { return false; }
    var doc: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let ledger, err = json::parse(data, doc, strings);
    if err.len > 0 || value::number(ledger, "version") != 1 || json::member(ledger, "publication") ||
        !value::is_object(json::member(ledger, "sources")) || !value::is_array(json::member(ledger, "activity")) { return false; }
    let binding = json::member(ledger, "workspace_binding");
    let revision = value::text(binding, "revision");
    let source = value::text(binding, "source_root");
    if revision.len == 0 || revision.len > 1024 || !path::is_abs(source) || !config::clean(source) ||
        (scope.len > 0 && scope != source) { return false; }
    var actual: u8[>..] = [];
    if !realpath(source, actual) || actual[..] != source { return false; }
    let key = retrieval::digest(revision);
    return root == config::join_path(source, str("wiki/workspace/", key[7..]))[..];
}

fn page_name(text: const u8[:], file: const u8[:]) -> const u8[:] {
    var first = true;
    for line in split(text, '\n') {
        if first {
            if trim(line) != "---" { break; }
            first = false;
        } else {
            let s = trim(line);
            if s == "---" { break; }
            if starts_with(s, "title:") {
                let title = trim(s[6..]);
                if title.len >= 2 && title[0] == title[title.len - 1] && (title[0] == '"' || title[0] == '\'') {
                    return title[1..title.len - 1];
                }
                if title.len > 0 { return title; }
            }
        }
    }
    return path::stem(file);
}

fn published(cache: Publication[>..]&, root: const u8[:], scope: const u8[:], query: const u8[:], admit: bool) -> u8[>..] {
    var canonical: u8[>..] = [];
    if !config::clean(root) || !valid_query(query) || !realpath(root, canonical) || canonical.len > 4096 { return str(IDLE); }
    var id = -1;
    for entry, i in cache { if entry.root[..] == canonical[..] { id = i; } }
    if id < 0 && !admit { return str(IDLE); }
    let handle = filelock::acquire(config::join_path(canonical, ".wiki-maintenance.lock"), false);
    if handle == 0 { return str(IDLE); }
    defer filelock::release(handle);
    if !bound(canonical, scope) { return str(IDLE); }
    var idx = retrieval::Index { .. };
    let sha = retrieval::capture(idx, canonical, true);
    if idx.partial { return str(IDLE); }
    if id < 0 {
        if cache.len >= 32 {
            for n in 1..cache.len { cache[n-1] = cache[n]; }
            cache[31] = Publication { .. };
            id = 31;
        } else {
            id = cache.len;
            cache.push(Publication { .. });
        }
        cache[id].root.append(canonical[..]);
    }
    if cache[id].fingerprint[..] != sha[..] {
        cache[id].revision++;
        cache[id].fingerprint = sha;
    }
    var hits: retrieval::Rank[>..] = [];
    retrieval::bm25(idx, query, hits);
    var result = str("{\"phase\":\"published\",\"source_revision\":", cache[id].revision, ",\"hits\":[");
    var selected: i64[>..] = [];
    for hit in hits {
        if selected.len >= 12 || result.len > 28000 { break; }
        let chunk = idx.chunks[hit.doc];
        let file = retrieval::filename(idx, chunk);
        let text = retrieval::content(idx, chunk);
        var duplicate = false;
        for n in selected {
            if retrieval::filename(idx, idx.chunks[n]) == file || retrieval::content(idx, idx.chunks[n]) == text { duplicate = true; }
        }
        if duplicate { continue; }
        var live: u8[>..] = [];
        if !retrieval::read_source(canonical, file, live) || retrieval::digest(live)[..] != chunk.digest[..] { continue; }
        let pos = find(text, query);
        var start = max(pos - 320, 0);
        while start > 0 && unicode::is_cont(text[start]) { start--; }
        let passage = unicode::truncate_utf8(text[start..], 2048);
        if selected.len > 0 { result.push(','); }
        format(result, "{\"name\":", value::quoted(page_name(live, file))[..], ",\"path\":", value::quoted(file)[..],
            ",\"passage\":", value::quoted(passage)[..], "}");
        selected.push(hit.doc);
    }
    result.append("]}");
    return result;
}

// Tool calls cannot supply a directory. Admission is restricted to the
// current workspace's bound publications, including when child agents read.
