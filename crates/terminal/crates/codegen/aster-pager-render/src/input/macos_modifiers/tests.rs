use std::sync::mpsc;
use std::time::Duration;

use super::{read_flags, snapshot};

#[test]
fn smoke_test_modifier_detection() {
    let s = snapshot();
    let _ = s.command;
    let _ = s.option;
    let _ = s.shift;
    let _ = s.control;
}

#[test]
fn blocked_probe_times_out_and_drops_late_responses() {
    let (probe, requests) = mpsc::sync_channel(1);
    assert_eq!(read_flags(&probe, Duration::ZERO), None);
    assert_eq!(read_flags(&probe, Duration::ZERO), None);
    let late = requests.try_recv().expect("first request");
    assert!(late.send(1).is_err());
    assert!(requests.try_recv().is_err());

    std::thread::scope(|scope| {
        scope.spawn(move || {
            let reply = requests.recv().expect("next request");
            reply.send(2).expect("client is waiting");
        });
        assert_eq!(read_flags(&probe, Duration::from_secs(5)), Some(2));
    });
}
