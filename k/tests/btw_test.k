import std;
import aster_core;

fn test_btw_limits_and_pair_truncation() {
    assert(btw::admitted(31, false, false, 0));
    assert(!btw::admitted(32, false, false, 0));
    assert(btw::admitted(32, true, false, 49));
    assert(!btw::admitted(1, true, true, 0));
    var lane = btw::Lane { .. };
    var answer = str("工作 区\n");
    for i in 0..16000 { answer.push('a'); }
    for i in 0..50 {
        btw::record(lane, str("{\"role\":\"user\",\"content\":\"", i, "\"}"), answer);
        assert(lane.turns == i + 1 && lane.history.len <= btw::BUDGET);
    }
    assert(!btw::admitted(1, true, false, lane.turns));
    let next = btw::context(lane.history, answer);
    assert(next.len <= btw::BUDGET && starts_with(next, """{"role":"user","content":"49"}"""));
    assert(btw::context(lane.history, str(answer[..], answer[..]))[..] == str(answer[..], answer[..])[..]);
}
