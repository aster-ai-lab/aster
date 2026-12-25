namespace web;
import std;
import json;
import .tavily;
import .markup;
import .result_html;
import .window;

fn firecrawl_code(packet: json::Node?, fallback: i64) -> i64 {
    let code, _ = json::as_string(json::member(packet, "code"));
    if code == "UNAUTHORIZED" || code == "INVALID_API_KEY" || code == "MISSING_API_KEY" { return -12; }
    if code == "PAYMENT_REQUIRED" || code == "INSUFFICIENT_CREDITS" || code == "QUOTA_EXCEEDED" { return -11; }
    if code == "RATE_LIMIT_EXCEEDED" || code == "RATE_LIMITED" { return -10; }
    if code == "FORBIDDEN" { return -13; }
    let message, _ = json::as_string(json::member(packet, "message"));
    let error, _ = json::as_string(json::member(packet, "error"));
    let text = lower(if message.len > 0 { message } else { error });
    if find(text, "credit") >= 0 || find(text, "quota") >= 0 || find(text, "payment required") >= 0 { return -11; }
    return fallback;
}

fn firecrawl_http_error(raw: const u8[:], status: i64) -> i64 {
    var nodes: json::Node[>..] = [];
    var buffer: u8[>..] = [];
    let packet, err = json::parse(raw, nodes, buffer);
    if err.len > 0 { return status; }
    return firecrawl_code(packet, status);
}

fn optional_fields(row: json::Node?, keys: const u8[:]) -> bool {
    for key in split(keys, ' ') {
        let field = json::member(row, key);
        if field { match field.val { Null => {}, Str => {}, _ => { return false; }, } }
    }
    return true;
}

// Validate every typed collection before mutating the shared ranking.
fn firecrawl_valid(data: json::Node?) -> bool {
    guard data else { return true; }
    match data.val { Null => { return true; }, Obj => {}, _ => { return false; }, }
    for kind in ["web", "developer", "news", "images"] {
        let rows = json::member(data, kind);
        guard rows else { continue; }
        match rows.val { Arr => {}, _ => { return false; }, }
        let keys = if kind == "news" { "title snippet url date imageUrl" }
            else if kind == "images" { "title imageUrl url" } else { "url title description markdown category" };
        var hit = rows.first;
        while hit {
            match hit.val { Obj => {}, _ => { return false; }, }
            if !optional_fields(hit, keys) { return false; }
            hit .= hit.next;
        }
    }
    return true;
}

fn firecrawl_results(api: const ApiSettings&, packet: json::Node?, ranking: Ranking&, full_bytes: i64, failed: bool&) -> i64 {
    let success, valid = json::as_bool(json::member(packet, "success"));
    if !valid { return -1; }
    if !success { failed = true; return firecrawl_code(packet, -9); }
    let data = json::member(packet, "data");
    if !optional_fields(packet, "id warning") || !firecrawl_valid(data) { return -1; }
    let credits = json::member(packet, "creditsUsed");
    if credits {
        match credits.val {
            Null => {},
            _ => { let _, numeric = json::as_f64(credits); if !numeric { return -1; } },
        }
    }
    var count = 0;
    for kind in ["web", "developer", "news", "images"] {
        let rows = json::member(data, kind);
        guard rows else { continue; }
        var row = rows.first;
        while row && count < 10 {
            let page, _ = json::as_string(json::member(row, "url"));
            let image, _ = json::as_string(json::member(row, "imageUrl"));
            let url = if kind == "images" && source_url(page).len == 0 { image } else { page };
            let title, _ = json::as_string(json::member(row, "title"));
            let description, _ = json::as_string(json::member(row, if kind == "news" { "snippet" } else { "description" }));
            let markdown, _ = json::as_string(json::member(row, "markdown"));
            var heading: u8[>..] = [];
            var text: u8[>..] = [];
            var full: u8[>..] = [];
            extract(title, false, false, heading);
            if heading.len == 0 { heading.append(url); }
            if kind != "images" { extract(description, false, false, text); }
            if full_bytes > 0 && (kind == "web" || kind == "developer") { extract(markdown, false, false, full); }
            if !echoes(api, title) && !echoes(api, description) && !echoes(api, markdown) &&
               provider_hit("firecrawl", api, ranking, count+1, full_bytes, url, heading, text, full, -1.0) { count++; }
            row .= row.next;
        }
    }
    return count;
}
