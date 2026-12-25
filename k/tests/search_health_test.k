import std;
import aster_core;
import aster_web.circuit;

fn test_health_acl_defaults_trust_and_bounds() {
    let body = "search { health { max_failures = 1 suspend_seconds = 120 } }";
    var cat = config::Catalog { .. };
    assert(config::parse(body, cat, false));
    assert(cat.headless.max_failures == 3 && cat.headless.suspend_ms == 60000);
    assert(config::parse(body, cat, true));
    assert(cat.headless.max_failures == 1 && cat.headless.suspend_ms == 120000);
    var limits = config::Catalog { .. };
    assert(config::parse("search { health { maxFailures = 0 suspendSeconds = 9000000000 } }", limits, true));
    assert(limits.headless.max_failures == 1 && limits.headless.suspend_ms == 86400000);
    for arg in ["max_failures = -1", "max_failures = 4294967296", "suspend_seconds = 1.2", "max_failures = \"3\"", "suspend_seconds = -1"] {
        var invalid = config::Catalog { .. };
        assert(!config::parse(str("search { health { ", arg, " } }"), invalid, true));
    }
}

fn test_health_scoped_threshold_and_retry_precedence() {
    let scope = breaker::create(2, 120000);
    defer breaker::dispose(scope);
    assert(scope.id != 0);
    for kind, i in ["empty", "network"] {
        breaker::settle(scope, i, breaker::admit(scope, i, 0), kind, 1, 1);
        let next = breaker::admit(scope, i, 2);
        assert(next >= 0);
        breaker::settle(scope, i, next, kind, 1, 3);
        let wait = -1 - breaker::admit(scope, i, 3);
        assert(wait >= 120000 && wait <= 132000);
    }
    breaker::settle(scope, 2, breaker::admit(scope, 2, 0), "rate_limited", 1, 1, 5000);
    let delay = -1 - breaker::admit(scope, 2, 1);
    assert(delay >= 5000 && delay <= 5500);
    breaker::settle(scope, 3, breaker::admit(scope, 3, 0), "permission_denied", 1, 1);
    assert(breaker::admit(scope, 3, 1) <= -900001);
}

fn test_health_expired_probe_and_backoff() {
    var e = breaker::Entry { .. };
    breaker::finish(e, breaker::acquire(e, 0), "network", 1, 0, 0, -1, 1, 0);
    let probe = breaker::acquire(e, 0);
    assert(probe >= 0 && breaker::acquire(e, 0) < 0);
    breaker::finish(e, probe, "network", 1, 5, 0, -1, 1, 120000);
    assert(e.until == 240005 && e.ejections == 2);
}
