import std;
import aster_web.circuit;
import aster_core;
import aster_web;

fn test_search_challenge_after_first_card_rejects_stale_results() {
    let card = """<a class="result__a" href="https://example.org/">Stale result</a>""";
    let page = str(card, """<form id="challenge-form"></form>""");
    var hits = web::Hits { limit: 1, plain: false, .. };
    assert(!web::html_results("ddg", page, hits));
    assert(hits.count == 0 && hits.body.len == 0);
}

fn test_search_challenge_overrides_empty_text() {
    let html = """<title>Captcha - Brave Search</title><div>No results found</div>""";
    var hits = web::Hits { limit: 1, plain: false, .. };
    assert(!web::html_results("brave", html, hits));
}

fn test_search_challenge_status_opens_circuit() {
    let kind = web::failure_kind(-8);
    assert(kind == "challenge" && web::transitory(kind));
    var log = web::SearchLog { .. };
    web::outcome(log, "brave", -8, false, 0, 1);
    assert(!log.answered && log.failed == 1 && find(log.outcomes, "challenge") >= 0);
    var entry = breaker::Entry { .. };
    breaker::finish(entry, breaker::acquire(entry, 0), kind, 1, 1, 0);
    assert(breaker::acquire(entry, 2) < 0);
}

fn test_search_challenge_ignores_comments_and_script_text() {
    let page = """<!-- <form id="challenge-form"> --><script>let a = '<form id="challenge-form">';</script><a class="result__a" href="https://example.org/">Challenge text</a>""";
    var hits = web::Hits { limit: 1, plain: false, .. };
    assert(web::html_results("ddg", page, hits) && hits.count == 1);
}
