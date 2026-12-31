// Project once from the same verified source cut as session/load. Compacted
// prompt history is a model cache and cannot identify historical ACP entries.
import std;
import json;
import aster_core;
import .protocol;

fn replay_frame(s: const Session&, row: const transcript::Row&, data: const u8[:], typed: bool = false) {
    let schema = if typed { "\"schema\":\"aster.acp.session-transcript-update.v1\"," } else { "" };
    let packet = str("{", schema, "\"sessionId\":\"", s.id[..], "\",\"update\":", data,
        ",\"_meta\":{\"isReplay\":true,\"entryId\":\"", transcript::entry_id(row)[..], "\",\"factSeq\":", row.first,
        ",\"origin\":\"core.transcript_page\",\"digest\":\"", row.digest[..], "\"}}");
    notify_for(s.connection, if typed { "_aster/session/transcript/update" } else { "session/update" }, packet[..]);
}

fn replay_text(s: const Session&, row: const transcript::Row&, kind: const u8[:], node: json::Node?) {
    let text, ok = json::as_string(node);
    if !ok { return; }
    replay_frame(s, row, str("{\"sessionUpdate\":\"", kind, "\",\"content\":{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}}"));
}

fn diff_lines(parts: json::Node?, name: const u8[:]) -> u8[>..] {
    var joined: u8[>..] = [];
    guard parts else { return joined; }
    var first = true;
    json::each(parts) { part =>
        let text, valid = json::as_string(json::member(part, name));
        if valid {
            if !first { joined.push('\n'); }
            joined.append(text);
            first = false;
        }
    }
    return joined;
}

fn replay_content(name: const u8[:], args: json::Node?, output: const u8[:], success: bool) -> u8[>..] {
    let path = value::text(args, if json::member(args, "file_path") { "file_path" } else { "path" });
    if success && path.len > 0 {
        let prefix = str("{\"type\":\"diff\",\"path\":", value::quoted(path)[..]);
        if name == "write" {
            let content, ok = json::as_string(json::member(args, "content"));
            if ok { return str(prefix[..], ",\"newText\":", value::quoted(content)[..], "}"); }
        }
        if name == "edit" || name == "patch" {
            let parts = json::member(args, "edits");
            if value::is_array(parts) {
                return str(prefix[..], ",\"oldText\":", value::quoted(diff_lines(parts, "old_string"))[..],
                    ",\"newText\":", value::quoted(diff_lines(parts, "new_string"))[..], "}");
            }
            let old, ok = json::as_string(json::member(args, "old_string"));
            let before = if ok { str(",\"oldText\":", value::quoted(old)[..]) } else { str("") };
            return str(prefix[..], before[..], ",\"newText\":", value::quoted(value::text(args, "new_string"))[..], "}");
        }
    }
    if output.len == 0 { return str(""); }
    return str("{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":", value::quoted(render::preview(name, output))[..], "}}");
}

fn replay_call(s: const Session&, row: const transcript::Row&, call: json::Node?, outcome: json::Node?, complete: bool) {
    replay_text(s, row, "agent_message_chunk", json::member(call, "text"));
    replay_text(s, row, "agent_thought_chunk", json::member(call, "reasoning"));
    let id = value::text(call, "id");
    let name = value::text(call, "name");
    let args = json::member(call, "args");
    let raw = value::encode(args);
    let common = str(",\"toolCallId\":", value::quoted(id)[..], ",\"title\":", value::quoted(tools::title(name))[..],
        ",\"kind\":\"", tools::kind(name), "\"");
    let status = if complete && !outcome { "failed" } else { "in_progress" };
    var open = str("{\"sessionUpdate\":\"tool_call\"", common[..], ",\"status\":\"", status, "\"");
    if raw[..] != "null" { format(open, ",\"rawInput\":", tools::card(name, raw)[..]); }
    open.push('}');
    replay_frame(s, row, open);
    if !outcome { return; }
    let ok = value::flag(outcome, "ok");
    let output = value::text(outcome, "output");
    let content = replay_content(name, args, output, ok);
    replay_frame(s, row, str("{\"sessionUpdate\":\"tool_call_update\"", common[..], ",\"status\":\"",
        if ok { "completed" } else { "failed" }, "\",\"content\":[", content[..], "],\"rawOutput\":", value::quoted(output)[..], "}"));
}

fn replay_entry(s: const Session&, row: const transcript::Row&, body: json::Node?) {
    let kind = row.kind[..];
    if kind == "assistant" || kind == "user" {
        replay_text(s, row, if kind == "user" { "user_message_chunk" } else { "agent_message_chunk" }, json::member(body, "text"));
    } else if kind == "tool" {
        let calls = json::member(body, "calls");
        guard calls else { return; }
        let results = json::member(body, "results");
        let complete = value::flag(body, "complete");
        // project() validates unique call IDs and preserves result order.
        var pending: json::Node? = null;
        if results { pending .= results.first; }
        json::each(calls) { call =>
            if pending && value::text(call, "id") == value::text(pending, "tool_call_id") {
                replay_call(s, row, call, pending, complete);
                pending .= pending.next;
            } else { replay_call(s, row, call, null, complete); }
        }
    } else if kind == "turn_failed" {
        let status = value::number(body, "http_status");
        replay_frame(s, row, str("{\"sessionUpdate\":\"turn_failed\",\"httpStatus\":", status,
            ",\"message\":\"Model request failed (HTTP ", status, ").\"}"), true);
    } else if kind == "turn_complete" {
        replay_frame(s, row, str("{\"sessionUpdate\":\"turn_complete\",\"terminal\":", value::quoted(value::text(body, "terminal"))[..],
            ",\"effectDigest\":", value::encode(json::member(body, "effect_digest"))[..],
            ",\"forcedStop\":", value::encode(json::member(body, "forced_stop"))[..],
            ",\"logCut\":", value::encode(json::member(body, "log_cut"))[..], "}"), true);
    } else if kind == "compaction" {
        replay_frame(s, row, str("{\"sessionUpdate\":\"compaction\",\"summary\":", value::quoted(value::text(body, "summary"))[..],
            ",\"keptLines\":", value::number(body, "kept_lines"), "}"), true);
    } else if kind == "legacy_history" {
        var item = str("{\"sessionUpdate\":\"legacy_history\",\"sourceKind\":", value::quoted(value::text(body, "source_kind"))[..],
            ",\"factKey\":", value::quoted(value::text(body, "fact_key"))[..], ",\"reason\":", value::quoted(value::text(body, "reason"))[..]);
        let display = json::member(body, "display");
        if display { format(item, ",\"display\":", value::encode(display)[..]); }
        item.push('}');
        replay_frame(s, row, item, true);
    }
}

fn replay_source(s: const Session&, facts: const effects::Journal&) -> bool {
    var raw: u8[>..] = [];
    var log = transcript::Log { .. };
    if !store::read_bounded(facts.file, store::MAX_HISTORY, raw) || !transcript::project(log, raw) ||
        log.seq != facts.seq || effects::cut(log.state)[..] != effects::cut(facts.state)[..] { return false; }
    for row in log.rows {
        var nodes: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let body, err = json::parse(log.payloads[row.offset..row.offset + row.length], nodes, bytes);
        if err.len > 0 || !value::is_object(body) { return false; }
        replay_entry(s, row, body);
    }
    return true;
}
