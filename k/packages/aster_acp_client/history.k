namespace branch;
import std;
import uuid;
import json;
import text.unicode;
import aster_json;

const PAGE = "aster.acp.session-transcript-page.v1";
const PREFIX = "aster.acp.session-prefix-fork.v1";
const LIMIT = 32;

struct Boundary {
    entry: u8[..112] = "",
    prompt: u8[..240] = "",
}

// Keep only the identities of completed turns and bounded previews. The
// source cut binds every page and the eventual fork to the same history.
struct History {
    operation: u8[..36] = "",
    child: u8[..36] = "",
    digest: u8[..64] = "",
    seq: i64 = -1,
    last: i64 = 0,
    last_complete: bool = false,
    cursor: u8[..112] = "",
    pending: u8[..240] = "",
    selected: i64 = -1,
    turns: Boundary[>..] = [],
}

fn identifier() -> u8[>..] {
    var id: u8[>..] = [];
    uuid::format(uuid::v4(), id);
    return id;
}

fn valid_digest(hash: const u8[:]) -> bool {
    if hash.len != 64 { return false; }
    for c in hash {
        if (c < '0' || c > '9') && (c < 'a' || c > 'f') { return false; }
    }
    return true;
}

fn cut(history: const History&) -> u8[>..] {
    return str("{\"seq\":", history.seq, ",\"digest\":\"", history.digest[..], "\"}");
}

fn same_cut(history: const History&, node: json::Node?) -> bool {
    return value::fields(node, " seq digest ") && value::number(node, "seq", -1) == history.seq &&
           value::text(node, "digest") == history.digest[..];
}

fn request(history: History&, session: const u8[:], directory: const u8[:], fork: bool) -> u8[>..] {
    if session.len == 0 || directory.len == 0 { return str(""); }
    let op = identifier();
    history.operation = op[..];
    let sid = value::quoted(session);
    let workspace = value::quoted(directory);
    if fork {
        let index = history.selected;
        if history.cursor.len > 0 || index < 0 || index >= history.turns.len || history.seq <= 0 { return str(""); }
        if history.child.len == 0 { history.child = identifier()[..]; }
        return str("{\"schema\":\"", PREFIX, "\",\"sessionId\":", sid[..], ",\"operationId\":\"", op[..],
                   "\",\"request\":{\"boundary_entry_id\":", value::quoted(history.turns[index].entry)[..],
                   ",\"expected_cut\":", cut(history)[..], ",\"target_session_id\":\"", history.child[..],
                   "\",\"expected_workspace\":", workspace[..], "}}");
    }
    var out = str("{\"schema\":\"", PAGE, "\",\"sessionId\":", sid[..], ",\"operationId\":\"", op[..],
                  "\",\"cwd\":", workspace[..], ",\"limit\":", LIMIT);
    if history.cursor.len > 0 {
        format(out, ",\"cursor\":{\"session_id\":", sid[..], ",\"after_entry_id\":", value::quoted(history.cursor)[..],
               ",\"source_cut\":", cut(history)[..], "}");
    }
    out.push('}');
    return out;
}

fn preview(out: u8[..240]&, text: const u8[:]) {
    out.clear();
    var i = 0;
    var cp: u32 = 0;
    var width = 0;
    while i < text.len && unicode::decode_rune(text, i, cp, width) && out.len + width <= out.cap {
        if cp < 32 || (cp >= 127 && cp < 160) {
            if out.len > 0 && out[out.len - 1] != ' ' { out.push(' '); }
        } else { out.append(text[i..i + width]); }
        i += width;
    }
}

fn collect(history: History&, session: const u8[:], result: json::Node?) -> bool {
    let page = json::member(result, "page");
    let source = json::member(page, "source_cut");
    let entries = json::member(page, "entries");
    let next = json::member(page, "next_cursor");
    if history.operation.len == 0 || value::text(result, "operationId") != history.operation[..] ||
       !value::fields(result, " schema operationId sessionId page ") || value::text(result, "schema") != PAGE ||
       value::text(result, "sessionId") != session || !value::fields(page, " session_id source_cut entries next_cursor ") ||
       value::text(page, "session_id") != session || !value::is_array(entries) || !next { return false; }
    if history.seq < 0 {
        let hash = value::text(source, "digest");
        let seq = value::number(source, "seq", -1);
        if seq < 0 || !valid_digest(hash) { return false; }
        history.seq = seq;
        history.digest = hash;
    }
    if !same_cut(history, source) { return false; }
    history.cursor.clear();
    var count = 0;
    var last_id: u8[..112] = "";
    guard entries else { return false; }
    json::each(entries) { row =>
        let span = json::member(row, "source_span");
        let first = value::number(span, "first_seq", -1);
        let last = value::number(span, "last_seq", -1);
        let digest = value::text(row, "digest");
        let key = value::text(row, "entry_id");
        let kind = value::text(row, "kind");
        let item = json::member(row, "payload");
        count++;
        if count > LIMIT || first <= history.last || first > last || last > history.seq ||
           !value::fields(span, " first_seq last_seq ") || first != value::number(row, "fact_seq", -1) ||
           !starts_with(digest, "sha256:") || !valid_digest(digest[7..]) || key.len > last_id.cap ||
           key != str("fact:", first, ":", digest)[..] || kind.len == 0 || value::text(item, "kind") != kind { return false; }
        last_id = key;
        history.last = last;
        history.last_complete = kind == "turn_complete";
        if kind == "user" { preview(history.pending, value::text(item, "text")); }
        if kind == "turn_complete" {
            if history.turns.len >= 100000 { return false; }
            history.turns.push(Boundary { entry: last_id, prompt: history.pending, .. });
            history.pending.clear();
        }
    }
    if value::encode(next)[..] != "null" {
        if count != LIMIT || !value::fields(next, " session_id after_entry_id source_cut ") ||
           value::text(next, "session_id") != session || value::text(next, "after_entry_id") != last_id[..] ||
           !same_cut(history, json::member(next, "source_cut")) { return false; }
        history.cursor = last_id;
    }
    history.operation.clear();
    return true;
}

fn published(history: const History&, session: const u8[:], result: json::Node?) -> bool {
    let lineage = json::member(result, "lineage");
    let prefix = json::member(result, "prefixCut");
    return history.operation.len > 0 && history.child.len > 0 && history.child[..] != session &&
        history.selected >= 0 && history.selected < history.turns.len &&
        value::fields(result, " schema operationId childId lineage sourceCut prefixCut ") &&
        value::text(result, "schema") == PREFIX && value::text(result, "operationId") == history.operation[..] &&
        value::text(result, "childId") == history.child[..] && same_cut(history, json::member(result, "sourceCut")) &&
        value::fields(lineage, " sourceSessionId childSessionId boundaryEntryId ") &&
        value::text(lineage, "sourceSessionId") == session && value::text(lineage, "childSessionId") == history.child[..] &&
        value::text(lineage, "boundaryEntryId") == history.turns[history.selected].entry[..] &&
        value::fields(prefix, " seq digest ") && value::number(prefix, "seq", -1) > 0 &&
        valid_digest(value::text(prefix, "digest"));
}
