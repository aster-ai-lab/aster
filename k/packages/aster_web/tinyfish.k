namespace web;
import std;
import json;
import .firecrawl;
import .tavily;
import .window;

fn tinyfish_http_error(raw: const u8[:], status: i64) -> i64 {
    var nodes: json::Node[>..] = [];
    var buffer: u8[>..] = [];
    let root, err = json::parse(raw, nodes, buffer);
    if err.len > 0 { return status; }
    var packet = root;
    let response = json::member(root, "Response");
    if response { match response.val { Obj => { packet .= response; }, _ => {}, } }
    for field in ["Error", "error", ""] {
        let obj = if field.len > 0 { json::member(packet, field) } else { packet };
        let upper, _ = json::as_string(json::member(obj, "Code"));
        let lower, _ = json::as_string(json::member(obj, "code"));
        let code = if upper.len > 0 { upper } else { lower };
        if code.len > 0 { return tinyfish_code(code, status); }
    }
    return status;
}

fn tinyfish_code(code: const u8[:], status: i64) -> i64 {
    if code == "MISSING_API_KEY" || code == "INVALID_API_KEY" || code == "UNAUTHORIZED" { return -12; }
    if code == "FORBIDDEN" || code == "SITE_BLOCKED" || code == "CONTENT_POLICY_VIOLATION" { return -13; }
    if code == "INSUFFICIENT_CREDITS" || code == "DAILY_LIMIT_EXCEEDED" || code == "FEATURE_NOT_AVAILABLE" { return -11; }
    if code == "RATE_LIMIT_EXCEEDED" { return -10; }
    if code == "RETRY_REQUIRED" || code == "SERVICE_BUSY" || code == "TIMEOUT" || code == "INTERNAL_ERROR" { return 503; }
    if code == "INVALID_INPUT" || code == "NOT_FOUND" { return -9; }
    return status;
}

fn tinyfish_results(api: const ApiSettings&, packet: json::Node?, ranking: Ranking&, full_bytes: i64) -> i64 {
    guard packet else { return -1; }
    match packet.val { Obj => {}, _ => { return -1; }, }
    if !optional_fields(packet, "request_id") { return -1; }
    for key in ["total_results", "page"] {
        let value = json::member(packet, key);
        guard value else { continue; }
        match value.val { Null => { continue; }, _ => {}, }
        let n, ok = json::as_i64(value);
        if !ok || n < 0 { return -1; }
    }
    let rows = json::member(packet, "results");
    guard rows else { return 0; }
    match rows.val { Null => { return 0; }, Arr => {}, _ => { return -1; }, }
    // Validate the whole response before any result enters the shared ranking.
    var row = rows.first;
    while row {
        match row.val { Obj => {}, _ => { return -1; }, }
        if !optional_fields(row, "title url snippet thumbnail_url date") { return -1; }
        row .= row.next;
    }
    var count = 0;
    var hit = rows.first;
    while hit {
        let address, _ = json::as_string(json::member(hit, "url"));
        let title, present = json::as_string(json::member(hit, "title"));
        let snippet, _ = json::as_string(json::member(hit, "snippet"));
        if provider_hit("tinyfish", api, ranking, count+1, full_bytes, address, if present { title } else { address }, snippet, "", -1.0) { count++; }
        hit .= hit.next;
    }
    return count;
}
