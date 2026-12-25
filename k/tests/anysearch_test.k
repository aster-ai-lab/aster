import std;
import http.client;
import aster_core;
import aster_web;
import aster_web.circuit;

fn test_separate_api_credentials() {
    var cat = config::Catalog { .. };
    let raw = """search { engine "anysearch" { endpoint = "http://127.0.0.1:3240/search" api_key = "any-token" } engine "tavily" { project = "p1" api_key = "tav-token" } }""";
    assert(config::parse(raw, cat, false));
    assert(cat.headless.anysearch.key.len == 0);
    assert(config::parse(raw, cat, true));
    var req = http::Request { .. };
    assert(web::provider_request("anysearch", cat.headless.anysearch, " cedar ", req));
    assert(req.allow_private && !req.follow_redirects);
    assert(find(req.headers, "Authorization: Bearer any-token\r\n") >= 0);
    assert(find(req.headers, "tav-token") < 0 && find(req.headers, "X-Project-Id") < 0);
    assert(req.body[..] == """{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search","arguments":{"query":"cedar","max_results":10}}}""");
    var anon = http::Request { .. };
    assert(web::provider_request("anysearch", web::ApiSettings { .. }, "q", anon));
    assert(anon.url[..] == "https://api.anysearch.com/mcp");
    assert(find(anon.headers, "Authorization") < 0 && find(anon.headers, "X-Tavily") < 0);
}

fn test_anysearch_result_envelope() {
    var ranking = web::Ranking { .. };
    let api = web::ApiSettings { key: "hidden-key", .. };
    let raw = """{"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"data":{"results":[{"url":"https://example.org/one","title":"Cedar","snippet":"short","content":"longer","score":0.7},{"url":"https://example.org/two","title":"hidden-key"}]}}}}""";
    assert(web::provider_results("anysearch", api, raw, ranking, 4) == 1);
    assert(ranking.rows.len == 1 && ranking.rows[0].relevance[12] == 0.7);
    assert(web::part(ranking.text, ranking.rows[0].content) == "short");
    assert(web::part(ranking.text, ranking.rows[0].full) == "long");
    assert(find(ranking.text, "hidden-key") < 0);
    // A declared MCP tool error with no diagnostic is an invalid request.
    // It must not be interpreted as a successful empty structured result.
    let declared = """{"jsonrpc":"2.0","id":1,"result":{"isError":true,"structuredContent":{"results":[]}}}""";
    assert(web::provider_results("anysearch", api, declared, ranking, 0) == -9);
    for bad in [
        """{"jsonrpc":"2.0","id":1,"result":{"isError":"true","structuredContent":{"results":[]}}}""",
        """{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"results":[]}}}""",
        """{"jsonrpc":"2.0","id":"1","result":{"structuredContent":{"results":[]}}}""",
        """{"jsonrpc":"2.0","id":1,"error":{"code":-32602},"result":{"structuredContent":{"results":[]}}}""",
        """{"id":1,"result":{"structuredContent":{"results":[]}}}"""
    ] { assert(web::provider_results("anysearch", api, bad, ranking, 0) == -1); }
    assert(ranking.rows.len == 1);
}

fn test_anysearch_markdown_fallback() {
    var r = web::Ranking { .. };
    let api = web::ApiSettings { .. };
    let body = """{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"## Search Results\n### 1. Tree\n- **URL**: https://example.org/one\n- Pine\n- Cedar"}]}}""";
    assert(web::provider_results("anysearch", api, body, r, 32) == 1);
    assert(web::part(r.text, r.rows[0].full) == "Pine\nCedar");
    assert(web::anysearch_markdown(api, "## Search Results (1 results)\n### 1. Tree\n- **URL**: http://127.0.0.1/x", r, 32) == -1);
    assert(web::anysearch_markdown(api, "## Search Results (0 results)", r, 32) == 0);
}

fn test_distinct_api_circuit_slots() {
    let scope = breaker::create(1, 1000);
    defer breaker::dispose(scope);
    let state = breaker::Registry { .. };
    assert(scope.id != 0 && state.entries.len == breaker::SLOT_COUNT && breaker::SLOT_COUNT == web::SOURCE_COUNT);
    let i = web::source_index("anysearch");
    let ticket = breaker::admit(scope, i, 100);
    assert(ticket >= 0);
    breaker::settle(scope, i, ticket, "provider_rate_limited", 1, 101, 2000);
    assert(breaker::admit(scope, i, 110) < 0);
    assert(breaker::admit(scope, web::source_index("tavily"), 110) >= 0);
}

fn test_anysearch_rpc_errors() {
    var r = web::Ranking { .. };
    let api = web::ApiSettings { key: "never-echo", .. };
    var rpc = false;
    let limited = """{"jsonrpc":"2.0","id":1,"result":null,"error":{"code":-32001,"message":"RATE LIMIT exceeded quota never-echo"}}""";
    assert(web::parse_provider_results("anysearch", api, limited, r, 32, rpc) == -10 && rpc);
    let denied = """{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"\nPermission denied\nQuota exhausted"}]}}""";
    assert(web::parse_provider_results("anysearch", api, denied, r, 32, rpc) == -13 && !rpc);
    let bad_key = """{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"invalid API key never-echo"}]}}""";
    assert(web::provider_results("anysearch", api, bad_key, r, 32) == -12);
    assert(web::provider_failure(-12) == "provider_authentication");
    assert(web::provider_failure(-10) == "provider_rate_limited");
    assert(web::provider_failure(-13) == "provider_permission");
    assert(r.rows.len == 0 && r.text.len == 0);
}

fn test_anysearch_embedded_quota() {
    var r = web::Ranking { .. };
    let api = web::ApiSettings { .. };
    for raw in [
        """{"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"data":{"message":"Quota exceeded"}}}}""",
        """{"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"auto_registered":false}}}""",
        """{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"\nQuota depleted"}]}}"""
    ] { assert(web::provider_results("anysearch", api, raw, r, 0) == -11); }
    assert(web::provider_failure(-11) == "provider_quota");
    let ok = """{"jsonrpc":"2.0","id":1,"error":null,"result":{"structuredContent":{"message":"Quota exceeded","results":[]}}}""";
    assert(web::provider_results("anysearch", api, ok, r, 0) == 0);
    let unrelated = """{"jsonrpc":"2.0","id":9,"error":{"code":-32001,"message":"quota reached"}}""";
    assert(web::provider_results("anysearch", api, unrelated, r, 0) == -1);
}

fn test_anysearch_rpc_code_boundaries() {
    for code in [-32603,-32099,-32000] {
        assert(web::engine_rpc_error(code, false, false, false, false) == -14);
    }
    for code in [-32602,-32100,-31999,0] {
        assert(web::engine_rpc_error(code, false, false, false, false) == -9);
    }
    assert(web::provider_failure(-14) == "provider_unavailable");
    assert(web::provider_failure(-9) == "provider_invalid_request");
}
