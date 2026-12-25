namespace runview;
import std;
import json;
import json.stream;
import aster_core;

const RECORD = 0;
const PROMPT = 1;
const TEXT = 2;
const ERROR = 3;
const PACKAGE = 4;

struct Limits {
    runs: i64 = 64,
    events: i64 = 2048,
    bytes: i64 = 8388608,
}

struct Run {
    owner: i64,
    epoch: i64,
    id: u8[..256] = "",
    session_id: u8[..128] = "",
    status: u8[..16] = "created",
    created: i64,
    updated: i64,
    total: i64 = 0,
    first: i64 = 0,
    bytes: i64 = 0,
    limits: Limits,
    release_id: u8[..71] = "",
    checkpoint: u8[..256] = "",
}

struct Block {
    owner: i64,
    epoch: i64,
    kind: i64,
    sequence: i64 = 0,
    data: u8[],
}

struct Call {
    owner: i64,
    epoch: i64,
    started: i64,
    id: u8[..512] = "",
    name: u8[..256] = "",
}

fn terminal(status: const u8[:]) -> bool {
    return status == "failed" || status == "completed" || status == "cancelled";
}

fn find_run(views: const Run[:], owner: i64, id: const u8[:]) -> i64 {
    for view, index in views {
        if view.owner == owner && view.id[..] == id { return index; }
    }
    return -1;
}

fn retire(views: Run[>..]&, blocks: Block[>..]&, owner: i64, keep: i64) {
    var count = 0;
    for view in views { if view.owner == owner { count++; } }
    if count <= keep { return; }
    var through = 0;
    var dest = 0;
    for i in views.len {
        if views[i].owner == owner && count > keep {
            through = views[i].epoch;
            count--;
        } else {
            if i != dest { views[dest] = views[i]; }
            dest++;
        }
    }
    views.resize(dest, Run { owner: -1, epoch: 0, created: 0, updated: 0, limits: Limits { .. }, .. });
    var retained: Block[>..] = [];
    for part in blocks {
        if part.owner != owner || part.epoch > through { retained.push(copy(part)); }
    }
    blocks.clear();
    for part in retained { blocks.push(copy(part)); }
}

fn begin(views: Run[>..]&, blocks: Block[>..]&, owner: i64, epoch: i64, session_id: const u8[:],
         run_id: const u8[:], prompt: const u8[:], limits: Limits, now: i64, bound: const u8[:] = "") {
    retire(views, blocks, owner, max(0, limits.runs-1));
    var view = Run { owner: owner, epoch: epoch, created: now, updated: now, limits: limits, .. };
    view.id.append(run_id);
    view.session_id.append(session_id);
    views.push(view);
    blocks.push(Block { owner: owner, epoch: epoch, kind: PROMPT, data: prompt, .. });
    if bound.len > 0 { blocks.push(Block { owner: owner, epoch: epoch, kind: PACKAGE, data: bound, .. }); }
}

fn within_limits(view: const Run&) -> bool {
    return policy::fits_run_window(view.first, view.total, view.bytes, view.limits.events, view.limits.bytes);
}

fn trim_events(view: Run&, blocks: Block[>..]&) {
    if within_limits(view) { return; }
    var retained: Block[>..] = [];
    for part in blocks {
        if part.owner == view.owner && part.epoch == view.epoch && part.kind == RECORD &&
           !within_limits(view) {
            view.bytes -= part.data.len;
            view.first++;
        } else { retained.push(copy(part)); }
    }
    blocks.clear();
    for part in retained { blocks.push(copy(part)); }
}

fn finish_calls(calls: Call[>..]&, owner: i64, epoch: i64, key: const u8[:] = "") {
    var keep = 0;
    for i in calls.len {
        let call = calls[i];
        if call.owner == owner && call.epoch == epoch && (key.len == 0 || key == call.id[..]) { continue; }
        if i != keep { calls[keep] = call; }
        keep++;
    }
    calls.resize(keep, Call { owner: -1, epoch: 0, started: 0, .. });
}

fn started(calls: Call[>..]&, owner: i64, epoch: i64, key: const u8[:], name: const u8[:], now: i64) {
    if key.len == 0 || key.len > 512 || name.len > 256 { return; }
    var call = Call { owner: owner, epoch: epoch, started: now, .. };
    call.id.append(key);
    call.name.append(name);
    finish_calls(calls, owner, epoch, call.id);
    calls.push(call);
}

