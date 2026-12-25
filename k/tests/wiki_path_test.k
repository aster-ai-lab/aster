import std;
import json;
import aster_core;
import aster_web;

fn test_wiki_article_parentheses_preserve_rust_display_url() {
    let response = """{"query":{"search":[{"title":"Edge (graph theory)","snippet":"test"},{"title":"Ring (geometry)","snippet":"fixture"}]}}""";
    var hits = web::Hits { plain: false, limit: 3, .. };
    assert(web::wiki_results(response, hits) && hits.count == 2);
    assert(find(hits.body, "https://en.wikipedia.org/wiki/Edge_(graph_theory)") >= 0);
    assert(find(hits.body, "https://en.wikipedia.org/wiki/Ring_(geometry)") >= 0);
}

fn test_wiki_reserved_path_delimiters_stay_encoded() {
    let response = """{"query":{"search":[{"title":"A %28B%29/C?D#E","snippet":"fixture"}]}}""";
    var hits = web::Hits { plain: false, limit: 1, .. };
    assert(web::wiki_results(response, hits) && hits.count == 1);
    assert(find(hits.body, "/wiki/A_%2528B%2529%2FC%3FD%23E") >= 0);
}
