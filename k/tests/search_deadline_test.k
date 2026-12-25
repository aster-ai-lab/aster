import std;
import aster_core;
import aster_web;

fn test_engine_collection_margin() {
    for n in 0..60001 {
        let duration = web::engine_budget(n);
        assert(duration >= 0 && duration <= n);
        if n > 0 { assert(duration == max(1, n - 100)); }
    }
    assert(web::engine_budget(-1) == 0);
    assert(web::engine_budget(web::tier_budget(5000, true)) == 2400);
}

fn test_expiry_only_changes_late_transport_errors() {
    for code in [-2, -3, -6] {
        assert(web::engine_status(code, 4900, 4900, false) == -4);
        assert(web::engine_status(code, 4901, 4900, true) == code);
        assert(web::engine_status(code, 4899, 4900, false) == code);
    }
    for code in [-8, -7, -5, -4, -1, 200, 403, 429, 503] {
        assert(web::engine_status(code, 5000, 4900, false) == code);
    }
}

fn test_provider_read_deadline() {
    for n in [-1, -2, -3] {
        assert(web::engine_read_failure(n, 4900, 4900, false) == -4);
        assert(web::engine_read_failure(n, 4901, 4900, true) == -3);
        assert(web::engine_read_failure(n, 4899, 4900, false) == (if n == -3 { -4 } else { -3 }));
    }
}