fn observe_completion(calls: Call[>..]&, owner: i64, epoch: i64, data: const u8[:]) {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let root, err = json::parse(data, nodes, bytes);
    if err.len != 0 { return; }
    let change = value::text(root, "sessionUpdate");
    let key = value::text(root, "toolCallId");
    let status = value::text(root, "status");
    if key.len == 0 || key.len > 512 { return; }
    if change == "tool_call_update" && (status == "completed" || status == "failed") {
        finish_calls(calls, owner, epoch, key);
    }
}

struct Pending {
    owner: i64,
    epoch: i64,
    expires: i64,
    key: u8[],
    name: u8[],
    args: u8[],
}

fn clear_pending(list: Pending[>..]&, owner: i64) {
    var kept: Pending[>..] = [];
    for item in list { if item.owner != owner { kept.push(copy(item)); } }
    if list.len == kept.len { return; }
    list.clear();
    for item in kept { list.push(copy(item)); }
}

fn requested(list: Pending[>..]&, owner: i64, epoch: i64, key: const u8[:], raw: const u8[:], now: i64) {
    clear_pending(list, owner);
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let message, err = json::parse(raw, nodes, bytes);
    if err.len > 0 || value::text(message, "method") != "session/request_permission" { return; }
    let params = json::member(message, "params");
    let call = json::member(params, "toolCall");
    let timeout = json::member(json::member(params, "_meta"), "aster/confirmationTimeout");
    let seconds = value::number(timeout, "timeoutSecs");
    let end = if seconds <= 0 || seconds > 2147483647 { 0 } else { now + seconds * 1000 };
    list.push(Pending { owner: owner, epoch: epoch, expires: end, key: key,
        name: value::text(call, "title"), args: value::encode(json::member(call, "rawInput"))[..] });
}

fn record(view: Run&, blocks: Block[>..]&, kind: i64, key: const u8[:], data: const u8[:],
          metadata: const u8[:], usage: const agent::Usage&, now: i64) {
    let sequence = view.total;
    view.total++;
    view.updated = policy::observation_time(view.updated, now);
    var raw = str("{\"sequence\":", sequence, ",\"timestamp_ms\":", view.updated, ",\"event\":{\"kind\":", kind,
        ",\"key\":", value::quoted(key)[..], ",\"data\":", value::quoted(data)[..]);
    if metadata.len > 0 { format(raw, ",\"metadata\":", value::quoted(metadata)[..]); }
    if kind == agent::FINISHED || kind == agent::ERROR {
        format(raw, ",\"usage\":", agent::usage_payload(usage)[..]);
    }
    raw.append("}}");
    blocks.push(Block { owner: view.owner, epoch: view.epoch, kind: RECORD, sequence: sequence, data: raw[..] });
    view.bytes += raw.len;
    trim_events(view, blocks);
    if terminal(view.status) { return; }
    if kind == agent::TEXT || kind == agent::ERROR {
        blocks.push(Block { owner: view.owner, epoch: view.epoch, kind: if kind == agent::TEXT { TEXT } else { ERROR },
            data: data, .. });
    }
    if kind == agent::FINISHED { view.status = if key == "cancelled" { "cancelled" } else { "completed" }; }
    else if kind == agent::ERROR { view.status = "failed"; }
    else if kind == agent::RUN_OPENED || kind == agent::MODEL_OPENED || kind == agent::TEXT { view.status = "executing"; }
}

fn snapshot(view: const Run&, blocks: const Block[:]) -> u8[>..] {
    var prompt: u8[>..] = [];
    var answer: u8[>..] = [];
    var error: u8[>..] = [];
    var bound: u8[>..] = [];
    for part in blocks {
        if part.owner != view.owner || part.epoch != view.epoch { continue; }
        if part.kind == PROMPT { prompt.append(part.data); }
        else if part.kind == PACKAGE { format(bound, ",\"package_binding\":", part.data); }
        else if part.kind == TEXT { answer.append(part.data); }
        else if part.kind == ERROR { error.append(part.data); }
    }
    let result = if view.status[..] == "completed" { value::quoted(answer) } else { str("null") };
    let failure = if view.status[..] == "failed" { value::quoted(error) } else { str("null") };
    return str("{\"id\":", value::quoted(view.id)[..], ",\"session_id\":", value::quoted(view.session_id)[..],
        ",\"status\":", value::quoted(view.status)[..], ",\"prompt\":", value::quoted(prompt)[..],
        ",\"created_at_ms\":", view.created, ",\"updated_at_ms\":", view.updated,
        ",\"result_text\":", result[..], ",\"error\":", failure[..], ",\"event_count\":", view.total, bound[..], "}");
}

