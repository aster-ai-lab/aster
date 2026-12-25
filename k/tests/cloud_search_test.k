import std;
import http.client;
import aster_core;
import aster_web;
import aster_web.cloud;
import aster_web.circuit;

fn test_cloud_auth_and_body() {
    let raw = """search { engine "aliyun" { api_key = "key-alpha" } engine "tencent" { api_key = "key-beta" } }""";
    var cat = config::Catalog { .. };
    var denied = http::Request { .. };
    assert(config::parse(raw, cat, false));
    assert(!web::provider_request("aliyun", cat.headless.aliyun, "query", denied));
    assert(!web::provider_request("tencent", cat.headless.tencent, "query", denied));
    assert(denied.url.len == 0 && denied.headers.len == 0);
    assert(config::parse(raw, cat, true));
    var a = http::Request { .. };
    var b = http::Request { .. };
    assert(web::provider_request("aliyun", cat.headless.aliyun, " 桦树 ", a));
    assert(web::provider_request("tencent", cat.headless.tencent, " 桦树 ", b));
    assert(!a.allow_private && !a.follow_redirects && !b.allow_private && !b.follow_redirects);
    assert(a.url[..] == "https://cloud-iqs.aliyuncs.com/search/unified" && a.method[..] == "POST");
    assert(b.url[..] == "https://api.wsa.cloud.tencent.com/SearchPro" && b.method[..] == "POST");
    assert(find(a.headers, "Authorization: Bearer key-alpha\r\n") >= 0 && find(a.headers, "key-beta") < 0);
    assert(find(b.headers, "Authorization: Bearer key-beta\r\n") >= 0 && find(b.headers, "key-alpha") < 0);
    assert(a.body[..] == """{"query":"桦树","timeRange":"NoLimit","engineType":"LiteAdvanced","contents":{"mainText":false,"markdownText":false,"summary":false,"rerankScore":true},"advancedParams":{"numResults":"10"}}""");
    assert(b.body[..] == """{"Query":"桦树","Mode":0}""");
}

fn test_cloud_slots_and_readiness() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    assert(web::source_index("aliyun") == 17 && web::source_index("tencent") == 18);
    assert(web::SOURCE_COUNT == 21 && breaker::SLOT_COUNT == 21);
    var tuning = web::SearchTuning { circuit: scope, .. };
    var log = web::SearchLog { .. };
    var plan: u8[>..] = [];
    var tickets: i64[21] = [-1; 21];
    web::admit_tier("aliyun tencent", tuning, log, plan, tickets, false, false, false, false, false, true);
    assert(plan[..] == "tencent" && tickets[17] < 0 && find(log.failures, "aliyun") >= 0);
}

fn test_aliyun_atomic_results() {
    let api = web::ApiSettings { key: "key-alpha", .. };
    var rank = web::Ranking { .. };
    for raw in ["""{"pageItems":[{"link":"https://example.org/1"},{"images":[3]}]}""",
                """{"pageItems":[{"link":"https://example.org/2"}],"sceneItems":[{"detail":1}]}""",
                """{"searchInformation":{"searchTime":-1}}""", """{"code":123}"""] {
        assert(web::provider_results("aliyun", api, raw, rank, 0) == -1);
    }
    assert(rank.rows.len == 0);
    let raw = """{"pageItems":[{"link":"https://example.org/1","title":"cedar","rerankScore":3.2,"mainText":"<b>silver</b>"},{"link":"https://example.org/2","snippet":"key-alpha"}]}""";
    assert(web::provider_results("aliyun", api, raw, rank, 6) == 1);
    assert(rank.rows[0].positions[17] == 1 && rank.rows[0].relevance[17] == 1.0);
    assert(find(rank.text, "key-alpha") < 0 && web::part(rank.text, rank.rows[0].full) == "silver");
}

fn test_tencent_mixed_pages() {
    let api = web::ApiSettings { key: "key-beta", .. };
    var rank = web::Ranking { .. };
    let raw = """{"Response":{"Pages":["bad",{"url":"https://example.org/0","score":"invalid"},"{\"url\":\"https://example.org/1\",\"passage\":\"juniper\"}",{"url":"https://example.org/2","score":0.7},{"url":"https://example.org/3","title":"key-beta"}]}}""";
    assert(web::provider_results("tencent", api, raw, rank, 0) == 2);
    assert(rank.rows[0].positions[18] == 1 && rank.rows[1].positions[18] == 2);
    assert(find(rank.text, "juniper") >= 0 && find(rank.text, "key-beta") < 0);
    assert(web::provider_results("tencent", api, """{"Pages":null}""", rank, 0) == 0);
    assert(web::provider_results("tencent", api, """{"Pages":{}}""", rank, 0) == -1);
}

fn test_cloud_application_errors() {
    let api = web::ApiSettings { .. };
    var rank = web::Ranking { .. };
    assert(web::provider_results("aliyun", api, """{"code":"Retrieval.Arrears"}""", rank, 0) == -11);
    assert(web::provider_results("tencent", api, """{"Response":{"Error":{"Code":"RequestLimitExceeded"}}}""", rank, 0) == -10);
    assert(web::cloud_http_error("tencent", """{"Error":{"Code":"AuthFailure"}}""", 400) == -12);
    assert(web::cloud_http_error("aliyun", """{"code":"Retrieval.NotAuthorised"}""", 400) == -13);
    assert(web::cloud_http_error("tencent", "bad", 503) == 503);
    assert(web::provider_failure(web::cloud_failure("tencent", "InternalError", 400)) == "provider_unavailable");
}
