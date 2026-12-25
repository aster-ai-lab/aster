import std;
import http.client;
import aster_core;
import aster_web;
import aster_web.deepseek_doubao;
import aster_web.circuit;

fn test_deepseek_and_doubao_auth_and_requests() {
    let raw = """search { engine "deepseek" { api_key = "ds-key-alpha" } engine "doubao" { api_key = "db-key-beta" } }""";
    var cat = config::Catalog { .. };
    var denied = http::Request { .. };
    assert(config::parse(raw, cat, false));
    assert(!web::provider_request("deepseek", cat.headless.deepseek, "query", denied));
    assert(!web::provider_request("doubao", cat.headless.doubao, "query", denied));
    assert(denied.url.len == 0 && denied.headers.len == 0);

    assert(config::parse(raw, cat, true));
    var a = http::Request { .. };
    var b = http::Request { .. };
    assert(web::provider_request("deepseek", cat.headless.deepseek, " 银杏 ", a));
    assert(web::provider_request("doubao", cat.headless.doubao, " 银杏 ", b));
    assert(!a.allow_private && !a.follow_redirects && !b.allow_private && !b.follow_redirects);
    assert(a.url[..] == "https://api.deepseek.com/v1/tools/search" && a.method[..] == "POST");
    assert(b.url[..] == "https://open.feedcoopapi.com/search_api/web_search" && b.method[..] == "POST");
    assert(find(a.headers, "Authorization: Bearer ds-key-alpha\r\n") >= 0 && find(a.headers, "db-key-beta") < 0);
    assert(find(b.headers, "Authorization: Bearer db-key-beta\r\n") >= 0 && find(b.headers, "ds-key-alpha") < 0);
    assert(a.body[..] == """{"query":"银杏","count":10,"need_content":false}""");
    assert(b.body[..] == """{"Query":"银杏","SearchType":"web","Count":10}""");

    var too_long: u8[>..] = [];
    for _ in 129 { too_long.push('a'); }
    var rejected = http::Request { .. };
    assert(!web::provider_request("deepseek", cat.headless.deepseek, too_long[..], rejected));
}

fn test_deepseek_and_doubao_slots_and_readiness() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    assert(web::source_index("deepseek") == 19 && web::source_index("doubao") == 20);
    assert(web::SOURCE_COUNT == 21 && breaker::SLOT_COUNT == 21);
    var tuning = web::SearchTuning { circuit: scope, .. };
    var log = web::SearchLog { .. };
    var plan: u8[>..] = [];
    var tickets: i64[21] = [-1; 21];
    web::admit_tier("deepseek doubao", tuning, log, plan, tickets, false, false, false, false, false, false, false, true);
    assert(plan[..] == "doubao" && tickets[19] < 0 && tickets[20] == 0 && find(log.failures, "deepseek") >= 0);
}

fn test_deepseek_atomic_results_and_redaction() {
    let api = web::ApiSettings { key: "ds-key-alpha", .. };
    var rank = web::Ranking { .. };
    for raw in ["[]", """{"results":{}}""", """{"results":[{"url":"https://example.org/1"},{"title":42}]}"""] {
        assert(web::provider_results("deepseek", api, raw, rank, 0) == -1);
    }
    assert(rank.rows.len == 0);
    assert(web::provider_results("deepseek", api, """{"results":null}""", rank, 0) == 0);
    let raw = """{"results":[{"url":"https://example.org/1","title":"Pine","snippet":"needle","summary":"<b>full summary</b>"},{"url":"https://example.org/2","snippet":"ds-key-alpha"}]}""";
    assert(web::provider_results("deepseek", api, raw, rank, 12) == 1);
    assert(rank.rows[0].positions[19] == 1 && find(rank.text, "ds-key-alpha") < 0);
    assert(web::part(rank.text, rank.rows[0].full) == "full summary");
}

fn test_doubao_results_and_application_errors() {
    let api = web::ApiSettings { key: "db-key-beta", .. };
    var rank = web::Ranking { .. };
    for raw in ["[]", """{"Result":null}""", """{"Result":{"WebResults":{}}}""",
                """{"Result":{"WebResults":[{"Url":"https://example.org/1"},{"Title":123}]}}"""] {
        assert(web::provider_results("doubao", api, raw, rank, 0) == -1);
    }
    assert(rank.rows.len == 0);
    let ok = """{"ResponseMetadata":{"RequestId":"req-1"},"Result":{"WebResults":[{"Title":"Maple","Url":"https://example.org/1","Snippet":"leaf","Summary":"<i>card body</i>"},{"Title":"CardOnly","Snippet":"no url"},{"Url":"https://example.org/2","Snippet":"db-key-beta"}]}}""";
    assert(web::provider_results("doubao", api, ok, rank, 9) == 1);
    assert(rank.rows[0].positions[20] == 1 && find(rank.text, "db-key-beta") < 0);
    assert(web::part(rank.text, rank.rows[0].full) == "card body");

    assert(web::provider_results("doubao", api, """{"ResponseMetadata":{"Error":{"Code":"invalid_api_key","CodeN":700901}}}""", rank, 0) == -12);
    assert(web::provider_results("doubao", api, """{"ResponseMetadata":{"Error":{"Code":"10406"}}}""", rank, 0) == -11);
    assert(web::provider_results("doubao", api, """{"ResponseMetadata":{"Error":{"Code":"FlowLimitExceeded"}}}""", rank, 0) == -10);
    assert(web::provider_results("doubao", api, """{"ResponseMetadata":{"Error":{"Code":"unknown","CodeN":700429}}}""", rank, 0) == -10);
    assert(web::provider_results("doubao", api, """{"ResponseMetadata":{"Error":{"Code":"100013"}}}""", rank, 0) == -13);
    assert(web::provider_results("doubao", api, """{"ResponseMetadata":{"Error":{"Code":"10500"}}}""", rank, 0) == -14);
    assert(web::doubao_http_error("""{"ResponseMetadata":{"Error":{"Code":"InvalidAccessKey"}}}""", 400) == -12);
    assert(web::doubao_http_error("not-json", 503) == 503);
}
