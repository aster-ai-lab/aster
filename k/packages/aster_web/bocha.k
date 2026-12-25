namespace web;
import std;
import json;
import .tavily;
import .markup;
import .result_html;
import .window;

fn bocha_code(packet: json::Node?, fallback: i64) -> i64 {
    let field = json::member(packet, "code");
    let number, numeric = json::as_i64(field);
    let text, string = json::as_string(field);
    let code = trim(text);
    if number == 401 || code == "401" || code == "Unauthorized" { return -12; }
    if number == 402 || number == 403 || code == "402" || code == "403" { return -11; }
    if number == 429 || code == "429" { return -10; }
    if number == 400 || code == "400" { return -9; }
    if fallback != 0 { return fallback; }
    if numeric && number > 0 && number != 200 { return -9; }
    if string && code.len > 0 && code != "200" && lower(code)[..] != "success" { return -9; }
    return 0;
}

fn bocha_http_error(raw: const u8[:], status: i64) -> i64 {
    var nodes: json::Node[>..] = [];
    var buffer: u8[>..] = [];
    let packet, err = json::parse(raw, nodes, buffer);
    if err.len > 0 { return status; }
    return bocha_code(packet, status);
}

// Validate both aliases before adding any rows to the shared ranking.
fn bocha_pages_valid(pages: json::Node?) -> bool {
    guard pages else { return true; }
    match pages.val { Null => { return true; }, Obj => {}, _ => { return false; }, }
    let total = json::member(pages, "totalEstimatedMatches");
    if total {
        match total.val {
            Null => {},
            _ => {
                let n, ok = json::as_i64(total);
                if !ok || n < 0 { return false; }
            },
        }
    }
    let rows = json::member(pages, "value");
    guard rows else { return true; }
    match rows.val { Arr => {}, _ => { return false; }, }
    var row = rows.first;
    while row {
        match row.val { Obj => {}, _ => { return false; }, }
        for key in ["name", "url", "displayUrl", "snippet", "summary", "siteIcon", "datePublished"] {
            let field = json::member(row, key);
            if field { match field.val { Null => {}, Str => {}, _ => { return false; }, } }
        }
        row .= row.next;
    }
    return true;
}

fn bocha_results(api: const ApiSettings&, packet: json::Node?, ranking: Ranking&, full_bytes: i64, failed: bool&) -> i64 {
    guard packet else { return -1; }
    match packet.val { Obj => {}, _ => { return -1; }, }
    let error = bocha_code(packet, 0);
    if error != 0 { failed = true; return error; }
    let data = json::member(packet, "data");
    var doc: json::Node? = null; doc .= packet;
    if json::member(data, "webPages") || json::member(data, "webpages") { doc .= data; }
    var pages = json::member(doc, "webPages");
    let alt = json::member(doc, "webpages");
    if !bocha_pages_valid(pages) || !bocha_pages_valid(alt) { return -1; }
    if pages { match pages.val { Null => { pages .= alt; }, _ => {}, } }
    else { pages .= alt; }
    let rows = json::member(pages, "value");
    guard rows else { return 0; }
    var hit = rows.first;
    var seen = 0;
    var count = 0;
    while hit && seen < 10 {
        seen++;
        let url, _ = json::as_string(json::member(hit, "url"));
        let display, _ = json::as_string(json::member(hit, "displayUrl"));
        let address = if source_url(url).len > 0 { url } else { display };
        let name, named = json::as_string(json::member(hit, "name"));
        let snippet, _ = json::as_string(json::member(hit, "snippet"));
        let summary, _ = json::as_string(json::member(hit, "summary"));
        if !echoes(api, name) && !echoes(api, snippet) && !echoes(api, summary) {
            var heading: u8[>..] = [];
            var text: u8[>..] = [];
            var full: u8[>..] = [];
            if named { extract(name, false, false, heading); } else { heading.append(address); }
            extract(snippet, false, false, text);
            if full_bytes > 0 { extract(summary, false, false, full); }
            if provider_hit("bocha", api, ranking, count+1, full_bytes, address, heading, text, full, -1.0) { count++; }
        }
        hit .= hit.next;
    }
    return count;
}
