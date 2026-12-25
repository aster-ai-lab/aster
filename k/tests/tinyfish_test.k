import std;
import http.client;
import aster_core;
import aster_web;
import aster_web.tinyfish;
import aster_web.circuit;

fn test_tinyfish_request_credentials_and_query() {
    let raw = """search { engine "tinyfish" { api_key = "tiny-test-key" } }""";
    var cat = config::Catalog { .. };
    var req = http::Request { .. };
    assert(config::parse(raw, cat, false));
    assert(!web::provider_request("tinyfish", cat.headless.tinyfish, "secret", req));
    assert(req.url.len == 0 && req.headers.len == 0);
    assert(config::parse(raw, cat, true));
    assert(web::provider_request("tinyfish", cat.headless.tinyfish, " a&b ", req));
    assert(req.method[..] == "GET" && req.body.len == 0 && !req.follow_redirects && !req.allow_private);
    assert(req.url[..] == "https://api.search.tinyfish.ai/?query=a%26b");
    assert(find(req.headers, "x-api-key: tiny-test-key\r\n") >= 0 && find(req.headers, "Authorization") < 0);
}

fn test_tinyfish_admission() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    let i = web::source_index("tinyfish");
    assert(i == 16 && i < web::SOURCE_COUNT && i < breaker::SLOT_COUNT);
    var tuning = web::SearchTuning { circuit: scope, .. };
    var log = web::SearchLog { .. };
    var plan: u8[>..] = [];
    var tickets: i64[21] = [-1; 21];
    web::admit_tier("firecrawl tinyfish", tuning, log, plan, tickets, true, true, true, false);
    assert(plan[..] == "firecrawl" && tickets[i] < 0 && find(log.failures, "provider_not_ready") >= 0);
}

fn test_tinyfish_typed_results() {
    var rank = web::Ranking { .. };
    let api = web::ApiSettings { key: "tiny-test-key", .. };
    for raw in ["[]", """{"page":-1}""", """{"results":{}}""", """{"request_id":2}""",
        """{"results":[{"url":"https://example.org/1"},{"thumbnail_url":42}]}"""] {
        assert(web::provider_results("tinyfish", api, raw, rank, 0) == -1);
    }
    assert(rank.rows.len == 0);
    let payload = """{"results":[{"url":"https://example.org/1","snippet":"cedar"},{"url":"https://example.org/2","title":"tiny-test-key"}],"page":0}""";
    assert(web::provider_results("tinyfish", api, payload, rank, 0) == 1);
    assert(find(rank.text, "tiny-test-key") < 0 && find(rank.text, "cedar") >= 0);
    assert(rank.rows[0].positions[16] == 1 && web::source_names(rank.rows[0], true)[..] == "TinyFish");
    assert(web::tinyfish_http_error("""{"error":{"code":"DAILY_LIMIT_EXCEEDED"}}""", 400) == -11);
    assert(web::tinyfish_http_error("""{"Response":{"Error":{"Code":"SITE_BLOCKED"}}}""", 429) == -13);
    assert(web::tinyfish_http_error("""{"code":"RATE_LIMIT_EXCEEDED"}""", 400) == -10);
    assert(web::tinyfish_http_error("not json", 503) == 503);
}
