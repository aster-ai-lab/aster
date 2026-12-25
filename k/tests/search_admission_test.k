import std;
import aster_core;
import aster_web;
import os;
import aster_web.circuit;

fn test_circuit_skips_open_engine_before_network() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    let index = web::source_index("wiki");
    let now = clock_ns() / 1000000;
    breaker::settle(scope, index, breaker::admit(scope, index, now), "rate_limited", 1, now);
    var tuning = web::SearchTuning { circuit: scope, .. };
    var log = web::SearchLog { .. };
    var plan: u8[>..] = [];
    var tickets: i64[21] = [-1; 21];
    web::admit_tier("wiki bing", tuning, log, plan, tickets, false, false);
    assert(plan[..] == "bing" && tickets[index] < 0 && tickets[web::source_index("bing")] == 0);
    assert(log.failed == 0 && log.blocked == 1 && find(log.failures[..], "circuit_open") >= 0);
}

fn test_gateway_readiness_precedes_circuit_admission() {
    let scope = breaker::create();
    defer breaker::dispose(scope);
    let index = web::source_index("aster");
    let now = clock_ns() / 1000000;
    breaker::settle(scope, index, breaker::admit(scope, index, now), "provider_quota", 1, now);
    var tuning = web::SearchTuning { circuit: scope, .. };
    var log = web::SearchLog { .. };
    var plan: u8[>..] = [];
    var tickets: i64[21] = [-1; 21];
    web::admit_tier("aster tavily anysearch", tuning, log, plan, tickets, false, false);
    assert(plan[..] == "tavily anysearch" && tickets[index] < 0);
    assert(log.outcomes.len == 0 && log.failed == 0 && log.blocked == 0);
    assert(log.failures[..] == """{"engine":"aster","provider":null,"kind":"provider_not_ready","transient":false,"retry_after_seconds":null}""");
    web::admit_tier("aster", tuning, log, plan, tickets, true, false);
    assert(log.blocked == 1 && find(log.outcomes[..], "circuit_open") >= 0);
    assert(find(log.failures[..], "},{") >= 0);
}
