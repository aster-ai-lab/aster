namespace protocol;
import std;
import os;
import json;
import aster_json;
import aster_core;
import aster_packages;
import aster_sdk;
import .commands;
import .host;

const MAX_RECORD = 65536;
const MAX_PAGE = 6291456;

fn saved_event(event: json::Node?, name: u8[>..]&, body: u8[>..]&) -> bool {
    guard event else { return false; }
    let kind = value::text(event, "type");
    if !single_line(kind, 128) { return false; }
    name.append(kind);
    body.push('{');
    json::each(event) { field =>
        if field.key != "type" {
            if body.len > 1 { body.push(','); }
            json::format_key(body, field.key);
            value::write(body, field);
        }
    }
    body.push('}');
    return true;
}

fn tool_payload(data: const u8[:], name: u8[>..]&, body: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let card, err = json::parse(data, nodes, buf);
    if err.len > 0 { return false; }
    let id = value::quoted(value::text(card, "toolCallId"));
    let kind = value::text(card, "sessionUpdate");
    if kind == "tool_call" {
        name.append("tool_start");
        format(body, "{\"id\":", id[..], ",\"name\":", value::quoted(value::text(card, "title"))[..], "}");
    } else if kind == "tool_call_update" {
        name.append("tool_end");
        let ok = value::text(card, "status") == "completed";
        let raw = json::member(card, "rawOutput");
        let result = if raw { value::encode(raw) } else { value::encode(json::member(card, "content")) };
        format(body, "{\"id\":", id[..], ",\"output\":", value::quoted(result)[..],
            ",\"exit_code\":", value::number(raw, "exitCode", if ok { 0 } else { 1 }), "}");
    } else {
        name.append("session_update");
        value::write(body, card);
    }
    return true;
}

fn live_event(event: json::Node?, view: const View&, turn: i64, name: u8[>..]&, body: u8[>..]&) -> bool {
    let kind = value::number(event, "kind", -1);
    let data = value::text(event, "data");
    let key = value::text(event, "key");
    if kind < 0 { return false; }
    if kind == agent::RUN_OPENED {
        name.append("agent_start");
        format(body, "{\"prompt\":", value::quoted(view.prompt)[..], "}");
    } else if kind == agent::TEXT || kind == agent::THOUGHT {
        name.append(if kind == agent::TEXT { "text_delta" } else { "reasoning_delta" });
        format(body, "{\"text\":", value::quoted(data)[..], "}");
    } else if kind == agent::UPDATE {
        return tool_payload(data, name, body);
    } else if kind == agent::EXECUTION_STARTED {
        name.append("tool_execution_start");
        format(body, "{\"id\":", value::quoted(key)[..], ",\"name\":", value::quoted(data)[..], "}");
    } else if kind == agent::MODEL_OPENED || kind == agent::MODEL_CLOSED {
        name.append(if kind == agent::MODEL_OPENED { "turn_start" } else { "turn_end" });
        format(body, "{\"turn\":", turn, "}");
    } else if kind == agent::FINISHED {
        name.append("agent_end");
        format(body, "{\"text\":", value::quoted(view.answer)[..], ",\"usage\":",
            value::encode(json::member(event, "usage"))[..], "}");
    } else if kind == agent::ERROR {
        name.append("error");
        format(body, "{\"message\":", value::quoted(data)[..], "}");
    } else if kind == agent::PACKAGE_BOUND {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let binding, err = json::parse(data, nodes, decoded);
        if err.len > 0 || packages::binding(binding)[..] != data { return false; }
        name.append("package_context_bound");
        format(body, "{\"binding\":", data, "}");
    } else {
        if kind == agent::REQUEST { name.append("confirmation_required"); }
        else if kind == agent::STEER_RESULT { name.append("run_control_applied"); }
        else if kind == agent::CHILD_START { name.append("subagent_start"); }
        else if kind == agent::CHILD_END { name.append("subagent_end"); }
        else { name.append("sdk_update"); }
        value::write(body, event);
    }
    return true;
}

fn stub(payload: const u8[:]) -> u8[>..] {
    var out = str("{\"bounded\":true,\"reason\":\"agent_protocol_event_payload_limit\",\"original_payload_sha256\":\"",
        packages::sha256(payload)[..], "\"");
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let item, issue = json::parse(payload, nodes, decoded);
    if issue.len == 0 {
        for key in ["id", "name", "exit_code", "tool_id", "tool_name", "turn"] {
            let attr = json::member(item, key);
            if attr {
                let encoded = value::encode(attr);
                if encoded.len <= 512 { format(out, ",\"", key, "\":", encoded[..]); }
            }
        }
    }
    out.push('}');
    return out;
}

