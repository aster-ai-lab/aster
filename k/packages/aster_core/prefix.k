namespace transcript;
import std;
import json;
import os;
import .transcript;
import .value;
import .store;
import .config;
import .carry;
import .effect_log;
import .policy;
import .history_seed;

fn message(history: u8[>..]&, role: const u8[:], text: const u8[:]) {
    if history.len > 0 { history.push(','); }
    format(history, "{\"role\":\"", role, "\",\"content\":", value::quoted(text)[..], "}");
}

fn tool_messages(history: u8[>..]&, item: json::Node?) -> bool {
    let calls = json::member(item, "calls");
    let results = json::member(item, "results");
    if !calls || !results || !value::flag(item, "complete") { return false; }
    var wire: u8[>..] = [];
    var text: u8[>..] = [];
    var count = 0;
    json::each(calls) { call =>
        if count > 0 { wire.push(','); }
        count++;
        let name = value::text(call, "name");
        let args = json::member(call, "args");
        let encoded = if name == "ask_user" { str("{\"question\":", value::quoted(value::text(args, "question"))[..], "}") }
            else { value::encode(args) };
        format(wire, "{\"type\":\"function\",\"id\":", value::quoted(value::text(call, "id"))[..],
            ",\"function\":{\"name\":", value::quoted(name)[..], ",\"arguments\":", value::quoted(encoded)[..], "}}");
        text.append(value::text(call, "text"));
    }
    if history.len > 0 { history.push(','); }
    let content = if text.len > 0 { value::quoted(text) } else { str("null") };
    format(history, "{\"role\":\"assistant\",\"content\":", content[..], ",\"tool_calls\":[", wire[..], "]}");
    json::each(results) { result =>
        count--;
        format(history, ",{\"role\":\"tool\",\"tool_call_id\":", value::quoted(value::text(result, "tool_call_id"))[..],
            ",\"content\":", value::quoted(value::text(result, "output"))[..], "}");
    }
    return count == 0;
}

// A restart continues from observations already recorded by the first owner.
// No user message, tool execution, or receipt is repeated by this projection.
fn interrupted(journal: const effects::Journal&, history: u8[>..]&, prompt: u8[>..]&, after: i64) -> bool {
    if journal.owner == 0 { return false; }
    var suffix: u8[>..] = [];
    if !project_interruption(journal, suffix, prompt, after, history[..]) { return false; }
    if suffix.len > 0 {
        if history.len + suffix.len + 1 > store::MAX_HISTORY - 16384 { return false; }
        if history.len > 0 { history.push(','); }
        history.append(suffix[..]);
    }
    return true;
}

// Status probes are read-only and must not acquire a run lease.
fn can_resume(journal: const effects::Journal&) -> bool {
    var suffix: u8[>..] = [];
    var prompt: u8[>..] = [];
    return project_interruption(journal, suffix, prompt, -1, "");
}

fn project_interruption(journal: const effects::Journal&, history: u8[>..]&, prompt: u8[>..]&, after: i64, snapshot: const u8[:]) -> bool {
    if !journal.resumable { return false; }
    for intent in journal.pending { if intent.pending { return false; } }
    var raw: u8[>..] = [];
    var log = Log { .. };
    if !store::read_bounded(journal.file, store::MAX_HISTORY, raw) || raw.len != journal.bytes ||
        !project(log, raw) || log.seq != journal.seq || effects::cut(log.state)[..] != effects::cut(journal.state)[..] ||
        log.question || log.unfinished { return false; }
    var first = -1;
    for entry, i in log.rows {
        // Keep the first unsaved request across consecutive interruptions.
        // A persisted pause still needs its original prompt for explicit resume.
        if entry.kind[..] == "user" && (after < 0 || first < 0 || log.rows[first].end <= after) { first = i; }
        if entry.kind[..] == "turn_complete" || entry.kind[..] == "turn_failed" { first = -1; }
    }
    if first < 0 { return false; }
    var at_user = false;
    if log.rows[first].end <= after && first + 1 < log.rows.len && log.rows[first+1].end <= after {
        // Cancellation snapshots roll context back to the user checkpoint
        // while the log retains settled observations. A duplicate pause keeps both.
        var table: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let saved = str("[", snapshot, "]");
        let messages, err = json::parse(saved, table, strings);
        if err.len > 0 || !messages { return false; }
        json::each(messages) { msg => at_user = value::text(msg, "role") == "user"; }
    }
    let cut = policy::recovery_cut(after, log.end, log.rows[first].end, at_user);
    if cut == -2 { return false; }
    for i in first..log.rows.len {
        let row = log.rows[i];
        let replay = policy::replay_after_cut(row.end, cut, log.end);
        let data = log.payloads[row.offset..row.offset+row.length];
        var table: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let item, err = json::parse(data, table, strings);
        if err.len > 0 { return false; }
        if row.kind[..] == "user" {
            prompt.clear();
            prompt.append(value::text(item, "text"));
            if trim(prompt[..]).len == 0 || starts_with(trim(prompt[..]), "/goal") { return false; }
            if replay { message(history, "user", prompt); }
        } else if row.kind[..] == "tool" {
            if replay && !tool_messages(history, item) { return false; }
        } else { return false; }
        if history.len > store::MAX_HISTORY - 16384 { return false; }
    }
    return true;
}

