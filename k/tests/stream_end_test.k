import std;
import aster_core;

fn test_stream_end_budget_obeys_deadlines() {
    for remaining in [-1, 0, 1, 15, 49, 50, 51, 1000] {
        let wait = policy::stream_end_wait(true, false, false, remaining, 4096);
        assert(wait == min(50, max(0, remaining)));
    }
    assert(policy::stream_end_wait(true, false, false, 50, 67108863) == 50);
    assert(policy::stream_end_wait(true, false, false, 50, 67108864) == 0);
}

fn test_stream_end_skips_closed_or_cancelled_connections() {
    assert(policy::stream_end_wait(false, false, false, 50, 32) == 0);
    assert(policy::stream_end_wait(true, true, false, 50, 32) == 0);
    assert(policy::stream_end_wait(true, false, true, 50, 32) == 0);
}
