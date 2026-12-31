// Product history is a read model over the fact stream. The prompt context
// can be compacted or cleared independently. Row IDs and cursors are bound
// to facts so a page from another generation cannot be spliced into a fork.
namespace transcript;
import std;
import json;
import crypto;
import .store;
import .config;
import .value;
import .effect_log;

const MAX_PAGE = 256;
const DOMAIN = "aster.code.session-transcript-entry.v1";
const FORK = "aster.acp.session-prefix-fork.v1";

struct Row {
    first: i64,
    last: i64,
    end: i64,
    offset: i64,
    length: i64,
    kind: u8[..32] = "",
    digest: u8[..71] = "",
    cut: u8[..64] = "",
}

root struct Log {
    rows: Row[>..] = [],
    payloads: u8[>..] = [],
    seq: i64 = 0,
    end: i64 = 0,
    state: crypto::Sha256 = crypto::Sha256 { .. },
    unfinished: bool = false,
    question: bool = false,
}

struct Expected {
    id: u8[..4096] = "",
    confirmation: bool = false,
    prepared: bool = false,
}

root struct Group {
    first: i64 = 0,
    state: crypto::Sha256 = crypto::Sha256 { .. },
    calls: u8[>..] = [],
    results: u8[>..] = [],
    expected: Expected[>..] = [],
    settled: i64 = 0,
    rich: bool = false,
    key: u8[>..] = [],
}

fn entry_id(row: const Row&) -> u8[>..] {
    return str("fact:", row.first, ":", row.digest[..]);
}

fn source_cut(seq: i64, hash: const u8[:]) -> u8[>..] {
    return str("{\"seq\":", seq, ",\"digest\":\"", hash, "\"}");
}

fn check_cut(node: json::Node?, seq: i64, hash: const u8[:]) -> bool {
    return value::fields(node, " seq digest ") && value::number(node, "seq", -1) == seq && value::text(node, "digest") == hash;
}

fn optional_field(node: json::Node?, field: const u8[:]) -> bool {
    let child = json::member(node, field);
    let _, string = json::as_string(child);
    return string || value::encode(child)[..] == "null";
}

fn keep(log: Log&, group: Group&, kind: const u8[:], payload: const u8[:]) -> bool {
    if payload.len == 0 || log.payloads.len + payload.len > store::MAX_HISTORY || log.rows.len >= 200000 { return false; }
    crypto::sha256_update(group.state, "]");
    var row = Row { first: group.first, last: log.seq, end: log.end, offset: log.payloads.len, length: payload.len, .. };
    row.kind.append(kind);
    row.cut.append(effects::cut(log.state));
    row.digest.append("sha256:");
    row.digest.append(effects::cut(group.state));
    log.payloads.append(payload);
    log.rows.push(row);
    group.first = 0;
    group.calls.clear();
    group.results.clear();
    group.expected.clear();
    group.key.clear();
    group.settled = 0;
    group.rich = false;
    return true;
}

fn legacy(log: Log&, group: Group&, source: const u8[:], reason: const u8[:]) -> bool {
    let payload = str("{\"kind\":\"legacy_history\",\"source_kind\":", value::quoted(source)[..],
        ",\"fact_key\":", value::quoted(group.key)[..], ",\"reason\":", value::quoted(reason)[..], "}");
    return keep(log, group, "legacy_history", payload);
}

fn need_call(group: Group&, call: json::Node?) -> bool {
    let id = value::text(call, "id");
    let name = value::text(call, "name");
    let args = json::member(call, "args");
    if id.len == 0 || id.len > 4096 || name.len == 0 || !args || group.expected.len >= 1024 ||
        !optional_field(call, "text") || !optional_field(call, "reasoning") { return false; }
    for other in group.expected { if id == other.id[..] { return false; } }
    var expected = Expected { confirmation: value::flag(call, "needs_confirmation"), .. };
    expected.id.append(id);
    group.expected.push(expected);
    if group.calls.len > 0 { group.calls.push(','); }
    format(group.calls, "{\"id\":", value::quoted(id)[..], ",\"name\":", value::quoted(name)[..],
        ",\"args\":", value::encode(args)[..], ",\"text\":", value::encode(json::member(call, "text"))[..],
        ",\"reasoning\":", value::encode(json::member(call, "reasoning"))[..], "}");
    return true;
}