fn compact_prefix(history: u8[>..]&, item: json::Node?) -> bool {
    let keep = value::number(item, "kept_lines");
    var tail: u8[>..] = [];
    if keep > 0 {
        var nodes: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let raw = str("[", history[..], "]");
        let messages, err = json::parse(raw, nodes, bytes);
        if err.len != 0 || !messages { return false; }
        var count = 0;
        var user = -1;
        json::each(messages) { m =>
            if value::text(m, "role") == "user" { user = count; }
            count++;
        }
        if keep > count { return false; }
        var i = 0;
        json::each(messages) { m =>
            if i == user || i >= count - keep { tail.push(','); value::write(tail, m); }
            i++;
        }
    }
    history.clear();
    message(history, "user", str(carry::SUMMARY, "\n", value::text(item, "summary")));
    history.append(tail[..]);
    return true;
}

fn checkpoint(log: const Log&, marker: i64, history: u8[>..]&, turns: i64&) -> bool {
    var before_user = history.len;
    var prior_turns = turns;
    for i in 0..marker {
        let row = log.rows[i];
        if row.kind[..] == "turn_failed" {
            if before_user > history.len { return false; }
            history.resize(before_user, 0);
            turns = prior_turns;
            continue;
        }
        if row.kind[..] == "legacy_history" { return false; }
        let raw = log.payloads[row.offset..row.offset+row.length];
        var nodes: json::Node[>..] = [];
        var data: u8[>..] = [];
        let item, err = json::parse(raw, nodes, data);
        if err.len != 0 { return false; }
        if row.kind[..] == "user" || row.kind[..] == "assistant" {
            if row.kind[..] == "user" {
                before_user = history.len;
                prior_turns = turns;
                turns++;
            }
            message(history, row.kind, value::text(item, "text"));
        } else if row.kind[..] == "tool" {
            if !tool_messages(history, item) { return false; }
        } else if row.kind[..] == "compaction" {
            if !compact_prefix(history, item) { return false; }
        }
        if history.len > store::MAX_HISTORY - 16384 { return false; }
    }
    return turns > 0;
}

fn find_boundary(log: const Log&, boundary: const u8[:]) -> i64 {
    if log.unfinished || log.question { return -1; }
    for row, i in log.rows {
        if entry_id(row)[..] != boundary { continue; }
        if row.kind[..] == "turn_complete" { return i; }
        if row.kind[..] == "assistant" && i + 1 < log.rows.len && log.rows[i+1].kind[..] == "turn_complete" { return i + 1; }
        return -1;
    }
    return -1;
}

fn fork(root: const u8[:], original: const u8[:], dir: const u8[:], workspace: const u8[:], model: const u8[:],
        params: json::Node?, child_dir: u8[>..]&, turns: i64&, response: u8[>..]&) -> bool {
    let request = json::member(params, "request");
    let target = value::text(request, "target_session_id");
    let boundary = value::text(request, "boundary_entry_id");
    let op = value::text(params, "operationId");
    if !value::fields(params, " schema sessionId operationId request ") || value::text(params, "schema") != FORK ||
       !value::fields(request, " target_session_id expected_workspace expected_cut boundary_entry_id ") ||
       value::text(params, "sessionId") != original || !store::valid_id(target) || target == original ||
       !config::clean(op) || trim(op).len == 0 || op.len > 1024 || boundary.len > 112 { return false; }
    var canonical: u8[>..] = [];
    let expected = value::text(request, "expected_workspace");
    if !config::clean(expected) || !realpath(expected, canonical) || canonical[..] != workspace ||
       !store::matches(dir, workspace, original) || !store::unused_target(root, target) { return false; }
    var journal = effects::Journal { .. };
    let problem = effects::open(journal, dir, original);
    defer effects::close(journal);
    if problem.len > 0 || effects::unresolved(journal)[..] != "[]" { return false; }
    var raw: u8[>..] = [];
    if !store::read_bounded(journal.file, store::MAX_HISTORY, raw) || !store::verify_source(dir, original, raw) { return false; }
    var log = Log { .. };
    if !project(log, raw) || journal.bytes != raw.len || journal.seq != log.seq { return false; }
    let hash = effects::cut(log.state);
    if !check_cut(json::member(request, "expected_cut"), log.seq, hash) || hash[..] != effects::cut(journal.state)[..] { return false; }
    let index = find_boundary(log, boundary);
    if index < 0 { return false; }
    var seed = effects::Journal { .. };
    var prefix: u8[>..] = [];
    if !inherit(log, raw, index, original, target, seed, prefix) { return false; }
    var history: u8[>..] = [];
    if !checkpoint(log, index, history, turns) { return false; }
    // Both leases remain held through publication. The target directory
    // is exclusively created, with discovery metadata published last.
    if !store::create(root, workspace, target, model, child_dir, "", prefix, history) { return false; }
    format(response, "{\"schema\":\"", FORK, "\",\"operationId\":", value::quoted(op)[..],
        ",\"childId\":", value::quoted(target)[..], ",\"lineage\":{\"sourceSessionId\":", value::quoted(original)[..],
        ",\"childSessionId\":", value::quoted(target)[..], ",\"boundaryEntryId\":", value::quoted(boundary)[..],
        "},\"sourceCut\":", source_cut(log.seq, hash)[..], ",\"prefixCut\":", source_cut(seed.seq, effects::cut(seed.state))[..], "}");
    return true;
}
