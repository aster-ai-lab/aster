//! Run with rustc --test and ASTER_APPROVAL_PROBE pointing to the K probe.
//! Check all labelled steps of specs/tla/ApprovalTimeoutCircuit.tla.
use std::collections::{BTreeMap, HashSet, VecDeque};
use std::process::Command;

const EVENTS: [&str; 6] = ["expire", "answer", "cancel", "fresh", "promote", "late"];

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
struct State {
    streak: [u8; 2],
    before: [u8; 2],
    owner: usize,
    event: &'static str,
    sent: bool,
}

fn model_step(old: u8, event: &str) -> (bool, u8) {
    match (old, event) {
        (_, "fresh") => (false, 0),
        (3, _) | (_, "late" | "promote") => (false, old),
        (_, "expire") => (true, old + 1),
        (_, "answer") => (true, 0),
        (_, "cancel") => (true, old),
        _ => panic!("unknown event"),
    }
}

#[test]
fn approval_timeout_circuit_bisimulation() {
    let probe = std::env::var_os("ASTER_APPROVAL_PROBE").expect("path to built K probe");
    let output = Command::new(probe).output().expect("run K probe");
    assert!(output.status.success());
    let text = String::from_utf8(output.stdout).unwrap();
    let mut table = BTreeMap::new();
    for line in text.lines() {
        let mut fields = line.split_ascii_whitespace();
        let prior = fields.next().unwrap().parse::<u8>().unwrap();
        let event = fields.next().unwrap();
        let sent = fields.next().unwrap().parse::<bool>().unwrap();
        let new = fields.next().unwrap().parse::<u8>().unwrap();
        assert!(prior <= 3 && new <= 3 && EVENTS.contains(&event));
        assert!(fields.next().is_none());
        assert!(table.insert((prior, event), (sent, new)).is_none());
    }
    // Both relations are total and deterministic on this alphabet. Pointwise
    // equality of each output and successor proves both simulation directions.
    assert_eq!(table.len(), 4 * EVENTS.len());
    let initial = State {
        streak: [0; 2],
        before: [0; 2],
        owner: 0,
        event: "init",
        sent: false,
    };
    let mut seen = HashSet::from([initial]);
    let mut queue = VecDeque::from([(initial, 1)]);
    let mut edges = 0;
    let mut depth = 0;
    while let Some((state, level)) = queue.pop_front() {
        depth = level;
        for owner in 0..2 {
            let prior = state.streak[owner];
            for event in EVENTS {
                let (sent, value) = table[&(prior, event)];
                assert_eq!(
                    (sent, value),
                    model_step(prior, event),
                    "{state:?} {owner} {event}"
                );
                let mut streak = state.streak;
                streak[owner] = value;
                let successor = State {
                    streak,
                    before: state.streak,
                    owner,
                    event,
                    sent,
                };
                if seen.insert(successor) {
                    queue.push_back((successor, level + 1));
                }
                edges += 1;
            }
        }
    }
    assert_eq!((seen.len(), edges, depth), (193, 2316, 8));
    println!("{} states, {edges} edges, depth {depth}", seen.len());
}
