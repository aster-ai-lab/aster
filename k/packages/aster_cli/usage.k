// Headless projection. The caller owns the session lock. Each invocation has
// one prompt, even when ACP's numTurns counts several model rounds.
namespace usage;
import std;
import os;
import path;
import time;
import json;
import aster_json;
import aster_core.store_files;

fn persist(directory: const u8[:], session: const u8[:], result: json::Node?) -> bool {
    if !value::is_object(result) { return false; }
    let incoming = json::member(json::member(result, "_meta"), "usage");
    if !incoming { return true; }
    if !value::is_object(incoming) { return false; }
    var file: u8[>..] = [];
    path::join(directory, "usage.json", file);
    var raw: u8[>..] = [];
    if stat_kind(file, false) != 0 && !store::read_bounded(file, store::MAX_HISTORY, raw) { return false; }
    if trim(raw[..]).len == 0 { raw = str("{}"); }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let prior, error = json::parse(raw, nodes, strings);
    if error.len > 0 || !value::fields(prior, " sessionId updatedAt session turns ") ||
       (json::member(prior, "sessionId") && value::text(prior, "sessionId") != session) { return false; }
    let turns = json::member(prior, "turns");
    if turns && !value::is_array(turns) { return false; }
    var stamp: u8[>..] = [];
    if !time::format_rfc3339(time::now_unix(), stamp) { return false; }
    var existing: u8[>..] = [];
    var count = 0;
    var highest = 0;
    var first_used = false;
    if turns {
        json::each(turns) { entry =>
            let number = value::number(entry, "turnNumber", -1);
            if number < 0 || number > 4294967295 { return false; }
            if number == 1 { first_used = true; }
            highest = max(highest, number);
            value::write(existing, entry);
            existing.push(',');
            count++;
        }
    }
    if first_used && highest == 4294967295 { return false; }
    let number = if first_used { highest + 1 } else { 1 };
    var out = str("{\"sessionId\":", value::quoted(session)[..], ",\"updatedAt\":\"", stamp[..], "\",\"session\":{");
    if !summary(out, json::member(prior, "session"), incoming, count + 1) { return false; }
    format(out, "},\"turns\":[", existing[..], "{\"turnNumber\":", number, ",\"endedAt\":\"", stamp[..], "\",");
    if !summary(out, null, incoming, 1) { return false; }
    out.append("}]}");
    return out.len <= store::MAX_HISTORY && store::write_private(file, out);
}

// Preserve model order. The Rust projection breaks ties in favour of the
// last row with the most calls and then the most tokens.
fn summary(out: u8[>..]&, previous: json::Node?, incoming: json::Node?, count: i64) -> bool {
    let ok, _, _ = counters(out, previous, incoming, false);
    if !ok { return false; }
    format(out, ",\"turnCount\":", count);
    let old = json::member(previous, "modelUsage");
    let added = json::member(incoming, "modelUsage");
    if (old && !value::is_object(old)) || (added && !value::is_object(added)) { return false; }
    var models: u8[>..] = [];
    var primary: u8[>..] = [];
    var calls = -1;
    var tokens = -1;
    for pass in 2 {
        let source = if pass == 0 { old } else { added };
        if source {
            json::each(source) { model =>
                if pass == 0 || !json::member(old, model.key) {
                    let before = json::member(old, model.key);
                    let delta = json::member(added, model.key);
                    if models.len > 0 { models.push(','); }
                    json::format_key(models, model.key);
                    models.push('{');
                    let valid, n, t = counters(models, before, delta, delta != null && value::flag(incoming, "usageIsIncomplete"));
                    if !valid { return false; }
                    models.push('}');
                    if n > calls || (n == calls && t >= tokens) {
                        calls = n;
                        tokens = t;
                        primary = value::quoted(model.key);
                    }
                }
            }
        }
    }
    if models.len > 0 { format(out, ",\"primaryModelId\":", primary[..], ",\"modelUsage\":{", models[..], "}"); }
    return true;
}

fn counters(out: u8[>..]&, previous: json::Node?, incoming: json::Node?, incomplete: bool) -> bool, i64, i64 {
    if previous && !value::fields(previous,
        " inputTokens outputTokens cachedReadTokens cacheCreationTokens reasoningTokens totalTokens modelCalls costUsdTicks costIsPartial usageIsIncomplete turnCount primaryModelId modelUsage ") {
        return false, 0, 0;
    }
    if incoming && !value::is_object(incoming) { return false, 0, 0; }
    var calls = 0;
    var tokens = 0;
    for key, index in ["inputTokens", "outputTokens", "cachedReadTokens", "cacheCreationTokens", "reasoningTokens", "totalTokens", "modelCalls", "costUsdTicks"] {
        let a = if json::member(previous, key) { value::number(previous, key, -1) } else { 0 };
        let b = if json::member(incoming, key) { value::number(incoming, key, -1) } else { 0 };
        if a < 0 || b < 0 || a > 9223372036854775807 - b { return false, 0, 0; }
        let sum = a + b;
        if key == "modelCalls" { calls = sum; }
        if key == "totalTokens" { tokens = sum; }
        if key != "costUsdTicks" || sum > 0 {
            if index != 0 { out.push(','); }
            json::format_key(out, key);
            json::format_int(out, sum);
        }
    }
    for key in ["costIsPartial", "usageIsIncomplete"] {
        let a, valid_a = json::as_bool(json::member(previous, key));
        let b, valid_b = json::as_bool(json::member(incoming, key));
        if (!valid_a && json::member(previous, key)) || (!valid_b && json::member(incoming, key)) { return false, 0, 0; }
        if a || b || (incomplete && key == "usageIsIncomplete") {
            out.push(',');
            json::format_key(out, key);
            out.append("true");
        }
    }
    return true, calls, tokens;
}