fn page(view: const Run&, blocks: const Block[:], after: i64, limit: i64, full: bool) -> u8[>..] {
    if after < -1 || limit < 0 { return str(""); }
    var out = str(if full { "[" } else { "{\"events\":[" });
    var next = after;
    var count = 0;
    var more = false;
    for part in blocks {
        if part.owner != view.owner || part.epoch != view.epoch || part.kind != RECORD || part.sequence <= after { continue; }
        if count >= limit { more = true; break; }
        if count > 0 { out.push(','); }
        out.append(part.data);
        next = part.sequence;
        count++;
    }
    out.push(']');
    if !full {
        let earliest = if view.first == view.total { str("null") } else { str(view.first) };
        let cursor = if next < 0 { str("null") } else { str(next) };
        format(out, ",\"first_available_sequence\":", earliest[..], ",\"latest_sequence_exclusive\":", view.total,
            ",\"next_after_sequence\":", cursor[..], ",\"retention_gap\":", policy::retention_gap(view.first, view.total, after),
            ",\"has_more\":", more, "}");
    }
    return out;
}

// The core snapshot records terminal facts. Keep the SDK's bounded window
// separately so reopening the session cannot rewind an issued event cursor.
fn save_windows(root: const u8[:], session: const u8[:], owner: i64, views: const Run[:], blocks: const Block[:]) -> bool {
    var pending = 0;
    for view in views {
        if view.owner == owner && view.release_id.len > 0 { pending++; }
    }
    if pending == 0 { return true; }
    var prior: u8[>..] = [];
    if !store::read_bounded(store::snapshot_path(root, session), store::MAX_HISTORY, prior) { return false; }
    var reader = json_stream::reader_new();
    var offset = -1;
    loop {
        let token = json_stream::next_token(reader, prior);
        if token.kind == json_stream::TOK_ERROR || token.kind == json_stream::TOK_EOF { return false; }
        if token.kind != json_stream::TOK_KEY || reader.depth != 1 { continue; }
        var name: u8[>..] = [];
        if !json_stream::unescape_string(json_stream::token_slice(token, prior), name) { return false; }
        if name[..] == "run_records" {
            offset = token.end + 1;
            if !json_stream::skip_value(reader, prior) { return false; }
            break;
        }
    }
    var table: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let record, err = json::parse(prior, table, strings);
    let rows = json::member(record, "run_records");
    guard rows else { return false; }
    if err.len > 0 || !value::is_array(rows) { return false; }
    var updated = str(prior[..offset], ":[");
    var comma = false;
    json::each(rows) { row =>
        if comma { updated.push(','); }
        comma = true;
        let item = json::member(row, "snapshot");
        let pos = find_run(views, owner, value::text(item, "id"));
        if pos < 0 || views[pos].release_id.len == 0 {
            value::write(updated, row);
        } else {
            let view = views[pos];
            if !terminal(view.status) || view.session_id[..] != session ||
                value::text(item, "session_id") != session || value::text(item, "agent_release_identity") != view.release_id[..] ||
                value::text(item, "checkpoint_run_id") != view.checkpoint[..] { return false; }
            pending--;
            format(updated, "{\"protocol_window\":{\"total\":", view.total, ",\"updated\":", view.updated,
                ",\"events\":", page(view, blocks, -1, view.total, true)[..], "}");
            json::each(row) { field =>
                if field.key != "protocol_window" {
                    updated.push(',');
                    json::format_key(updated, field.key);
                    value::write(updated, field);
                }
            }
            updated.push('}');
        }
        if updated.len > store::MAX_HISTORY { return false; }
    }
    updated.push(']');
    updated.append(prior[reader.pos..]);
    return pending == 0 && (updated[..] == prior[..] || swalog::commit(root, session, prior, updated));
}
