import std;
import aster_core;
import aster_web;
import aster_web.engine_run;
import aster_web.result_html;

fn test_bing_rss_detection() {
    assert(web::is_bing_rss("<?xml version=\"1.0\"?><rss><channel></channel></rss>"));
    assert(web::is_bing_rss("  <rss version=\"2.0\"><channel></channel></rss>"));
    assert(!web::is_bing_rss("<!doctype html><html><body><ol id=\"b_results\"></ol></body></html>"));
}

fn test_bing_and_bing_cn_html_fallback_parses_results() {
    let html = """<html><body><ol id="b_results"><li class="b_algo"><h2><a href="https://example.org/graph">Graph Theory</a></h2><p>Nodes and edges.</p></li></ol></body></html>""";
    for engine in ["bing", "bing_cn"] {
        var hits = web::Hits { limit: 5, .. };
        var blocked = false;
        assert(web::checked_html(engine, html, hits, blocked));
        assert(!blocked && hits.count == 1);
        assert(find(hits.body, "https://example.org/graph") >= 0);
        assert(find(hits.body, "Graph Theory") >= 0);
    }
}

fn test_bing_html_challenge_and_homepage_rejected() {
    let captcha = """<html><body><div id="b_captcha"><form action="/captcha">verify</form></div></body></html>""";
    let homepage = """<html><body><header id="b_header"></header><main>Welcome to Bing</main></body></html>""";
    for engine in ["bing", "bing_cn"] {
        var hits = web::Hits { limit: 5, .. };
        var blocked = false;
        assert(!web::checked_html(engine, captcha, hits, blocked));
        assert(blocked && hits.count == 0);

        var home_hits = web::Hits { limit: 5, .. };
        var home_blocked = false;
        assert(!web::checked_html(engine, homepage, home_hits, home_blocked));
        assert(!home_blocked && home_hits.count == 0);
    }
}
