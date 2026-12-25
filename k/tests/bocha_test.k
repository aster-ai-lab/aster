import std;
import http.client;
import aster_core;
import aster_web;
import aster_web.bocha;
import aster_web.circuit;

fn test_bocha_auth_and_body() {
    let raw = """search { engine "bocha" { api_key = "bocha-test" } engine "aster" { api_key = "gateway-test" } }""";
    var cat = config::Catalog { .. };
    var denied = http::Request { .. };
    assert(config::parse(raw, cat, false));
    assert(!web::provider_request("bocha", cat.headless.bocha, "secret", denied));
    assert(denied.headers.len == 0 && denied.url.len == 0);
    assert(config::parse(raw, cat, true));
    var req = http::Request { .. };
    assert(web::provider_request("bocha", cat.headless.bocha, " 中文 ", req));
    assert(!req.allow_private && !req.follow_redirects && req.url[..] == "https://api.bochaai.com/v1/web-search");
    assert(find(req.headers, "Authorization: Bearer bocha-test\r\n") >= 0);
    assert(find(req.headers, "gateway-test") < 0 && find(req.headers, "X-Project-Id") < 0);
    assert(req.body[..] == """{"query":"中文","summary":true,"count":10}""");
}

fn test_bocha_nested_and_flat_summary() {
    var rank = web::Ranking { .. };
    let api = web::ApiSettings { key: "synthetic-token", .. };
    let raw = """{"code":200,"data":{"webPages":{"totalEstimatedMatches":15,"value":[{"url":"https://example.org/a","name":"<b>Cedar</b>","summary":"Summarized","snippet":"Note"}]}}}""";
    assert(web::provider_results("bocha", api, raw, rank, 5) == 1);
    assert(rank.rows.len == 1 && rank.rows[0].positions[14] == 1);
    assert(web::part(rank.text, rank.rows[0].full) == "Summa");
    assert(web::source_names(rank.rows[0], true)[..] == "Bocha");
    let flat = """{"code":"SUCCESS","webpages":{"value":[{"displayUrl":"https://example.org/b"},{"name":"synthetic-token","url":"https://example.net/"}]}}""";
    assert(web::provider_results("bocha", api, flat, rank, 20) == 1);
    assert(rank.rows.len == 2 && find(rank.text, "synthetic-token") < 0);
}

fn test_bocha_atomic_validation() {
    var rank = web::Ranking { .. };
    for raw in [
        """{"webPages":{"value":[{"name":"A","url":"https://example.org/a"},{"summary":42}]}}""",
        """{"webPages":{"totalEstimatedMatches":-1}}""",
        """{"webpages":{"value":null}}""",
        """{"webpages":false}"""
    ] { assert(web::provider_results("bocha", web::ApiSettings { .. }, raw, rank, 0) == -1); }
    assert(rank.rows.len == 0);
}

fn test_bocha_status_and_quota() {
    var rank = web::Ranking { .. };
    let api = web::ApiSettings { .. };
    assert(web::provider_results("bocha", api, """{"code":403}""", rank, 0) == -11);
    assert(web::provider_results("bocha", api, """{"code":"Unauthorized"}""", rank, 0) == -12);
    assert(web::provider_results("bocha", api, """{"code":0}""", rank, 0) == 0);
    assert(web::bocha_http_error("""{"code":"429"}""", 400) == -10);
    assert(web::bocha_http_error("invalid", 503) == 503);
}

fn test_bocha_admission_and_isolation() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    let i = web::source_index("bocha");
    assert(i == 14 && i < web::SOURCE_COUNT && i < breaker::SLOT_COUNT);
    var tuning = web::SearchTuning { circuit: scope, .. };
    var log = web::SearchLog { .. };
    var plan: u8[>..] = [];
    var tickets: i64[21] = [-1; 21];
    web::admit_tier("aster bocha", tuning, log, plan, tickets, true, false);
    assert(plan[..] == "aster" && tickets[i] < 0 && log.outcomes.len == 0);
    assert(find(log.failures, "provider_not_ready") >= 0 && find(log.failures, "bocha") >= 0);
}
