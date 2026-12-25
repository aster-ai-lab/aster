import std;
import aster_web.circuit;

fn test_circuit_probe_generation() {
    var entry = breaker::Entry { .. };
    let old = breaker::acquire(entry, 0);
    for i in 0..3 {
        let ticket = breaker::acquire(entry, 0);
        assert(ticket >= 0);
        breaker::finish(entry, ticket, "timeout", 100, 10, 0);
    }
    assert(entry.until == 60010 && breaker::acquire(entry, 60009) < 0);
    let probe = breaker::acquire(entry, 60010);
    assert(probe > old && breaker::acquire(entry, 60010) < 0);
    breaker::finish(entry, old, "success", 1, 60011, 0);
    assert(breaker::acquire(entry, 60012) < 0);
    breaker::finish(entry, probe, "empty", 3, 60013, 0);
    assert(entry.until == 180013);
    let next = breaker::acquire(entry, entry.until);
    breaker::finish(entry, next, "success", 2, 180015, 0);
    assert(entry.count == 0 && entry.ejections == 0 && breaker::acquire(entry, 180015) >= 0);
}

fn test_circuit_rates_and_rejection() {
    var entry = breaker::Entry { .. };
    for i in 0..10 {
        breaker::finish(entry, breaker::acquire(entry, i), "success", if i < 8 { 5000 } else { 3 }, i, 0);
    }
    assert(entry.until == 60009);
    let probe = breaker::acquire(entry, 60009);
    breaker::finish(entry, probe, "local_rejection", 0, 60009, 0);
    assert(breaker::acquire(entry, 60009) >= 0 && entry.ejections == 1);
    var other = breaker::Entry { .. };
    for i in 0..10 {
        let kind = if i % 2 == 0 { "success" } else { "empty" };
        breaker::finish(other, breaker::acquire(other, i), kind, 1, i, 0);
    }
    assert(other.until == 60009 && other.empty == 1);
}

fn test_circuit_limit_and_eviction() {
    var entry = breaker::Entry { .. };
    for i in 0..30 {
        let kind = if i < 2 { "timeout" } else { "success" };
        breaker::finish(entry, breaker::acquire(entry, i), kind, 1, i, 0);
    }
    assert(entry.count == 20 && entry.failed_calls == 0);
    breaker::finish(entry, breaker::acquire(entry, 30), "permission_denied", 1, 30, 0);
    assert(entry.until == 900030);
    for i in 0..100 {
        let now = entry.until;
        breaker::finish(entry, breaker::acquire(entry, now), "rate_limited", 1, now, 500);
        assert(entry.until - now <= 86400000);
    }
    assert(entry.until - 86400000 >= 0 && entry.ejections == 101);
}

fn test_circuit_session_scope() {
    let a = breaker::create();
    let b = breaker::create();
    defer breaker::dispose(a);
    defer breaker::dispose(b);
    assert(a.id != 0 && b.id != 0);
    let copy_a = a;
    let ticket = breaker::admit(a, 3, 100);
    assert(ticket == 0);
    breaker::settle(a, 3, ticket, "rate_limited", 9, 109);
    assert(breaker::admit(copy_a, 3, 110) < 0);
    assert(breaker::admit(copy_a, 4, 110) == 0 && breaker::admit(b, 3, 110) == 0);
    let probe = breaker::admit(copy_a, 3, 70000);
    assert(probe == 1 && breaker::admit(a, 3, 70000) < 0);
    breaker::settle(copy_a, 3, probe, "success", 10, 70010);
    assert(breaker::admit(a, 3, 70011) == 1);
}
