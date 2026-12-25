namespace web;
import std;
import json;
import text.unicode;
import .markup;
import .deadline;

// Never include untrusted diagnostics in a tool receipt.
fn classify_anysearch(code: i64, message: const u8[:]) -> i64 {
    let text = lower(unicode::truncate_utf8(message, 1200));
    return engine_rpc_error(code,
        find(text, "rate limit") >= 0 || find(text, "too many requests") >= 0,
        find(text, "quota") >= 0 || find(text, "credit") >= 0 || find(text, "limit reached") >= 0,
        find(text, "api key") >= 0 || find(text, "credential") >= 0 || find(text, "unauthorized") >= 0 || find(text, "authentication") >= 0,
        find(text, "permission") >= 0 || find(text, "forbidden") >= 0);
}

fn quota_marker(message: const u8[:]) -> bool {
    let text = lower(unicode::truncate_utf8(message, 1024));
    return find(text, "quota") >= 0 && (find(text, "exhaust") >= 0 || find(text, "exceed") >= 0 ||
           find(text, "deplet") >= 0 || find(text, "reached") >= 0);
}

fn embedded_quota(data: json::Node?) -> bool {
    if json::member(data, "auto_registered") { return true; }
    for key in ["status","code","error","message"] {
        let message, ok = json::as_string(json::member(data, key));
        if ok && quota_marker(message) { return true; }
    }
    return false;
}

fn anysearch_diagnostic(result: json::Node?, declared: bool) -> i64 {
    if !declared {
        let structured = json::member(result, "structuredContent");
        let data = json::member(structured, "data");
        if data {
            if embedded_quota(data) { return -11; }
        } else if embedded_quota(structured) { return -11; }
    }
    let content = json::member(result, "content");
    if content {
        var item = content.first;
        while item {
            let kind, _ = json::as_string(json::member(item, "type"));
            let text, ok = json::as_string(json::member(item, "text"));
            if kind == "text" && ok {
                for line in split(text, '\n') {
                    let first = trim(line);
                    if first.len == 0 { continue; }
                    if declared { return classify_anysearch(0, first); }
                    if quota_marker(first) { return -11; }
                    break;
                }
                break;
            }
            item .= item.next;
        }
    }
    return if declared { -9 } else { 0 };
}
