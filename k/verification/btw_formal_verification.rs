//! Exhaust the two-lane projection against compiled K admission and pair recording.
//! Worker completion, cancellation and log effects are checked separately over ACP.
use std::collections::{HashMap, HashSet, VecDeque};
use std::process::Command;

#[derive(Clone, Copy, Debug, Default, Hash, Eq, PartialEq)]
struct Lane {
    turns: usize,
    pending: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Action {
    Ask,
    Answer,
    Cancel,
    Fail,
    RejectTool,
    Compact,
    Reset,
}

#[test]
fn side_threads() {
    let output = Command::new(std::env::var_os("ASTER_BTW_PROBE").unwrap())
        .output()
        .unwrap();
    assert!(output.status.success());
    let mut table = HashMap::new();
    for line in std::str::from_utf8(&output.stdout).unwrap().lines() {
        let fields: Vec<_> = line.split_whitespace().collect();
        let [n, active, count, allowed, after] = fields.as_slice() else {
            panic!("{line}")
        };
        let n = n.parse::<usize>().unwrap();
        let lane = Lane {
            turns: count.parse().unwrap(),
            pending: active.parse().unwrap(),
        };
        let pair = (
            allowed.parse::<bool>().unwrap(),
            after.parse::<usize>().unwrap(),
        );
        let may_start = !lane.pending && lane.turns < 50 && (n < 32 || lane.turns > 0);
        assert_eq!(pair, (may_start, lane.turns + usize::from(may_start)));
        assert!(table.insert((n, lane), pair).is_none());
    }
    assert_eq!(table.len(), 510);
    let init = [Lane::default(); 2];
    let mut queue = VecDeque::from([(init, 1)]);
    let mut seen = HashSet::from([init]);
    let mut edges = 0;
    let mut depth = 0;
    while let Some((state, level)) = queue.pop_front() {
        depth = depth.max(level);
        let n = state.iter().filter(|s| s.pending || s.turns > 0).count();
        for (i, lane) in state.iter().copied().enumerate() {
            let (can_ask, _) = table[&(n, lane)];
            for action in [
                Action::Ask,
                Action::Answer,
                Action::Cancel,
                Action::Fail,
                Action::RejectTool,
                Action::Compact,
                Action::Reset,
            ] {
                let mut model = state;
                let mut actual = state;
                match action {
                    Action::Ask => {
                        model[i].pending |= lane.turns < 50;
                        actual[i].pending |= can_ask;
                    }
                    Action::Answer if lane.pending => {
                        model[i] = Lane {
                            turns: lane.turns + 1,
                            pending: false,
                        };
                        let ready = Lane {
                            pending: false,
                            ..lane
                        };
                        let (admitted, next) = table[&(n, ready)];
                        assert!(admitted);
                        actual[i] = Lane {
                            turns: next,
                            ..ready
                        };
                    }
                    Action::Cancel | Action::Fail | Action::RejectTool => {
                        model[i].pending = false;
                        actual[i].pending = false;
                    }
                    Action::Reset => {
                        model = init;
                        actual = init;
                    }
                    _ => {}
                }
                assert_eq!(actual, model, "{state:?} {action:?}");
                edges += 1;
                if seen.insert(actual) {
                    queue.push_back((actual, level + 1));
                }
            }
        }
    }
    assert_eq!(seen.len(), 101 * 101);
    println!("{} states, {edges} edges, depth {depth}", seen.len());
}
