namespace web;
import std;
import json;
import math;
import .tavily;
import .firecrawl;
import .markup;
import .window;

fn cloud_engine(name: const u8[:]) -> bool {
    return name == "aliyun" || name == "tencent";
}

fn cloud_failure(name: const u8[:], code: const u8[:], fallback: i64) -> i64 {
    if name == "aliyun" {
        if code == "InvalidAccessKeyId.NotFound" { return -12; }
        if code == "Retrieval.NotActivate" || code == "Retrieval.NotAuthorised" { return -13; }
        if code == "Retrieval.Arrears" || code == "Retrieval.TestUserPeriodExpired" || code == "Retrieval.TestUserQueryPerDayExceeded" { return -11; }
        if code == "Retrieval.Throttling.User" { return -10; }
        if code == "Retrieval.InvalidPublishedDate" || code == "InvalidParameter" { return -9; }
        if code == "InternalServerError" { return -14; }
    } else {
        if code == "UnauthorizedOperation" || code == "AuthFailure" { return -12; }
        if code == "ResourceNotFound" { return -13; }
        if code == "ResourceUnavailable" { return -11; }
        if code == "RequestLimitExceeded" { return -10; }
        if code == "InvalidParameter" { return -9; }
        if code == "InternalError" { return -14; }
    }
    return fallback;
}

fn cloud_code(name: const u8[:], packet: json::Node?, fallback: i64) -> i64 {
    for key in ["Error", "error", ""] {
        let field = if key.len == 0 { packet } else { json::member(packet, key) };
        for alias in ["Code", "code"] {
            let code, _ = json::as_string(json::member(field, alias));
            if code.len > 0 { return cloud_failure(name, code, fallback); }
        }
    }
    return fallback;
}

fn cloud_object(field: json::Node?) -> bool {
    guard field else { return false; }
    match field.val { Obj => { return true; }, _ => { return false; }, }
}

fn cloud_http_error(name: const u8[:], raw: const u8[:], status: i64) -> i64 {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(raw, nodes, strings);
    if err.len > 0 { return status; }
    let nested = json::member(root, "Response");
    return cloud_code(name, if cloud_object(nested) { nested } else { root }, status);
}

fn cloud_list(field: json::Node?, strings: bool) -> bool {
    guard field else { return true; }
    match field.val { Null => { return true; }, Arr => {}, _ => { return false; }, }
    if strings {
        var item = field.first;
        while item {
            match item.val { Str => {}, _ => { return false; }, }
            item .= item.next;
        }
    }
    return true;
}

fn cloud_hit_valid(row: json::Node?, ali: bool) -> bool {
    if !cloud_object(row) || !cloud_list(json::member(row, "images"), true) { return false; }
    if !ali && !cloud_list(json::member(row, "pics"), false) { return false; }
    let score = json::member(row, if ali { "rerankScore" } else { "score" });
    if score {
        match score.val {
            Null => {},
            _ => { let n, ok = json::as_f64(score); if !ok || !is_finite(n) { return false; } },
        }
    }
    return optional_fields(row, if ali { "title link snippet publishedTime mainText hostLogo" }
                                 else { "title url passage content date favicon" });
}

fn aliyun_valid(packet: json::Node?) -> bool {
    if !optional_fields(packet, "requestId code message") { return false; }
    let info = json::member(packet, "searchInformation");
    if info {
        match info.val { Null => {}, Obj => {}, _ => { return false; }, }
        let elapsed = json::member(info, "searchTime");
        if elapsed {
            match elapsed.val {
                Null => {},
                _ => { let n, ok = json::as_i64(elapsed); if !ok || n < 0 { return false; } },
            }
        }
    }
    for key in ["pageItems", "sceneItems"] {
        let rows = json::member(packet, key);
        if !cloud_list(rows, false) { return false; }
        guard rows else { continue; }
        var item = rows.first;
        while item {
            if key == "pageItems" {
                if !cloud_hit_valid(item, true) { return false; }
            } else if !cloud_object(item) || !optional_fields(item, "detail") { return false; }
            item .= item.next;
        }
    }
    return true;
}

fn cloud_page(name: const u8[:], api: const ApiSettings&, row: json::Node?, ranking: Ranking&, position: i64, full_bytes: i64) -> bool {
    let ali = name == "aliyun";
    if !ali && !cloud_hit_valid(row, false) { return false; }
    let link, _ = json::as_string(json::member(row, if ali { "link" } else { "url" }));
    let title, present = json::as_string(json::member(row, "title"));
    let passage, _ = json::as_string(json::member(row, if ali { "snippet" } else { "passage" }));
    let text, _ = json::as_string(json::member(row, if ali { "mainText" } else { "content" }));
    let relevance, ok = json::as_f64(json::member(row, if ali { "rerankScore" } else { "score" }));
    if echoes(api, title) || echoes(api, passage) || echoes(api, text) { return false; }
    var heading: u8[>..] = [];
    var snippet: u8[>..] = [];
    var body: u8[>..] = [];
    if present { extract(title, false, false, heading); } else { heading.append(link); }
    extract(passage, false, false, snippet);
    if full_bytes > 0 { extract(text, false, false, body); }
    return provider_hit(name, api, ranking, position, full_bytes, link, heading, snippet, body,
                        if ok { clamp(relevance, 0.0, 1.0) } else { -1.0 });
}

fn cloud_results(name: const u8[:], api: const ApiSettings&, root: json::Node?, ranking: Ranking&, full_bytes: i64, failed: bool&) -> i64 {
    let ali = name == "aliyun";
    let nested = json::member(root, "Response");
    let packet = if !ali && cloud_object(nested) { nested } else { root };
    if !cloud_object(packet) { return -1; }
    if ali {
        // IQS deserializes the entire envelope before consuming up to ten hits.
        if !aliyun_valid(packet) { return -1; }
        let code, _ = json::as_string(json::member(packet, "code"));
        if code.len > 0 { failed = true; return cloud_failure(name, code, -9); }
    } else {
        if json::member(packet, "Error") { failed = true; return cloud_code(name, packet, -9); }
        if !optional_fields(packet, "RequestId Version Msg") || !cloud_list(json::member(packet, "Pages"), false) { return -1; }
    }
    let rows = json::member(packet, if ali { "pageItems" } else { "Pages" });
    guard rows else { return 0; }
    var count = 0;
    var seen = 0;
    var row = rows.first;
    while row && seen < (if ali { 10 } else { 50 }) {
        seen++;
        // Tencent permits JSON strings and objects in one result array.
        let encoded, quoted = json::as_string(row);
        if !ali && quoted {
            var nodes: json::Node[>..] = [];
            var strings: u8[>..] = [];
            let obj, err = json::parse(encoded, nodes, strings);
            if err.len == 0 && cloud_page(name, api, obj, ranking, count+1, full_bytes) { count++; }
        } else if cloud_page(name, api, row, ranking, count+1, full_bytes) { count++; }
        row .= row.next;
    }
    return count;
}
