import std;
import aster_core;

fn test_approval_circuit_boundaries() {
    var state = approvals::Circuit { .. };
    for n in 0..3 {
        assert(approvals::can_ask(state) && state.streak == n);
        approvals::expired(state);
    }
    approvals::expired(state);
    approvals::interaction(state, false);
    assert(state.streak == 3 && !approvals::can_ask(state));
    approvals::interaction(state, true);
    assert(state.streak == 0 && approvals::can_ask(state));
    for corrupt in [-1, 4] {
        assert(!approvals::can_ask(approvals::Circuit { streak: corrupt }));
    }
}

// Same states as ApprovalTimeoutCircuit.tla. Each destination encodes the
// preceding pair of counters, the owner and the event for the invariant checks.
fn test_approval_timeout_circuit_bisimulation() {
    var queue: i64[>..] = [];
    queue.push(0);
    var seen: bool[193] = [false; 193];
    seen[0] = true;
    var next: i64[193] = [0; 193];
    var pos = 0;
    var edges = 0;
    while pos < queue.len {
        let pair = next[queue[pos]];
        pos++;
        for i in 0..2 {
            for action, label in ["expire", "answer", "cancel", "fresh", "promote", "late"] {
                var sessions: approvals::Circuit[2] = [
                    approvals::Circuit { streak: pair / 4 },
                    approvals::Circuit { streak: pair % 4 },
                ];
                let old = sessions[i].streak;
                let other = sessions[1 - i].streak;
                let request = label < 3;
                let sent = request && approvals::can_ask(sessions[i]);
                if sent && action == "expire" { approvals::expired(sessions[i]); }
                if sent && action == "answer" { approvals::interaction(sessions[i], true); }
                if !request { approvals::interaction(sessions[i], action == "fresh"); }

                // Independent model relation, including the saturated state.
                let expires = [1, 2, 3, 3];
                let answers = [0, 0, 0, 3];
                let expected = if action == "expire" { expires[old] } else if action == "answer" {
                    answers[old]
                } else if action == "fresh" { 0 } else { old };
                assert(sent == (request && old != 3));
                assert(sessions[i].streak == expected && sessions[1 - i].streak == other);
                let dest = 1 + pair * 12 + i * 6 + label;
                if !seen[dest] {
                    next[dest] = sessions[0].streak * 4 + sessions[1].streak;
                    queue.push(dest);
                    seen[dest] = true;
                }
                edges++;
            }
        }
    }
    assert(queue.len == 193 && edges == 2316);
}