fn envelope(id: const Identity&, seq: i64, stamp: i64, name: const u8[:], data: const u8[:], out: u8[>..]&) -> bool {
    let prefix = str("{\"sequence\":", seq, ",\"occurred_at_ms\":", stamp, ",\"event\":{\"version\":1,\"type\":",
        value::quoted(name)[..], ",\"payload\":");
    let suffix = str(",\"metadata\":{\"run_id\":", value::quoted(id.run)[..], ",\"session_id\":",
        value::quoted(id.session)[..], ",\"sequence\":", seq, ",\"timestamp_ms\":", stamp, "}}}");
    let length = prefix.len + suffix.len;
    if data.len + length > MAX_RECORD {
        let bounded = stub(data);
        if bounded.len + length > MAX_RECORD { return false; }
        format(out, prefix[..], bounded[..], suffix[..]);
    } else { format(out, prefix[..], data, suffix[..]); }
    return true;
}

fn optional_sequence(n: i64) -> u8[>..] {
    if n < 0 { return str("null"); }
    return str(n);
}

fn project(id: const Identity&, view: const View&, records: const u8[:], saved: bool, after: i64,
           limit: i64, out: u8[>..]&) -> bool {
    if limit < 1 || limit > MAX_EVENTS || after < -1 || after >= view.total { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let rows, err = json::parse(records, nodes, decoded);
    guard rows else { return false; }
    if err.len > 0 || !value::is_array(rows) { return false; }
    var events: u8[>..] = [];
    var first: i64 = -1;
    var previous: i64 = -1;
    var last_ms: i64 = -1;
    var next = after;
    var count: i64 = 0;
    var turn: i64 = 0;
    var more = false;
    json::each(rows) { row =>
        let seq = value::number(row, "sequence", -1);
        let ms = value::number(row, "timestamp_ms", -1);
        let event = json::member(row, "event");
        if seq < 0 || seq >= view.total || ms < 0 || ms > view.updated || ms < last_ms ||
            (previous >= 0 && seq != previous + 1) { return false; }
        if first < 0 { first = seq; }
        previous = seq;
        last_ms = ms;
        if value::number(event, "kind", -1) == agent::MODEL_OPENED { turn++; }
        if seq > after && count >= limit { more = true; }
        else if seq > after {
            var name: u8[>..] = [];
            var body: u8[>..] = [];
            let ok = if saved { saved_event(event, name, body) } else { live_event(event, view, turn, name, body) };
            if !ok { return false; }
            if count > 0 { events.push(','); }
            if !envelope(id, seq, ms, name, body, events) { return false; }
            next = seq;
            count++;
        }
    }
    if previous >= 0 && previous + 1 != view.total { return false; }
    let gap = after + 1 < view.total && (first < 0 || first > after + 1);
    let encoded = str("{\"schema\":\"", PAGE, "\",\"identity\":", encode(id)[..],
        ",\"after_event_sequence\":", optional_sequence(after)[..], ",\"first_available_sequence\":", optional_sequence(first)[..],
        ",\"latest_sequence_exclusive\":", view.total, ",\"next_after_event_sequence\":", optional_sequence(next)[..],
        ",\"state\":\"", view.state[..], "\",\"observed_at_ms\":", max(time_ns() / 1000000, view.updated),
        ",\"retention_gap\":", gap, ",\"has_more\":", more, ",\"events\":[", events[..], "]}");
    if encoded.len > MAX_PAGE { return false; }
    out.append(encoded);
    return true;
}

fn event_page_for(app: const sdk::Agent&, host: const Host&, id: const Identity&, after: i64,
                  limit: i64, out: u8[>..]&) -> bool {
    if !matches(app, host, id) || !single_line(id.run) || after < -1 || limit < 1 || limit > MAX_EVENTS { return false; }
    var view = View { .. };
    if !lookup(app, host, id.run, view) || view.state.len == 0 { return false; }
    if view.saved.len > 0 { return project(id, view, view.saved, !view.sdk_window, after, limit, out); }
    let rows = sdk::run_events(app, host.owner, id.run);
    return project(id, view, rows, false, after, limit, out);
}

fn event_page(app: const sdk::Agent&, host: const Host&, raw: const u8[:], out: u8[>..]&) -> bool {
    if raw.len == 0 || raw.len > 16384 { return false; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let query, issue = json::parse(raw, nodes, buf);
    var id = Identity { .. };
    if issue.len > 0 || !value::fields(query, " schema identity after_event_sequence limit ") ||
        value::text(query, "schema") != PAGE_REQUEST || !identity(json::member(query, "identity"), id) { return false; }
    let cursor = json::member(query, "after_event_sequence");
    var after: i64 = -1;
    if cursor && value::encode(cursor)[..] != "null" {
        after = value::number(query, "after_event_sequence", -1);
        if after < 0 { return false; }
    }
    return event_page_for(app, host, id, after, value::number(query, "limit"), out);
}
