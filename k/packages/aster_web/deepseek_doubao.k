namespace web;
import std;
import json;
import .tavily;
import .firecrawl;
import .cloud;
import .markup;
import .window;

fn llm_search_engine(name: const u8[:]) -> bool {
    return name == "deepseek" || name == "doubao";
}

fn doubao_failure(code: const u8[:], fallback: i64) -> i64 {
    if code == "invalid_api_key" || code == "10403" || code == "700901" || code == "InvalidAccessKey" { return -12; }
    if code == "10406" || code == "10407" || code == "10408" || code == "10412" || code == "FunctionUnavailable" { return -11; }
    if code == "429" || code == "100018" || code == "700429" || code == "FlowLimitExceeded" { return -10; }
    if code == "100013" { return -13; }
    if code == "10400" || code == "10402" || code == "10409" { return -9; }
    if code == "10500" { return -14; }
    return fallback;
}

fn doubao_code(error: json::Node?, fallback: i64) -> i64 {
    if !cloud_object(error) { return fallback; }
    let code, has_code = json::as_string(json::member(error, "Code"));
    if has_code && code.len > 0 {
        let mapped = doubao_failure(code, 0);
        if mapped != 0 { return mapped; }
    }
    let code_n, has_n = json::as_i64(json::member(error, "CodeN"));
    if has_n {
        let mapped = doubao_failure(str(code_n)[..], 0);
        if mapped != 0 { return mapped; }
    }
    return fallback;
}

fn doubao_http_error(raw: const u8[:], status: i64) -> i64 {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(raw, nodes, strings);
    if err.len > 0 || !cloud_object(root) { return status; }
    let meta = json::member(root, "ResponseMetadata");
    let detail = json::member(meta, "Error");
    if cloud_object(detail) { return doubao_code(detail, status); }
    return status;
}

fn deepseek_results(api: const ApiSettings&, root: json::Node?, ranking: Ranking&, full_bytes: i64) -> i64 {
    if !cloud_object(root) { return -1; }
    let rows = json::member(root, "results");
    if !cloud_list(rows, false) { return -1; }
    guard rows else { return 0; }
    var check = rows.first;
    while check {
        if !cloud_object(check) || !optional_fields(check, "title url snippet summary content site_icon date") { return -1; }
        check .= check.next;
    }
    var count = 0;
    var row = rows.first;
    while row && count < 10 {
        let link, _ = json::as_string(json::member(row, "url"));
        let title, present = json::as_string(json::member(row, "title"));
        let passage, _ = json::as_string(json::member(row, "snippet"));
        let summary, _ = json::as_string(json::member(row, "summary"));
        if !echoes(api, title) && !echoes(api, passage) && !echoes(api, summary) {
            var heading: u8[>..] = [];
            var snippet: u8[>..] = [];
            var body: u8[>..] = [];
            if present && trim(title).len > 0 { extract(title, false, false, heading); }
            if trim(heading).len == 0 { heading.clear(); heading.append(link); }
            extract(passage, false, false, snippet);
            if full_bytes > 0 { extract(summary, false, false, body); }
            if provider_hit("deepseek", api, ranking, count + 1, full_bytes, link, heading, snippet, body, -1.0) { count++; }
        }
        row .= row.next;
    }
    return count;
}

fn doubao_results(api: const ApiSettings&, root: json::Node?, ranking: Ranking&, full_bytes: i64, failed: bool&) -> i64 {
    if !cloud_object(root) { return -1; }
    let meta = json::member(root, "ResponseMetadata");
    if meta {
        match meta.val { Null => {}, Obj => {}, _ => { return -1; }, }
        let detail = json::member(meta, "Error");
        if detail {
            match detail.val {
                Null => {},
                Obj => { failed = true; return doubao_code(detail, -9); },
                _ => { return -1; },
            }
        }
    }
    let result = json::member(root, "Result");
    if !cloud_object(result) { return -1; }
    let rows = json::member(result, "WebResults");
    if !cloud_list(rows, false) { return -1; }
    guard rows else { return 0; }
    var check = rows.first;
    while check {
        if !cloud_object(check) || !optional_fields(check, "Title Url Snippet Summary Content PublishTime LogoUrl") { return -1; }
        check .= check.next;
    }
    var count = 0;
    var row = rows.first;
    while row && count < 10 {
        let link, _ = json::as_string(json::member(row, "Url"));
        let title, present = json::as_string(json::member(row, "Title"));
        let passage, _ = json::as_string(json::member(row, "Snippet"));
        let summary, _ = json::as_string(json::member(row, "Summary"));
        let content, _ = json::as_string(json::member(row, "Content"));
        let text = if trim(summary).len > 0 { summary } else { content };
        if !echoes(api, title) && !echoes(api, passage) && !echoes(api, text) {
            var heading: u8[>..] = [];
            var snippet: u8[>..] = [];
            var body: u8[>..] = [];
            if present && trim(title).len > 0 { extract(title, false, false, heading); }
            if trim(heading).len == 0 { heading.clear(); heading.append(link); }
            extract(passage, false, false, snippet);
            if full_bytes > 0 { extract(text, false, false, body); }
            if provider_hit("doubao", api, ranking, count + 1, full_bytes, link, heading, snippet, body, -1.0) { count++; }
        }
        row .= row.next;
    }
    return count;
}
