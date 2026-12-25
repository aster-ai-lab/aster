import std;
import http.client;
import aster_core;
import aster_web;
import aster_web.firecrawl;
import aster_web.circuit;

fn test_firecrawl_auth_and_body() {
    let raw = """search { engine "firecrawl" { api_key = "firecrawl-test" } engine "aster" { api_key = "gateway-test" } }""";
    var cat = config::Catalog { .. };
    var denied = http::Request { .. };
    assert(config::parse(raw, cat, false));
    assert(!web::provider_request("firecrawl", cat.headless.firecrawl, "secret", denied));
    assert(denied.headers.len == 0 && denied.url.len == 0);
    assert(config::parse(raw, cat, true));
    var req = http::Request { .. };
    assert(web::provider_request("firecrawl", cat.headless.firecrawl, " 中文 ", req));
    assert(!req.allow_private && !req.follow_redirects && req.url[..] == "https://api.firecrawl.dev/v2/search");
    assert(find(req.headers, "Authorization: Bearer firecrawl-test\r\n") >= 0);
    assert(find(req.headers, "gateway-test") < 0 && find(req.headers, "X-Project-Id") < 0);
    assert(req.body[..] == """{"query":"中文","limit":10}""");
}

fn test_firecrawl_admission_and_isolation() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    let i = web::source_index("firecrawl");
    assert(i == 15 && i < web::SOURCE_COUNT && i < breaker::SLOT_COUNT);
    var tuning = web::SearchTuning { circuit: scope, .. };
    var log = web::SearchLog { .. };
    var plan: u8[>..] = [];
    var tickets: i64[21] = [-1; 21];
    web::admit_tier("aster firecrawl", tuning, log, plan, tickets, true, true, false);
    assert(plan[..] == "aster" && tickets[i] < 0 && log.outcomes.len == 0);
    assert(find(log.failures, "provider_not_ready") >= 0 && find(log.failures, "firecrawl") >= 0);
}

fn test_firecrawl_results_order_redaction_and_markdown() {
    var ranking = web::Ranking { .. };
    let api = web::ApiSettings { key: "synthetic-token", .. };
    let raw = """{"success":true,"creditsUsed":1.5,"data":{"web":[{"url":"https://example.org/1","title":"Title","description":"Public","markdown":"Cedar evidence"},{"url":"https://example.org/2","title":"synthetic-token"}],"developer":[{"url":"https://example.org/3"}],"news":[{"url":"https://example.org/4","snippet":"Paper"}],"images":[{"imageUrl":"https://example.org/5"}]}}""";
    assert(web::provider_results("firecrawl", api, raw, ranking, 5) == 4);
    assert(ranking.rows.len == 4 && find(ranking.text, "synthetic-token") < 0);
    assert(web::part(ranking.text, ranking.rows[0].full) == "Cedar");
    for row, i in ranking.rows {
        assert(row.positions[15] == i+1 && row.positions[14] == 0);
        assert(web::source_names(row, true)[..] == "Firecrawl");
    }
}

fn test_firecrawl_validates_entire_envelope_before_ranking() {
    var rank = web::Ranking { .. };
    let api = web::ApiSettings { .. };
    for raw in ["{}", """{"success":1}""", """{"success":true,"data":[]}""",
        """{"success":true,"data":{"news":null}}""", """{"success":true,"creditsUsed":"1"}""",
        """{"success":true,"data":{"web":[{"url":"https://example.org"}],"images":[{"imageUrl":3}]}}"""
    ] { assert(web::provider_results("firecrawl", api, raw, rank, 0) == -1); }
    assert(rank.rows.len == 0);
    assert(web::provider_results("firecrawl", api, """{"success":true,"data":null}""", rank, 0) == 0);
    assert(web::provider_results("firecrawl", api, """{"success":false,"code":"INVALID_API_KEY"}""", rank, 0) == -12);
    assert(web::provider_results("firecrawl", api, """{"success":false,"error":"No credits"}""", rank, 0) == -11);
    assert(web::firecrawl_http_error("""{"code":"RATE_LIMITED"}""", 400) == -10);
    assert(web::firecrawl_http_error("not json", 503) == 503);
}