fn any_parts(node: json::Node?) -> bool {
    guard node else { return false; }
    return value::is_array(node) && node.first != null;
}

fn collect_result(group: Group&, data: json::Node?) -> bool {
    let expected = group.expected[group.settled];
    let actual, supplied = json::as_string(json::member(data, "toolCallId"));
    let success, valid = json::as_bool(json::member(data, "ok"));
    if !valid || (supplied && actual != expected.id[..]) { return false; }
    let receipt = json::member(data, "receipt");
    let raw = if receipt { value::text(receipt, "output") } else { value::text(data, "output") };
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let envelope, err = json::parse(raw, nodes, bytes);
    let typed = err.len == 0 && value::text(envelope, "kind") == "aster.fact_tool_result";
    let text, ok = json::as_string(json::member(envelope, "text"));
    if typed && !ok { return false; }
    if typed && any_parts(json::member(envelope, "images")) { group.rich = true; }
    if group.results.len > 0 { group.results.push(','); }
    format(group.results, "{\"tool_call_id\":", value::quoted(expected.id)[..], ",\"ok\":", success,
        ",\"output\":", value::quoted(if typed { text } else { raw })[..], "}");
    group.settled++;
    return true;
}

fn finish_calls(log: Log&, group: Group&) -> bool {
    let complete = group.settled == group.expected.len;
    if !complete { log.unfinished = true; }
    if group.rich { return legacy(log, group, "model.turn", "rich tool parts require legacy_history"); }
    let payload = str("{\"kind\":\"tool\",\"calls\":[", group.calls[..], "],\"results\":[", group.results[..], "],\"complete\":", complete, "}");
    return keep(log, group, "tool", payload);
}

fn boundary(kind: const u8[:]) -> bool {
    return kind == "user.message" || kind == "model.turn" || kind == "question.answered" || kind == "turn.complete" ||
        kind == "turn.yielded" || kind == "model.failed" || kind == "compaction.done" || kind == "compaction.pruned";
}

