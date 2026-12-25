import std;
import http.client;
import aster_core;
import aster_web;
import aster_web.gateway;
import aster_web.circuit;

fn test_gateway_trusted_config_and_wire() {
    let raw = """search { engine "aster" { endpoint = "http://127.0.0.1:8877/v1/search" api_key = "gateway-test" } engine "tavily" { api_key = "other-provider" } }""";
    var cat = config::Catalog { .. };
    assert(config::parse(raw, cat, false));
    var denied = http::Request { .. };
    assert(!web::provider_request("aster", cat.headless.gateway, "topic", denied));
    assert(denied.headers.len == 0 && denied.url.len == 0);
    assert(config::parse(raw, cat, true));
    var req = http::Request { .. };
    assert(web::provider_request("aster", cat.headless.gateway, " 茶叶 ", req));
    assert(req.allow_private && !req.follow_redirects);
    assert(req.url[..] == "http://127.0.0.1:8877/v1/search");
    assert(find(req.headers, "Authorization: Bearer gateway-test\r\n") >= 0);
    assert(find(req.headers, "other-provider") < 0 && find(req.headers, "X-Tavily") < 0);
    assert(req.body[..] == """{"query":"茶叶","limit":10,"sources":["web"]}""");
}

fn test_gateway_query_limit() {
    let opts = web::ApiSettings { key: "fake", .. };
    var query: u8[>..] = [];
    for i in 0..500 { query.append("é"); }
    var req = http::Request { .. };
    assert(web::provider_request("aster", opts, query, req));
    assert(req.url[..] == "http://127.0.0.1:8080/v1/search" && req.allow_private);
    query.push('x');
    var blocked = http::Request { .. };
    assert(!web::provider_request("aster", opts, query, blocked));
    assert(!web::provider_request("aster", web::ApiSettings { key: "fake", endpoint: "http://example.org/", .. }, "x", blocked));
}

fn test_gateway_grouped_and_flat_results() {
    var rank = web::Ranking { .. };
    let opts = web::ApiSettings { key: "private-token", .. };
    let grouped = """{"success":true,"data":{"web":[{"url":"https://example.org/a"}],"results":{"web":[{"title":"<b>Oak</b>","url":"https://example.org/b","description":"Leaf","markdown":"<i>hello</i>"},{"title":"ignored","url":"http://127.0.0.1/admin"},{"title":"private-token","url":"https://example.org/private"}]}}}""";
    assert(web::provider_results("aster", opts, grouped, rank, 5) == 2);
    assert(web::part(rank.text, rank.rows[0].title) == "https://example.org/a");
    assert(web::part(rank.text, rank.rows[1].title) == "Oak");
    assert(web::part(rank.text, rank.rows[1].full) == "hello");
    assert(find(rank.text, "private-token") < 0);
    let flat = """{"success":true,"data":{"results":[{"title":"Fir","url":"https://example.org/c"}]}}""";
    assert(web::provider_results("aster", opts, flat, rank, 0) == 1);
    assert(rank.rows.len == 3 && rank.rows[2].positions[13] == 1);
}

fn test_gateway_bad_response_is_atomic() {
    var rank = web::Ranking { .. };
    for raw in [
        """{"data":{"web":[]}}""",
        """{"success":true,"data":{"web":[{"title":"Partial","url":"https://example.org/a"}],"results":{"web":[{"title":3}]}}}""",
        """{"success":true,"data":{"results":"malformed"}}"""
    ] { assert(web::provider_results("aster", web::ApiSettings { .. }, raw, rank, 0) == -1); }
    assert(rank.rows.len == 0);
    assert(web::provider_results("aster", web::ApiSettings { .. }, """{"success":false,"error":{"code":"INSUFFICIENT_CREDITS"}}""", rank, 0) == -11);
    assert(web::gateway_http_error("""{"Response":{"Error":{"Code":"RATE_LIMITED"}}}""", 403) == -10);
    assert(web::gateway_http_error("broken response", 503) == 503);
    assert(web::gateway_http_error("""{"code":"INVALID_API_KEY"}""", 400) == -12);
}

fn test_gateway_separate_circuit() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    let i = web::source_index("aster");
    assert(i == 13 && i < web::SOURCE_COUNT && i < breaker::SLOT_COUNT);
    let ticket = breaker::admit(scope, i, 10);
    assert(ticket >= 0);
    breaker::settle(scope, i, ticket, "provider_quota", 1, 11);
    assert(breaker::admit(scope, i, 12) < 0);
    assert(breaker::admit(scope, web::source_index("anysearch"), 12) >= 0);
}
