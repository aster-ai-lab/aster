// Exercise actual K circuit transitions for the independent Rust checker.
import std;
import aster_core;

fn main() {
    for streak in 0..4 {
        for event in ["expire", "answer", "cancel", "fresh", "promote", "late"] {
            var state = approvals::Circuit { streak: streak };
            let sent = (event == "expire" || event == "answer" || event == "cancel") && approvals::can_ask(state);
            if event == "expire" && sent { approvals::expired(state); }
            if event == "answer" && sent { approvals::interaction(state, true); }
            if event == "fresh" || event == "promote" { approvals::interaction(state, event == "fresh"); }
            print(streak, " ", event, " ", sent, " ", state.streak);
        }
    }
}