fn record(log: Log&, group: Group&, fact: json::Node?, end: i64) -> bool {
    let seq = value::number(fact, "seq");
    let kind = value::text(fact, "type");
    let key = value::text(fact, "key");
    let body = json::member(fact, "payload");
    if seq != log.seq + 1 || kind.len == 0 || key.len == 0 || !body || !optional_field(fact, "cause") ||
        !value::fields(fact, " seq type key cause payload ") { return false; }
    if !boundary(kind) && kind != "tool.prepared" && kind != "tool.result" && kind != "confirmation.answered" {
        for prefix in ["user.", "model.", "tool.", "turn.", "compaction.", "question.", "confirmation.", "legacy."] {
            if starts_with(kind, prefix) { return false; }
        }
    }
    if group.expected.len > 0 && boundary(kind) && !finish_calls(log, group) { return false; }
    let encoded = value::encode(body);
    let cause = value::text(fact, "cause");
    crypto::sha256_update(log.state, str(seq, kind, key, cause));
    crypto::sha256_update(log.state, encoded);
    crypto::sha256_update(log.state, "\xff");
    log.seq = seq;
    log.end = end;
    if group.first == 0 {
        if kind == "tool.result" || kind == "tool.prepared" || kind == "confirmation.answered" { return false; }
        if !boundary(kind) || kind == "compaction.pruned" { return true; }
        if kind == "turn.yielded" {
            let pending = json::member(body, "pending_children");
            if !pending || !any_parts(pending) { return false; }
            json::each(pending) { part => let s, ok = json::as_string(part); if !ok || s.len == 0 { return false; } }
            return true;
        }
        group.first = seq;
        group.state = crypto::sha256_init();
        group.key.append(key);
        crypto::sha256_update(group.state, DOMAIN);
        crypto::sha256_update(group.state, "\0[");
    } else { crypto::sha256_update(group.state, ","); }
    crypto::sha256_update(group.state, str("{\"seq\":", seq, ",\"type\":", value::quoted(kind)[..], ",\"key\":",
        value::quoted(key)[..], ",\"cause\":", value::encode(json::member(fact, "cause"))[..], ",\"payload\":", encoded[..], "}"));
    if group.expected.len > 0 {
        if kind == "tool.prepared" {
            let prepared = json::member(body, "prepared");
            let id = value::text(json::member(if prepared { prepared } else { body }, "identity"), "tool_call_id");
            for call, i in group.expected { if id == call.id[..] { group.expected[i].prepared = true; } }
        } else if kind == "confirmation.answered" {
            let approved, valid = json::as_bool(json::member(body, "approved"));
            let expected = group.expected[group.settled];
            if valid && !approved && expected.confirmation && !expected.prepared && value::text(body, "tool_call_id") == expected.id[..] {
                group.settled++;
            }
        } else if kind == "tool.result" && !collect_result(group, body) { return false; }
        if group.settled == group.expected.len { return finish_calls(log, group); }
        return true;
    }
    if kind == "model.failed" {
        let status = value::number(body, "http_status", -1);
        if status < 400 || status > 599 { return false; }
        return keep(log, group, "turn_failed", str("{\"kind\":\"turn_failed\",\"http_status\":", status, "}"));
    }
    if kind == "question.answered" {
        log.question = false;
        return legacy(log, group, kind, "question history requires legacy_history");
    }
    if kind == "user.message" || kind == "model.turn" {
        if kind == "model.turn" {
            let action = value::text(body, "kind");
            if action == "question" {
                log.question = true;
                return legacy(log, group, kind, "question/form history requires legacy_history");
            }
            if action == "tool" {
                if !need_call(group, json::member(body, "call")) { return false; }
                let also = json::member(body, "also");
                if also {
                    if !value::is_array(also) { return false; }
                    json::each(also) { call => if !need_call(group, call) { return false; } }
                }
                return true;
            }
            if action != "text" { return false; }
        }
        let text, valid = json::as_string(json::member(body, "text"));
        if !valid { return false; }
        if kind == "user.message" && any_parts(json::member(body, "images")) {
            return legacy(log, group, kind, "rich user parts require legacy_history");
        }
        let role = if kind == "user.message" { "user" } else { "assistant" };
        return keep(log, group, role, str("{\"kind\":\"", role, "\",\"text\":", value::quoted(text)[..], "}"));
    }
    if kind == "turn.complete" {
        let terminal, ok = json::as_string(json::member(body, "terminal"));
        let cut = json::member(body, "log_cut");
        if !ok || !value::fields(cut, " seq digest ") || value::number(cut, "seq", -1) < 0 || value::text(cut, "digest").len == 0 ||
           !optional_field(body, "effect_digest") || !optional_field(body, "forced_stop") { return false; }
        let payload = str("{\"kind\":\"turn_complete\",\"terminal\":", value::quoted(terminal)[..],
            ",\"effect_digest\":", value::encode(json::member(body, "effect_digest"))[..],
            ",\"forced_stop\":", value::encode(json::member(body, "forced_stop"))[..], ",\"log_cut\":", value::encode(cut)[..], "}");
        return keep(log, group, "turn_complete", payload);
    }
    if kind == "compaction.done" {
        let summary, ok = json::as_string(json::member(body, "summary"));
        let kept = json::member(body, "kept");
        if !ok || (kept && !value::is_array(kept)) { return false; }
        var count = 0;
        if kept {
            json::each(kept) { part => let _, valid = json::as_string(part); if !valid { return false; } count++; }
        }
        return keep(log, group, "compaction", str("{\"kind\":\"compaction\",\"summary\":", value::quoted(summary)[..], ",\"kept_lines\":", count, "}"));
    }
    return false;
}

