import std;
import http.client;
import json;
import aster_core;
import aster_web;
import aster_web.circuit;

fn test_tavily_settings_trusted_only() {
    let raw = """search { cascade_order = ["headless","headless","api","http"] engine "tavily" { endpoint = "http://127.0.0.1:3210/search" api_key = "abc123" project = "sample" } }""";
    var cat = config::Catalog { .. };
    assert(config::parse(raw, cat, false));
    assert(cat.headless.tavily.key.len == 0 && cat.headless.tavily.endpoint.len == 0);
    assert(config::parse(raw, cat, true));
    assert(cat.headless.api_slot == 1 && cat.headless.browser_first);
    var req = http::Request { .. };
    assert(web::provider_request("tavily", cat.headless.tavily, "Graph theory", req));
    assert(req.allow_private && !req.follow_redirects && req.method[..] == "POST");
    assert(find(req.headers[..], "Authorization: Bearer abc123\r\n") >= 0);
    assert(find(req.headers[..], "X-Project-Id: sample\r\n") >= 0);
    assert(find(req.body[..], "abc123") < 0 && find(req.headers[..], "keyless") < 0);
}

fn test_tavily_anonymous_wire_and_boundary() {
    var req = http::Request { .. };
    assert(web::provider_request("tavily", web::ApiSettings { .. }, "a\"b", req));
    assert(!req.allow_private && req.url[..] == "https://api.tavily.com/search");
    assert(find(req.headers[..], "X-Tavily-Access-Mode: keyless") >= 0);
    assert(find(req.headers[..], "Authorization:") < 0);
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let doc, err = json::parse(req.body, nodes, text);
    let term, ok = json::as_string(json::member(doc,"query"));
    assert(err.len == 0 && ok && term == "a\"b");
    for addr in ["http://example.org/api", "https://evil@domain.test/api", "https://example.org/#frag", "http://127.0.0.1.evil.test/api"] {
        var invalid = web::ApiSettings { .. };
        invalid.endpoint.append(addr);
        var blocked = http::Request { .. };
        assert(!web::provider_request("tavily", invalid, "x", blocked));
    }
    var key = web::ApiSettings { key: "bad\r\nheader", .. };
    assert(!web::provider_request("tavily", key, "x", req));
}

fn test_tavily_result_safety_and_ranking() {
    var ranking = web::Ranking { .. };
    let api = web::ApiSettings { key: "secret-key", project: "hidden-project", .. };
    let body = """{"results":[{"title":"secret-key","url":"https://example.org/leak"},{"title":"Local","url":"http://127.0.0.1/private"},{"title":"Valid","url":"https://example.org/a","content":"Text","raw_content":"abcdefgh","score":0.75},{"title":"Bad","url":"https://example.org/b","content":"hidden-project"}]}""";
    assert(web::provider_results("tavily", api, body, ranking, 5) == 1);
    assert(ranking.rows.len == 1 && ranking.rows[0].relevance[11] == 0.75);
    assert(web::part(ranking.text, ranking.rows[0].full) == "abcde");
    assert(find(ranking.text[..],"secret-key") < 0 && find(ranking.text[..],"hidden-project") < 0);
    assert(web::provider_results("tavily", api, "{\"results\":[]}", ranking, 0) == 0);
    assert(web::provider_results("tavily", api, "{\"results\":{}}", ranking, 0) == -1);
}

fn test_tavily_status_and_circuit() {
    assert(web::provider_failure(400) == "provider_invalid_request");
    assert(web::provider_failure(401) == "provider_authentication");
    assert(web::provider_failure(432) == "provider_quota");
    assert(web::provider_failure(403) == "provider_permission");
    assert(web::provider_failure(503) == "provider_unavailable");
    let scope = breaker::create();
    defer breaker::dispose(scope);
    let idx = web::source_index("tavily");
    let ticket = breaker::admit(scope, idx, 0);
    assert(ticket >= 0);
    breaker::settle(scope, idx, ticket, web::provider_failure(429), 1, 2, 2000);
    assert(breaker::admit(scope, idx, 100) < 0);
    assert(breaker::admit(scope, web::source_index("wiki"), 100) >= 0);
}
