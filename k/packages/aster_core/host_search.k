// Host-backed collections are never discovered by walking a user profile.
// The host opts in per session and resolves the search roots. Bind each reply
// back to its request before making the returned evidence visible to a model.
namespace host_search;
import std;
import os;
import path;
import json;
import .turn;
import .value;
import .config;
import .memory_record;
import .wiki;

fn valid_cursor(node: json::Node?) -> bool {
    if memory::nullish(node) { return true; }
    let s, ok = json::as_string(node);
    return ok && s.len > 0 && s.len <= 256 && config::clean(s);
}

fn nonempty(node: json::Node?, key: const u8[:]) -> bool {
    let s = value::text(node, key);
    return s.len != 0 && s.len <= 8192 && !contains(s, 0);
}

fn attributed(hit: json::Node?, saved: bool, root: const u8[:]) -> bool {
    let source = value::text(hit, "sourceRoot");
    if !nonempty(hit, "sourceRoot") || !nonempty(hit, "passage") || !path::is_abs(source) ||
        (root.len != 0 && source != root) { return false; }
    let owner = value::text(hit, "ownerKind");
    if !saved && owner == "library" {
        let id = value::text(hit, "libraryId");
        if !nonempty(hit, "libraryId") || id.len > 256 || value::text(hit, "ownerId") != id { return false; }
    } else {
        if !saved && !memory::nullish(json::member(hit, "ownerKind")) && owner != "task" && owner != "project" { return false; }
        for key in ["taskId", "taskName", "workspaceId", "workspaceName"] {
            if !nonempty(hit, key) { return false; }
        }
    }
    if saved {
        let layer = value::text(hit, "layer");
        let importance, ok = json::as_f64(json::member(hit, "importance"));
        let _, truncated = json::as_bool(json::member(hit, "truncated"));
        return nonempty(hit, "id") && nonempty(hit, "timestamp") && nonempty(hit, "revision") && ok &&
            importance >= 0.0 && importance <= 1.0 && truncated && memory::kind_valid(value::text(hit, "memoryType")) &&
            (layer == "session" || layer == "working" || layer == "durable");
    }
    let page = value::text(hit, "path");
    if !nonempty(hit, "outputRoot") || !nonempty(hit, "name") || !nonempty(hit, "path") ||
        !starts_with(page, "concepts/") || !ends_with(page, ".md") || contains(page, '\\') || contains(page, ':') { return false; }
    for part in split(page, '/') { if part.len == 0 || part == ".." || part == "." { return false; } }
    return true;
}

fn validate(data: const u8[:], saved: bool, session: const u8[:], workspace: const u8[:], query: const u8[:], scope: const u8[:]) -> bool {
    if data.len > 65536 { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let result, err = json::parse(data, nodes, decoded);
    if err.len > 0 || value::text(result, "sessionId") != session || value::text(result, "query") != query ||
        value::text(result, "scope") != scope || !valid_cursor(json::member(result, "nextCursor")) { return false; }
    let phase = value::text(result, "phase");
    let pending = value::number(result, "pending", -1);
    let searched = value::number(result, "searched", -1);
    let complete, valid = json::as_bool(json::member(result, "complete"));
    if !valid || pending < 0 || pending > 32 || searched < 0 || searched > 32 ||
        (phase != "not-ready" && phase != (if saved { "ready" } else { "published" })) ||
        (phase == "not-ready" && (complete || (!saved && searched > 0))) ||
        (complete && (pending != 0 || !memory::nullish(json::member(result, "nextCursor")))) ||
        (saved && !value::flag(result, "liveLayersOnly")) { return false; }
    let hits = json::member(result, "hits");
    guard hits else { return false; }
    if !value::is_array(hits) || (saved && value::encode(hits).len > 49152) { return false; }
    var count = 0;
    var ok = true;
    let root = if scope == "current" { workspace } else { "" };
    json::each(hits) { hit =>
        count++;
        if phase == "not-ready" || count > 12 || !attributed(hit, saved, root) { ok = false; }
    }
    return ok;
}

fn invoke(run: const agent::Run&, args: json::Node?, saved: bool, out: u8[>..]&) -> bool {
    let bridge = if saved { run.host.memory } else { run.host.wiki };
    let query = trim(value::text(args, "query"));
    let requested = json::member(args, "scope");
    let scope = if memory::nullish(requested) { if bridge { "all" } else { "current" } } else { value::text(args, "scope") };
    let cursor = json::member(args, "cursor");
    if !memory::keys_valid(args, " query scope cursor ") || !wiki::valid_query(query) || (scope != "all" && scope != "current") ||
        !valid_cursor(cursor) || (scope == "current" && !memory::nullish(cursor)) { out.append("Invalid search arguments"); return false; }
    var resolved: u8[>..] = [];
    if !realpath(run.client_workspace, resolved) || resolved[..] != run.workspace[..] { out.append("Workspace changed"); return false; }
    if !bridge {
        if saved || !run.host.published || scope != "current" { out.append("Search not admitted for this session"); return false; }
        var cache: wiki::Publication[>..] = [];
        out.append(wiki::published(cache, run.wiki_root, run.workspace, query, true)[..]);
        return true;
    }
    let method = if saved { "_aster/memory/search-workspaces" } else { "_aster/wiki/search-workspaces" };
    let params = str("{\"sessionId\":\"", run.session[..], "\",\"query\":", value::quoted(query)[..],
        ",\"scope\":\"", scope, "\",\"cursor\":", value::encode(cursor)[..], "}");
    var response: u8[>..] = [];
    if !agent::request(run, method, params, 10, response) { out.append("Workspace search unavailable"); return false; }
    var checked: u8[>..] = [];
    if !realpath(run.client_workspace, checked) || checked[..] != resolved[..] ||
        !validate(response, saved, run.session, run.workspace, query, scope) { out.append("Invalid search attribution or coverage"); return false; }
    out.append(response[..]);
    return true;
}

// A failed host lookup must not silently send the query to the web.
fn local_outcome(raw: const u8[:], ok: bool) -> i64 {
    let text = trim(raw);
    if !ok { return if text == "denied" { 0 } else { -1 }; }
    if text.len == 0 || text == "no-match" || text == "not-ready" { return 0; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, issue = json::parse(text, nodes, strings);
    if issue.len == 0 {
        let phase = value::text(doc, "phase");
        let hits = json::member(doc, "hits");
        if (phase == "published" || phase == "not-ready") && value::is_array(hits) && value::encode(hits)[..] == "[]" { return 0; }
    }
    return 1;
}