fn project(log: Log&, raw: const u8[:]) -> bool {
    var group = Group { .. };
    log.state = crypto::sha256_init();
    if raw.len > store::MAX_HISTORY { return false; }
    for ch, i in raw {
        if ch != '\n' { continue; }
        if i <= log.end || i - log.end > 16777216 { return false; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let fact, err = json::parse(raw[log.end..i], nodes, decoded);
        if err.len > 0 || !record(log, group, fact, i + 1) { return false; }
    }
    if group.expected.len > 0 && !finish_calls(log, group) { return false; }
    return log.end == raw.len;
}

fn page(sid: const u8[:], raw: const u8[:], params: json::Node?, out: u8[>..]&) -> bool {
    if !value::fields(params, " schema sessionId operationId cwd cursor limit ") { return false; }
    let field = json::member(params, "limit");
    let limit = if value::encode(field)[..] == "null" { 50 } else { value::number(params, "limit", -1) };
    if limit < 1 || limit > MAX_PAGE { return false; }
    var log = Log { .. };
    if !project(log, raw) { return false; }
    let hash = effects::cut(log.state);
    let cut = source_cut(log.seq, hash);
    let cursor = json::member(params, "cursor");
    var start = 0;
    if value::encode(cursor)[..] != "null" {
        if !value::fields(cursor, " session_id after_entry_id source_cut ") || value::text(cursor, "session_id") != sid ||
           !check_cut(json::member(cursor, "source_cut"), log.seq, hash) { return false; }
        let after = value::text(cursor, "after_entry_id");
        for row, i in log.rows {
            if after == entry_id(row)[..] { start = i + 1; break; }
        }
        if start == 0 { return false; }
    }
    format(out, "{\"session_id\":", value::quoted(sid)[..], ",\"source_cut\":", cut[..], ",\"entries\":[");
    let end = min(start + limit, log.rows.len);
    for i in start..end {
        let row = log.rows[i];
        if i > start { out.push(','); }
        format(out, "{\"entry_id\":\"", entry_id(row)[..], "\",\"kind\":\"", row.kind[..], "\",\"fact_seq\":", row.first,
            ",\"source_span\":{\"first_seq\":", row.first, ",\"last_seq\":", row.last, "},\"digest\":\"", row.digest[..],
            "\",\"payload\":", log.payloads[row.offset..row.offset + row.length], "}");
    }
    out.append("],\"next_cursor\":");
    if end < log.rows.len {
        format(out, "{\"session_id\":", value::quoted(sid)[..], ",\"after_entry_id\":\"", entry_id(log.rows[end-1])[..], "\",\"source_cut\":", cut[..], "}");
    } else { out.append("null"); }
    out.push('}');
    return out.len <= store::MAX_HISTORY - 4096;
}

fn current_seq(dir: const u8[:], sid: const u8[:]) -> i64 {
    var raw: u8[>..] = [];
    let file = config::join_path(dir, str(sid, ".jsonl"));
    if stat_kind(file, false) == 0 { return 0; }
    if !store::read_bounded(file, store::MAX_HISTORY, raw) { return -1; }
    var log = Log { .. };
    if !project(log, raw) { return -1; }
    return log.seq;
}

fn committed_turn_boundary(dir: const u8[:], sid: const u8[:], start_seq: i64, out: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    let file = config::join_path(dir, str(sid, ".jsonl"));
    if !store::read_bounded(file, store::MAX_HISTORY, raw) { return false; }
    var log = Log { .. };
    if !project(log, raw) || log.rows.len == 0 { return false; }
    let last = log.rows[log.rows.len - 1];
    if last.kind[..] != "turn_complete" || last.first <= start_seq { return false; }
    for i in log.rows.len - 1 {
        if log.rows[i].first > start_seq && log.rows[i].kind[..] == "turn_complete" { return false; }
    }
    out.append(entry_id(last)[..]);
    return true;
}
