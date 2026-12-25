import std;
import json;
import sync;
import aster_core;
import aster_web;

fn test_search_acl_rejects_bad_settings() {
    for body in ["search { timeout = -1 }", "search { engine { wiki { enabled = 2 } } }",
                 "search { engine { bing { weight = bad } } }", "search { engine { g { timeout = -1 } } }"] {
        var catalog = config::Catalog { .. };
        assert(!config::parse(body, catalog, true));
    }
}

fn test_search_acl_weighted_order_and_permission_selection() {
    let body = """
    search { timeout = 18 engine {
        wiki { weight = 2.5 timeout = 4 } bing { enabled = false }
        google { weight = 2.5 } duckduckgo { weight = 0.5 }
    } }
    """;
    var cat = config::Catalog { .. };
    assert(config::parse(body, cat, true) && cat.headless.search_sec == 18);
    var untrusted = config::Catalog { .. };
    assert(config::parse(body, untrusted, false));
    assert(untrusted.headless.engines.len == 0 && untrusted.headless.search_sec == 10);
    var plan: u8[>..] = [];
    var tuning = web::SearchTuning { .. };
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let args, err = json::parse("""{"query":"Synthetic","engines":["bing"]}""", nodes, bytes);
    assert(err.len == 0 && webtool::browser_request(json::member(args, "unused"), cat.headless));
    assert(!webtool::browser_request(args, cat.headless));
    assert(webtool::resolve_search(json::member(args, "unused"), cat.headless, plan, tuning));
    assert(plan[..] == "g wiki ddg" && tuning.configured);
    assert(tuning.seconds[web::source_index("wiki")] == 4);
    var rank = web::Ranking { tuning: tuning, .. };
    assert(web::contribute(rank, web::source_index("ddg"), 1, "https://a.example/a", "A", ""));
    assert(web::contribute(rank, web::source_index("wiki"), 1, "https://z.example/z", "Z", ""));
    web::rank(rank);
    assert(rank.rows.len == 2 && rank.rows[0].score == 2.5 && rank.rows[1].score == 0.5);
    plan.clear();
    assert(!webtool::resolve_search(json::member(args, "engines"), cat.headless, plan, tuning));
    assert(plan.len == 0 && tuning.selected[..] == "\"bing\"" && !tuning.configured);
    var out: u8[>..] = [];
    var details: u8[>..] = [];
    assert(!webtool::search(args, sync::cancel_token_none(), out, details, cat.headless));
    assert(find(details, "\"engine_selection_source\":\"request\"") > 0);
    assert(find(details, "\"selected_engines\":[\"bing\"]") > 0);
}

fn test_search_acl_no_fallback_when_no_engine_is_available() {
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let args, err = json::parse("""{"query":"Synthetic"}""", nodes, bytes);
    assert(err.len == 0);
    for name in ["wiki { enabled = false }", "unavailable {}"] {
        var cat = config::Catalog { .. };
        assert(config::parse(str("search { engine { ", name, " } }"), cat, true));
        var out: u8[>..] = [];
        var details: u8[>..] = [];
        assert(!webtool::search(args, sync::cancel_token_none(), out, details, cat.headless));
        assert(find(details, "\"engine_selection_source\":\"config\"") > 0);
        assert(find(details, "\"selected_engines\":[]") > 0);
    }
}

fn test_zero_weight_remains_zero_in_rendered_search_results() {
    var ranking = web::Ranking { .. };
    let wiki = web::source_index("wiki");
    ranking.tuning.weights[wiki] = 0.0;
    assert(web::contribute(ranking, wiki, 1, "https://example.org/result", "Title", "Body"));
    var hits = web::Hits { limit: 3, plain: false, .. };
    let health = web::render_window(ranking, hits);
    assert(health.usable == 1 && hits.count == 1);
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let row, err = json::parse(hits.body, nodes, bytes);
    let score, numeric = json::as_f64(json::member(row, "score"));
    assert(err.len == 0 && numeric && score == 0.0);
    assert(find(hits.body, "\"engines\":[\"Wikipedia\"]") > 0);
}
