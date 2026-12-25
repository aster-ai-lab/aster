import std;
import aster_core;
import aster_web.circuit;

fn test_local_first_only_escalates_after_a_match() {
    let box = breaker::create();
    let other = breaker::create();
    assert(box.id != 0 && other.id != 0);
    defer breaker::dispose(box);
    defer breaker::dispose(other);
    assert(!breaker::claim_search(box, "a", "q"));
    breaker::remember_search(box, "a", "q");
    breaker::remember_search(box, "a", "q");
    assert(!breaker::claim_search(other, "a", "q"));
    assert(!breaker::claim_search(box, "b", "q"));
    assert(!breaker::claim_search(box, "a", "qx"));
    assert(breaker::claim_search(box, "a", "q"));
    assert(!breaker::claim_search(box, "a", "q"));
    for i in 33 { breaker::remember_search(box, "a", str(i)); }
    assert(!breaker::claim_search(box, "a", "0"));
    for i in 1..33 { assert(breaker::claim_search(box, "a", str(i))); }
}

fn test_local_first_distinguishes_empty_hits_from_failures() {
    for raw in ["", "no-match", "not-ready", """{"phase":"published","hits":[]}""",
                """{"phase":"not-ready","hits":[]}"""] {
        assert(host_search::local_outcome(raw, true) == 0);
    }
    assert(host_search::local_outcome("denied", false) == 0);
    assert(host_search::local_outcome("Workspace changed", false) == -1);
    assert(host_search::local_outcome("""{"phase":"published","hits":[{"passage":"x"}]}""", true) == 1);
    assert(host_search::local_outcome("a passage", true) == 1);
}
