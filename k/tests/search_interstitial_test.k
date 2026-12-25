import std;
import os;
import sync;
import channel;
import aster_core;
import aster_web;
import aster_web.circuit;

fn test_search_accepted_body_is_scoped_to_search() {
    for code in 100..600 {
        assert(web::read_search_body(code, false) == (code == 200));
        assert(web::read_search_body(code, true) == (code >= 200 && code < 300));
    }
}

thread_fn accepted_page(box: channel::ByteChannel) {
    let html = """<form id="challenge-form" action="/anomaly.js"></form>""";
    var hits = web::Hits { limit: 1, plain: false, .. };
    var blocked = false;
    let valid = web::checked_html("ddg", html, hits, blocked);
    web::send_results(box, if blocked { -8 } else { 202 }, -1, valid, hits, 3, 202);
}

fn test_search_accepted_challenge_worker_receipt() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    var token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var r = web::Ranking { tuning: web::SearchTuning { circuit: scope, .. }, .. };
    let index = web::source_index("ddg");
    let ticket = breaker::admit(scope, index, 0);
    let box = channel::open_bytes(1, 99000);
    let id = thread_spawn(accepted_page, box);
    var active: web::Attempt[>..] = [];
    active.push(web::Attempt { engine: "ddg", ticket: ticket, thread: id, box: box });
    var log = web::SearchLog { .. };
    web::receive_results(active, log, r, token);
    assert(log.failed == 1 && log.empty == 0 && !log.answered && r.rows.len == 0);
    assert(find(log.outcomes, "\"failure_kind\":\"challenge\"") >= 0);
    assert(find(log.outcomes, "\"http_status\":202") >= 0 && find(log.failures, "\"http_status\":202") >= 0);
    assert(breaker::admit(scope, index, clock_ns()/1000000) < 0);
}
