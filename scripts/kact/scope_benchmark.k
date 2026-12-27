import std;
import time;
import aster_core;

// Keep the previous projection at the last event before scope.close. The two
// fixtures are identical up to that byte boundary, including all message bytes.
fn sample(previous: const effects::Journal&) {
    var incremental = scopetree::Tree { .. };
    assert(scopetree::refresh(previous, incremental));
    assert(scopetree::active_id(incremental) == "s_8");

    var current = effects::Journal { .. };
    var fresh = scopetree::Tree { .. };
    let start = time::monotonic_ns();
    assert(effects::inspect(current, ".", "scope") == "");
    let indexed = time::monotonic_ns();
    assert(scopetree::refresh(current, fresh));
    let full = scopetree::snapshot_json(fresh, 128000);
    let rebuilt = time::monotonic_ns();
    assert(current.seq == previous.seq + 1 && current.seq == current.scope_events.len);
    assert(fresh.next_event == current.seq && fresh.nodes.len == 8 && fresh.stack.len == 0);
    assert(incremental.next_event + 1 == current.scope_events.len);

    let delta = time::monotonic_ns();
    assert(scopetree::refresh(current, incremental));
    let updated = scopetree::snapshot_json(incremental, 128000);
    let projected = time::monotonic_ns();
    assert(incremental.next_event == current.seq && updated[..] == full[..]);
    assert(find(updated[..], "scope-memory-8") >= 0 && find(updated[..], "closed") >= 0);
    print(current.bytes, " ", current.seq, " ", indexed - start, " ", rebuilt - indexed,
        " ", projected - delta, " ", updated.len);
}

fn main() {
    var previous = effects::Journal { .. };
    assert(effects::inspect(previous, ".", "prefix") == "");
    for _ in 0..30 { sample(previous); }
}
