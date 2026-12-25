import std;
import channel;
import os;
import sync;
import aster_core;
import aster_web;
import aster_web.retry;
import aster_web.circuit;

fn test_retry_delay_header() {
    assert(web::retry_delay("HTTP/1.1 429\r\nrETRY-after: 17\r\nSet-Cookie: hidden\r\n\r\n", 0) == 17000);
    assert(web::retry_delay("Retry-After: 0", 0) == 0);
    assert(web::retry_delay("Retry-After: 18446744073709551615", 0) == 86400000);
    assert(web::retry_delay("Retry-After: 18446744073709551616", 0) == -1);
    assert(web::retry_delay("Retry-After: 12x", 0) == -1);
    assert(web::retry_delay("X-Retry-After: 30", 0) == -1);
}

fn test_retry_date_header() {
    let before = 784111760100;
    assert(web::retry_delay("Retry-After: Sun, 06 Nov 1994 08:49:37 GMT", before) == 17000);
    assert(web::retry_delay("Retry-After: Sunday, 06-Nov-94 08:49:37 GMT", before) == 17000);
    assert(web::retry_delay("Retry-After: Sun Nov  6 08:49:37 1994", before) == 17000);
    assert(web::retry_delay("Retry-After: Sun, 06 Nov 1994 08:49:37 GMT", 784111778000) == 0);
    assert(web::retry_delay("Retry-After: Mon, 06 Nov 1994 08:49:37 GMT", before) == -1);
    assert(web::retry_delay("Retry-After: Sun, 31 Nov 1994 08:49:37 GMT", before) == -1);
}

fn test_retry_scope_and_public_outcome() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    let index = web::source_index("wiki");
    breaker::settle(scope, index, breaker::admit(scope, index, 0), "rate_limited", 1, 0, 17000);
    assert(breaker::admit(scope, index, 16999) < 0);
    assert(breaker::admit(scope, index, 18701) == 1);
    var log = web::SearchLog { .. };
    web::outcome(log, "wiki", 429, false, 0, 1, 0);
    assert(find(log.failures[..], "\"retry_after_seconds\":0") >= 0);
    assert(find(log.outcomes[..], "\"retry_after_seconds\":0") >= 0);
}

thread_fn limited_engine(box: channel::ByteChannel) {
    let delay = web::retry_delay("HTTP/1.1 429 Limited\r\nRetry-After: 17\r\nSet-Cookie: private-token\r\n\r\n", 0);
    let hits = web::Hits { limit: 10, plain: false, .. };
    web::send_results(box, 429, delay, false, hits, 20);
}

fn test_retry_worker_delivery() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    var token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var ranking = web::Ranking { tuning: web::SearchTuning { circuit: scope, .. }, .. };
    let index = web::source_index("wiki");
    let ticket = breaker::admit(scope, index, 0);
    let box = channel::open_bytes(1, 99000);
    let id = thread_spawn(limited_engine, box);
    var active: web::Attempt[>..] = [];
    active.push(web::Attempt { engine: "wiki", ticket: ticket, thread: id, box: box });
    var log = web::SearchLog { .. };
    web::receive_results(active, log, ranking, token);
    assert(active.len == 0 && log.failed == 1);
    assert(find(log.failures[..], "\"retry_after_seconds\":17") >= 0);
    assert(find(log.outcomes[..], "\"retry_after_seconds\":17") >= 0);
    assert(find(log.outcomes[..], "private-token") < 0 && find(log.failures[..], "private-token") < 0);
    let remaining = -1 - breaker::admit(scope, index, clock_ns() / 1000000);
    assert(remaining > 0 && remaining <= 18700);
}
