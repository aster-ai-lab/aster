import std;
import aster_core;
import aster_web;

fn test_reject_invalid_search_tier() {
    for body in ["search { cascade_order = [\"bogus\"] }", "search { cascadeOrder = \"http\" }"] {
        var catalog = config::Catalog { .. };
        assert(!config::parse(body, catalog, true));
    }
}

fn test_trusted_cascade_order() {
    let body = """search { cascade_order = ["api", "headless", "headless", "http"] }""";
    var trusted = config::Catalog { .. };
    var local = config::Catalog { .. };
    assert(config::parse(body, trusted, true) && trusted.headless.browser_first);
    assert(config::parse(body, local, false) && !local.headless.browser_first);
    var normal = config::Catalog { .. };
    assert(config::parse("""search { cascadeOrder = ["http","headless"] }""", normal, true));
    assert(!normal.headless.browser_first);
    var first: u8[>..] = [];
    var second: u8[>..] = [];
    web::split_tiers("wiki g bing baidu", trusted.headless.browser_first, first, second);
    assert(first[..] == "g baidu" && second[..] == "wiki bing");
}

fn test_cascade_health_and_deadline() {
    var ranking = web::Ranking { .. };
    assert(web::needs_fallback(ranking, 1));
    assert(web::contribute(ranking, web::source_index("wiki"), 1, "https://a.example/a", "A", ""));
    assert(!web::needs_fallback(ranking, 1) && web::needs_fallback(ranking, 2));
    assert(web::contribute(ranking, web::source_index("bing"), 1, "https://b.example/a", "B", ""));
    assert(!web::needs_fallback(ranking, 2) && web::needs_fallback(ranking, 3));
    assert(web::tier_budget(0, true) == 0 && web::tier_budget(1, true) == 1);
    assert(web::tier_budget(501, true) == 250 && web::tier_budget(501, false) == 501);
}
