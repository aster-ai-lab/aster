namespace transcript;
import std;
import json;
import crypto;
import .transcript;
import .effect_log;
import .value;
import .store;

// A child inherits display history, never the source writer's execution
// leases, authorizations, reconciliation or verification receipts.
fn seed_entry(seed: effects::Journal&, facts: u8[>..]&, kind: const u8[:], key: const u8[:], cause: const u8[:], body: const u8[:]) -> bool {
    let parent = if cause.len > 0 { value::quoted(cause) } else { str("null") };
    let raw = str("{\"seq\":", seed.seq+1, ",\"type\":", value::quoted(kind)[..], ",\"key\":", value::quoted(key)[..],
        ",\"cause\":", parent[..], ",\"payload\":", body, "}\n");
    if raw.len > 16777216 || raw.len > store::MAX_HISTORY - facts.len { return false; }
    facts.append(raw[..]);
    effects::fold(seed, kind, key, cause, body, raw.len);
    return true;
}

fn seed_header(seed: effects::Journal&, facts: u8[>..]&, raw: const u8[:], source: const u8[:], target: const u8[:]) -> bool {
    var has_policy = false;
    var position = 0;
    for ch, at in raw {
        if ch != '\n' { continue; }
        var nodes: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let record, err = json::parse(raw[position..at], nodes, bytes);
        if err.len > 0 { return false; }
        position = at + 1;
        let kind = value::text(record, "type");
        let data = json::member(record, "payload");
        if kind == "aster.standing-context" {
            if seed.seq == 0 && !seed_entry(seed, facts, kind, "standing-context", "", value::encode(data)) { return false; }
        } else if kind == "aster.work-policy.admitted" {
            let schema = "aster.code.work-policy.v1";
            let policy = value::encode(json::member(data, "policy"));
            let digest = effects::digest(schema, str("[\"", schema, "\",", policy[..], "]"));
            if has_policy || seed.seq == 0 || value::text(record, "key") != "work-policy" || value::text(data, "schema") != schema ||
                value::text(data, "thread_id") != source || value::text(data, "digest") != digest[..] { return false; }
            let request = str("{\"schema\":\"", schema, "\",\"thread_id\":", value::quoted(target)[..], ",\"policy\":",
                policy[..], ",\"digest\":\"", digest[..], "\"}");
            if !seed_entry(seed, facts, kind, "work-policy", "", request) { return false; }
            has_policy = true;
        } else if starts_with(kind, "aster.work-policy.") { return false; }
        else { break; }
    }
    return true;
}

fn seed_tools(seed: effects::Journal&, facts: u8[>..]&, payload: json::Node?) -> bool {
    let calls = json::member(payload, "calls");
    let results = json::member(payload, "results");
    if !calls || !results { return false; }
    var model = str("{\"kind\":\"tool\",\"call\":");
    var count = 0;
    json::each(calls) { call =>
        if count == 1 { model.append(",\"also\":["); }
        else if count > 1 { model.push(','); }
        format(model, "{\"id\":", value::quoted(value::text(call, "id"))[..], ",\"name\":", value::quoted(value::text(call, "name"))[..],
            ",\"args\":", value::encode(json::member(call, "args"))[..], ",\"needs_confirmation\":false");
        if count == 0 {
            for field in ["text", "reasoning"] {
                let content = value::text(call, field);
                if content.len > 0 { format(model, ",\"", field, "\":", value::quoted(content)[..]); }
            }
        }
        model.push('}');
        count++;
    }
    if count > 1 { model.push(']'); }
    model.push('}');
    let suffix = str(seed.turn, ":", seed.cycle);
    if !seed_entry(seed, facts, "model.turn", str("model:", suffix[..]), str("infer:", suffix[..]), model) { return false; }
    json::each(results) { result =>
        let id = value::text(result, "tool_call_id");
        let key = str("tool-result:", seed.turn, ":", seed.cycle, ":", id);
        let body = str("{\"toolCallId\":", value::quoted(id)[..], ",\"ok\":", value::flag(result, "ok"),
            ",\"output\":", value::quoted(value::text(result, "output"))[..], "}");
        if !seed_entry(seed, facts, "tool.result", key, "", body) { return false; }
        count--;
    }
    return count == 0;
}

fn inherit(log: const Log&, raw: const u8[:], marker: i64, source: const u8[:], target: const u8[:],
           seed: effects::Journal&, facts: u8[>..]&) -> bool {
    seed.state = crypto::sha256_init();
    if !seed_header(seed, facts, raw, source, target) { return false; }
    var has_tools = false;
    for i in 0..marker {
        let row = log.rows[i];
        let item = log.payloads[row.offset..row.offset+row.length];
        var nodes: json::Node[>..] = [];
        var data: u8[>..] = [];
        let payload, err = json::parse(item, nodes, data);
        if err.len != 0 { return false; }
        if row.kind[..] == "user" {
            let body = str("{\"text\":", value::quoted(value::text(payload, "text"))[..], "}");
            if !seed_entry(seed, facts, "user.message", str("m-hist-", seed.turn+1), "", body) { return false; }
        } else if row.kind[..] == "assistant" {
            let body = str("{\"kind\":\"text\",\"text\":", value::quoted(value::text(payload, "text"))[..], "}");
            let suffix = str(seed.turn, ":", seed.cycle);
            if !seed_entry(seed, facts, "model.turn", str("model:", suffix[..]), str("infer:", suffix[..]), body) { return false; }
        } else if row.kind[..] == "tool" {
            if !seed_tools(seed, facts, payload) { return false; }
            has_tools = true;
        } else if row.kind[..] == "compaction" {
            var start = row.end - 1;
            while start > 0 && raw[start-1] != '\n' { start--; }
            var parsed: json::Node[>..] = [];
            var unpack: u8[>..] = [];
            let event, error = json::parse(raw[start..row.end-1], parsed, unpack);
            if error.len != 0 { return false; }
            let kept = json::member(json::member(event, "payload"), "kept");
            var body = str("{\"summary\":", value::quoted(value::text(payload, "summary"))[..]);
            if kept { format(body, ",\"kept\":", value::encode(kept)[..]); }
            body.push('}');
            if !seed_entry(seed, facts, "compaction.done", str("m-hist-compaction-", row.first), "", body) { return false; }
        }
    }
    if has_tools {
        let cut = effects::cut(seed.state);
        let boundary = log.rows[marker];
        let body = str("{\"terminal\":\"narrative\",\"receipt_keys\":[],\"background_receipt_keys\":[],\"log_cut\":",
            source_cut(seed.seq, cut)[..], ",\"log_byte_len\":", facts.len, ",\"inherited_source_cut\":",
            source_cut(boundary.last, boundary.cut)[..], "}");
        if !seed_entry(seed, facts, "turn.complete", str("turn-complete:", seed.seq, ":", cut[..]), "", body) { return false; }
    }
    return seed.seq > 0;
}
