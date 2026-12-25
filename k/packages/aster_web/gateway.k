// Aster's authenticated /v1/search endpoint. Credentials come from trusted
// configuration. Gateway errors never enter the results or model context.
namespace web;
import std;
import json;
import .tavily;
import .window;
import .markup;

fn gateway_code(raw: const u8[:]) -> i64 {
    let code = trim(raw);
    if code == "UNAUTHORIZED" || code == "INVALID_API_KEY" || code == "MISSING_API_KEY" { return -12; }
    if code == "PAYMENT_REQUIRED" || code == "INSUFFICIENT_CREDITS" || code == "QUOTA_EXCEEDED" { return -11; }
    if code == "RATE_LIMIT_EXCEEDED" || code == "RATE_LIMITED" { return -10; }
    if code == "FORBIDDEN" { return -13; }
    return 0;
}

fn gateway_field(node: json::Node?) -> i64 {
    for key in ["Code", "code"] {
        let text, ok = json::as_string(json::member(node, key));
        if ok && gateway_code(text) != 0 { return gateway_code(text); }
    }
    for key in ["Message", "message", "msg", "detail", "error"] {
        let raw, ok = json::as_string(json::member(node, key));
        if !ok { continue; }
        let text = lower(raw);
        if find(text, "credit") >= 0 || find(text, "quota") >= 0 || find(text, "payment required") >= 0 { return -11; }
    }
    return 0;
}

fn gateway_failure(packet: json::Node?) -> i64 {
    var source = packet;
    let response = json::member(packet, "Response");
    if response { match response.val { Obj => { source .= response; }, _ => {}, } }
    for key in ["Error", "error"] {
        let code = gateway_field(json::member(source, key));
        if code != 0 { return code; }
    }
    return gateway_field(source);
}

fn gateway_hits_valid(rows: json::Node?) -> bool {
    guard rows else { return true; }
    match rows.val { Arr => {}, _ => { return false; }, }
    var hit = rows.first;
    while hit {
        match hit.val { Obj => {}, _ => { return false; }, }
        for key in ["title", "description", "url", "markdown"] {
            let field = json::member(hit, key);
            if field { match field.val { Null => {}, Str => {}, _ => { return false; }, } }
        }
        hit .= hit.next;
    }
    return true;
}

fn gateway_add(api: const ApiSettings&, rows: json::Node?, ranking: Ranking&, full_bytes: i64, count: i64&) {
    guard rows else { return; }
    var hit = rows.first;
    while hit && count < 10 {
        let address, _ = json::as_string(json::member(hit, "url"));
        let title, _ = json::as_string(json::member(hit, "title"));
        let text, _ = json::as_string(json::member(hit, "description"));
        let raw, _ = json::as_string(json::member(hit, "markdown"));
        if !echoes(api, title) && !echoes(api, text) && !echoes(api, raw) {
            var heading: u8[>..] = [];
            var snippet: u8[>..] = [];
            var full: u8[>..] = [];
            extract(title, false, false, heading);
            extract(text, false, false, snippet);
            if full_bytes > 0 { extract(raw, false, false, full); }
            if trim(heading[..]).len == 0 { heading.clear(); heading.append(address); }
            if provider_hit("aster", api, ranking, count+1, full_bytes, address, heading, snippet, full, -1.0) { count++; }
        }
        hit .= hit.next;
    }
}

fn gateway_results(api: const ApiSettings&, packet: json::Node?, ranking: Ranking&, full_bytes: i64, failed: bool&) -> i64 {
    let success, declared = json::as_bool(json::member(packet, "success"));
    if !declared { return -1; }
    if !success {
        failed = true;
        let code = gateway_failure(packet);
        return if code == 0 { -9 } else { code };
    }
    let data = json::member(packet, "data");
    guard data else { return 0; }
    match data.val { Obj => {}, _ => { return -1; }, }
    let web_rows = json::member(data, "web");
    var other: json::Node? = null;
    let results = json::member(data, "results");
    if results {
        match results.val {
            Arr => { other .= results; },
            Obj => { other .= json::member(results, "web"); },
            Null => {},
            _ => { return -1; },
        }
    }
    // Validate both collections before mutating the shared cross-engine ranking.
    if !gateway_hits_valid(web_rows) || !gateway_hits_valid(other) { return -1; }
    var count = 0;
    gateway_add(api, web_rows, ranking, full_bytes, count);
    gateway_add(api, other, ranking, full_bytes, count);
    return count;
}

fn gateway_http_error(raw: const u8[:], status: i64) -> i64 {
    var nodes: json::Node[>..] = [];
    var buffer: u8[>..] = [];
    let packet, err = json::parse(raw, nodes, buffer);
    if err.len > 0 { return status; }
    let code = gateway_failure(packet);
    return if code == 0 { status } else { code };
}
