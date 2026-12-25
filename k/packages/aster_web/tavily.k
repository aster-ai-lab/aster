// Provider credentials are supplied by the host. Never copy them into the
// public engine plan, ranking state, result payload or a redirect.
namespace web;
import std;
import json;
import sync;
import os;
import math;
import time;
import http.client;
import text.unicode;
import aster_http;
import .retry;
import .window;
import .deadline;
import .anysearch_error;
import .gateway;
import .bocha;
import .firecrawl;
import .tinyfish;
import .cloud;
import .deepseek_doubao;
import url;

struct ApiSettings {
    endpoint: u8[..2048] = "",
    key: u8[..2048] = "",
    project: u8[..256] = "",
}

fn native_engine(name: const u8[:]) -> bool { return llm_search_engine(name) || cloud_engine(name) || name == "tinyfish" || name == "firecrawl" || name == "bocha" || name == "aster" || name == "anysearch" || name == "tavily"; }

fn provider_header(raw: const u8[:]) -> bool {
    for c in raw { if c < 32 || c >= 127 { return false; } }
    return true;
}

fn provider_request(name: const u8[:], api: const ApiSettings&, query: const u8[:], req: http::Request&) -> bool {
    if !native_engine(name) { return false; }
    if (name == "aster" || name == "firecrawl") && (trim(api.key).len == 0 || unicode::rune_count(trim(query)) > 500) { return false; }
    if name == "deepseek" && (trim(api.key).len == 0 || unicode::rune_count(trim(query)) > 128) { return false; }
    if name == "doubao" && (trim(api.key).len == 0 || unicode::rune_count(trim(query)) > 1000) { return false; }
    if (cloud_engine(name) || name == "bocha" || name == "tinyfish") && trim(api.key).len == 0 { return false; }
    let base = if name == "deepseek" { "https://api.deepseek.com/v1/tools/search" }
               else if name == "doubao" { "https://open.feedcoopapi.com/search_api/web_search" }
               else if name == "aliyun" { "https://cloud-iqs.aliyuncs.com/search/unified" }
               else if name == "tencent" { "https://api.wsa.cloud.tencent.com/SearchPro" }
               else if name == "tinyfish" { "https://api.search.tinyfish.ai/" }
               else if name == "firecrawl" { "https://api.firecrawl.dev/v2/search" }
               else if name == "bocha" { "https://api.bochaai.com/v1/web-search" }
               else if name == "aster" { "http://127.0.0.1:8080/v1/search" }
               else if name == "anysearch" { "https://api.anysearch.com/mcp" } else { "https://api.tavily.com/search" };
    let address = if api.endpoint.len == 0 { base } else { api.endpoint[..] };
    if contains(address, '@') || contains(address, '#') || contains(address, '\\') ||
       !provider_header(address) || contains(address, ' ') || !provider_header(api.key) ||
       !provider_header(api.project) || trim(query).len == 0 || query.len > 1024 { return false; }
    var target = http::ParsedUrl { .. };
    if !http::parse_url(address, target) { return false; }
    let local = target.host[..] == "127.0.0.1" || target.host[..] == "::1" || target.host[..] == "localhost";
    if !target.is_https && !local { return false; }
    req.allow_private = local;
    req.follow_redirects = false;
    req.method.clear();
    if name == "tinyfish" {
        var encoded: u8[>..] = [];
        url::percent_encode(trim(query), encoded);
        if address.len + 7 + encoded.len > 2048 { return false; }
        req.method.append("GET");
        req.url.append(address);
        req.url.append(if contains(address, '?') { "&query=" } else { "?query=" });
        req.url.append(encoded);
        format(req.headers, "Accept: application/json\r\nAccept-Encoding: identity\r\nx-api-key: ", api.key[..], "\r\n");
        return true;
    }
    req.method.append("POST");
    req.url.append(address);
    req.headers.append("Content-Type: application/json\r\nAccept: application/json\r\nAccept-Encoding: identity\r\n");
    if api.key.len > 0 {
        format(req.headers, "Authorization: Bearer ", api.key[..], "\r\n");
        if name == "tavily" && api.project.len > 0 { format(req.headers, "X-Project-Id: ", api.project[..], "\r\n"); }
    }
    if name == "deepseek" {
        req.body.append("{\"query\":");
        json::format_string(req.body, trim(query));
        req.body.append(""","count":10,"need_content":false}""");
        return true;
    }
    if name == "doubao" {
        req.body.append("{\"Query\":");
        json::format_string(req.body, trim(query));
        req.body.append(""","SearchType":"web","Count":10}""");
        return true;
    }
    if cloud_engine(name) {
        req.body.append(if name == "aliyun" { "{\"query\":" } else { "{\"Query\":" });
        json::format_string(req.body, trim(query));
        if name == "tencent" { req.body.append(""","Mode":0}"""); }
        else { req.body.append(""","timeRange":"NoLimit","engineType":"LiteAdvanced","contents":{"mainText":false,"markdownText":false,"summary":false,"rerankScore":true},"advancedParams":{"numResults":"10"}}"""); }
        return true;
    }
    if name == "firecrawl" {
        req.body.append("{\"query\":");
        json::format_string(req.body, trim(query));
        req.body.append(""","limit":10}""");
        return true;
    }
    if name == "bocha" {
        req.body.append("{\"query\":");
        json::format_string(req.body, trim(query));
        req.body.append(""","summary":true,"count":10}""");
        return true;
    }
    if name == "aster" {
        req.body.append("{\"query\":");
        json::format_string(req.body, trim(query));
        req.body.append(""","limit":10,"sources":["web"]}""");
        return true;
    }
    if name == "anysearch" {
        req.headers.append("X-AnySearch-Client: aster-search/3.4.0\r\n");
        // One independent JSON-RPC exchange per HTTP connection.
        req.body.append("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search","arguments":{"query":""");
        json::format_string(req.body, trim(query));
        req.body.append(""","max_results":10}}}""");
        return true;
    }
    if api.key.len == 0 { req.headers.append("X-Tavily-Access-Mode: keyless\r\n"); }
    req.body.append("{\"query\":");
    json::format_string(req.body, trim(query));
    req.body.append(""","search_depth":"basic","max_results":10,"topic":"general","include_answer":false,"include_raw_content":"text","auto_parameters":false,"exact_match":false,"include_usage":false,"include_images":false,"include_image_descriptions":false,"include_favicon":false}""");
    return true;
}

fn echoes(api: const ApiSettings&, text: const u8[:]) -> bool {
    return (api.key.len > 0 && find(text, api.key[..]) >= 0) ||
           (api.project.len > 0 && find(text, api.project[..]) >= 0);
}

fn provider_hit(name: const u8[:], api: const ApiSettings&, ranking: Ranking&, position: i64, full_bytes: i64,
                address: const u8[:], title: const u8[:], text: const u8[:], full: const u8[:], signal: f64) -> bool {
    if echoes(api, address) || echoes(api, title) || echoes(api, text) || echoes(api, full) ||
       address.len > 2048 || contains(title, 0) || contains(text, 0) || contains(full, 0) { return false; }
    let heading = unicode::truncate_utf8(trim(title), 2048);
    let snippet = unicode::truncate_utf8(trim(text), 4096);
    let body = unicode::truncate_utf8(full, clamp(full_bytes, 0, 32768));
    let lost = title.len - heading.len + text.len - snippet.len + (if full_bytes > 0 { full.len - body.len } else { 0 });
    return contribute(ranking, source_index(name), position, address, heading, snippet, body, lost, "", signal);
}

fn anysearch_markdown(api: const ApiSettings&, raw: const u8[:], ranking: Ranking&, full_bytes: i64) -> i64 {
    var header = false;
    var expected = false;
    var seen = false;
    var title: u8[>..] = [];
    var link: u8[>..] = [];
    var body: u8[>..] = [];
    var count = 0;
    for source in split(raw, '\n') {
        let line = trim(source);
        if !header {
            if starts_with(line, "## Search Results") {
                header = true;
                let open = find(line, "(");
                if open >= 0 && open+1 < line.len { expected = line[open+1] >= '1' && line[open+1] <= '9'; }
            }
            continue;
        }
        if starts_with(line, "### ") {
            let dot = find(line, ". ");
            if dot < 5 || trim(line[dot+2..]).len == 0 { continue; }
            var valid = true;
            for c in line[4..dot] { if c < '0' || c > '9' { valid = false; } }
            if !valid { continue; }
            if title.len > 0 && provider_hit("anysearch", api, ranking, count+1, full_bytes, link, title, body, body, -1.0) { count++; }
            if count == 10 { return count; }
            seen = true;
            title.clear(); link.clear(); body.clear();
            title.append(trim(line[dot+2..]));
        } else if title.len > 0 && starts_with(line, "- **URL**:") {
            link.clear(); link.append(trim(line[10..]));
        } else if title.len > 0 && starts_with(line, "- ") {
            if body.len > 0 { body.push('\n'); }
            body.append(trim(line[2..]));
        }
    }
    if title.len > 0 && provider_hit("anysearch", api, ranking, count+1, full_bytes, link, title, body, body, -1.0) { count++; }
    if !header || ((expected || seen) && count == 0) { return -1; }
    return count;
}

fn anysearch_text(api: const ApiSettings&, result: json::Node?, ranking: Ranking&, full_bytes: i64) -> i64 {
    let diagnostic = anysearch_diagnostic(result, false);
    if diagnostic < 0 { return diagnostic; }
    let items = json::member(result, "content");
    guard items else { return -1; }
    var item = items.first;
    while item {
        let kind, _ = json::as_string(json::member(item, "type"));
        let text, ok = json::as_string(json::member(item, "text"));
        if kind == "text" && ok { return anysearch_markdown(api, text, ranking, full_bytes); }
        item .= item.next;
    }
    return -1;
}

fn provider_results(name: const u8[:], api: const ApiSettings&, raw: const u8[:], ranking: Ranking&, full_bytes: i64) -> i64 {
    var application_error = false;
    return parse_provider_results(name, api, raw, ranking, full_bytes, application_error);
}

fn parse_provider_results(name: const u8[:], api: const ApiSettings&, raw: const u8[:], ranking: Ranking&, full_bytes: i64, application_error: bool&) -> i64 {
    application_error = false;
    if raw.len == 0 || raw.len > 2097152 || !unicode::valid_utf8(raw) { return -1; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let packet, err = json::parse(raw, nodes, buf);
    if err.len > 0 { return -1; }
    if name == "deepseek" { return deepseek_results(api, packet, ranking, full_bytes); }
    if name == "doubao" { return doubao_results(api, packet, ranking, full_bytes, application_error); }
    if cloud_engine(name) { return cloud_results(name, api, packet, ranking, full_bytes, application_error); }
    if name == "tinyfish" { return tinyfish_results(api, packet, ranking, full_bytes); }
    if name == "firecrawl" { return firecrawl_results(api, packet, ranking, full_bytes, application_error); }
    if name == "bocha" { return bocha_results(api, packet, ranking, full_bytes, application_error); }
    if name == "aster" { return gateway_results(api, packet, ranking, full_bytes, application_error); }
    let rpc = name == "anysearch";
    let result = json::member(packet, "result");
    var rows = json::member(packet, "results");
    if rpc {
        let version, _ = json::as_string(json::member(packet, "jsonrpc"));
        let id, numeric = json::as_i64(json::member(packet, "id"));
        let flag = json::member(result, "isError");
        let failed, known = json::as_bool(flag);
        if version != "2.0" || !numeric || id != 1 { return -1; }
        let error = json::member(packet, "error");
        var present = false;
        if error { match error.val { Null => {}, _ => { present = true; }, } }
        if present {
            if result { match result.val { Null => {}, _ => { return -1; }, } }
            let code, valid = json::as_i64(json::member(error, "code"));
            let message, _ = json::as_string(json::member(error, "message"));
            if !valid { return -1; }
            application_error = true;
            return classify_anysearch(code, message);
        }
        if !result || (flag && !known) { return -1; }
        if failed { return anysearch_diagnostic(result, true); }
        let structured = json::member(result, "structuredContent");
        let data = json::member(structured, "data");
        if data { rows .= json::member(data, "results"); }
        else { rows .= json::member(structured, "results"); }
        if !rows { return anysearch_text(api, result, ranking, full_bytes); }
    }
    guard rows else { return -1; }
    match rows.val { Arr => {}, _ => { return -1; }, }
    var count = 0;
    var seen = 0;
    var row = rows.first;
    while row && count < 10 {
        seen++;
        let address, _ = json::as_string(json::member(row, "url"));
        let title, _ = json::as_string(json::member(row, "title"));
        let content, _ = json::as_string(json::member(row, "content"));
        let snippet, _ = json::as_string(json::member(row, "snippet"));
        let raw_text, _ = json::as_string(json::member(row, if rpc { "full_text" } else { "raw_content" }));
        let text = if rpc && trim(snippet).len > 0 { snippet } else { content };
        let full = if rpc && trim(raw_text).len == 0 { content } else { raw_text };
        let score, supplied = json::as_f64(json::member(row, "score"));
        let signal = if supplied && is_finite(score) { clamp(score, 0.0, 1.0) } else { -1.0 };
        if provider_hit(name, api, ranking, count+1, full_bytes, address, title, text, full, signal) { count++; }
        row .= row.next;
    }
    if seen > 0 && count == 0 { return if rpc { anysearch_text(api, result, ranking, full_bytes) } else { -1 }; }
    return count;
}

fn provider_call(name: const u8[:], api: const ApiSettings&, query: const u8[:], token: sync::CancelToken, duration: i64,
               ranking: Ranking&, full_bytes: i64, count: i64&, delay: i64&, observed: i64&) -> i64 {
    if duration < 1 || duration > 60000 { return -4; }
    let start = clock_ns();
    var req = http::Request { connect_timeout_ms: min(duration, 8000) as i32, timeout_ms: duration as i32,
                              max_response_bytes: 2097152, .. };
    if (llm_search_engine(name) || cloud_engine(name) || name == "tinyfish" || name == "firecrawl" || name == "bocha" || name == "aster") && trim(api.key).len == 0 { return -12; }
    if !provider_request(name, api, query, req) { return -9; }
    var stream = agent_http::Stream { .. };
    defer agent_http::stream_close(stream);
    var headers: u8[>..] = [];
    let status = agent_http::open_request(req, token, stream, headers);
    if status <= 0 { return engine_status(-2, (clock_ns()-start)/1000000, duration, sync::cancel_token_is_canceled(token)); }
    let rejected = status < 200 || status >= 300;
    if rejected {
        delay = retry_delay(headers, time::wall_ns()/1000000);
        if (name != "aster" && name != "bocha" && name != "firecrawl" && name != "tinyfish" && !cloud_engine(name) && !llm_search_engine(name)) || status < 400 { return status; }
        observed = status;
    }
    if stream.content_length > req.max_response_bytes { return if rejected { status } else { -3 }; }
    var raw: u8[>..] = [];
    var buf: u8[8192] = [0; 8192];
    loop {
        let before = clock_ns();
        let left = duration - (before-start)/1000000;
        if left < 1 || sync::cancel_token_is_canceled(token) { return -4; }
        let n = agent_http::stream_read(stream, buf[..], left as i32);
        if n == 0 { break; }
        if n < 0 {
            return engine_read_failure(n, (clock_ns()-before)/1000000, left, sync::cancel_token_is_canceled(token));
        }
        if n > req.max_response_bytes - raw.len { return -3; }
        raw.append(buf[..n]);
    }
    if stream.content_length >= 0 && raw.len != stream.content_length { return -3; }
    if rejected && name == "doubao" { return doubao_http_error(raw, status); }
    if rejected && name == "deepseek" { return status; }
    if rejected && cloud_engine(name) { return cloud_http_error(name, raw, status); }
    if rejected && name == "tinyfish" { return tinyfish_http_error(raw, status); }
    if rejected && name == "firecrawl" { return firecrawl_http_error(raw, status); }
    if rejected && name == "bocha" { return bocha_http_error(raw, status); }
    if rejected { return gateway_http_error(raw, status); }
    var application_error = false;
    let parsed = parse_provider_results(name, api, raw, ranking, full_bytes, application_error);
    if parsed <= -9 {
        if application_error { delay = retry_delay(headers, time::wall_ns()/1000000); }
        return parsed;
    }
    if parsed < 0 { return -3; }
    count = parsed;
    return status;
}

fn provider_failure(code: i64) -> const u8[:] {
    if code == -4 { return "timeout"; }
    if code == -7 { return "circuit_open"; }
    if code == -2 { return "provider_transport"; }
    if code == -3 { return "provider_invalid_response"; }
    if code == -12 || code == 401 { return "provider_authentication"; }
    if code == -11 || code == 402 || code == 432 || code == 433 { return "provider_quota"; }
    if code == -13 || code == 403 { return "provider_permission"; }
    if code == -10 || code == 429 { return "provider_rate_limited"; }
    if code == -9 || (code >= 400 && code < 500 && code != 408 && code != 425) { return "provider_invalid_request"; }
    return "provider_unavailable";
}
