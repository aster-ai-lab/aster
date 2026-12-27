//! Native macOS modifier key detection via CoreGraphics.
//!
//! Reads modifier state straight from the OS rather than from the PTY's key events.

use std::sync::LazyLock;
use std::sync::mpsc::{self, SyncSender};
use std::time::Duration;

type FlagRequest = SyncSender<u64>;

// CoreGraphics can block indefinitely without a WindowServer session. Bound
// both the worker count and its queue. A slow probe must never stall input.
static PROBE: LazyLock<Option<SyncSender<FlagRequest>>> = LazyLock::new(|| {
    let (sender, requests) = mpsc::sync_channel::<FlagRequest>(1);
    std::thread::Builder::new()
        .name("aster-modifier-probe".into())
        .spawn(move || {
            for reply in requests {
                let _ = reply.send(flags());
            }
        })
        .ok()?;
    Some(sender)
});

fn read_flags(probe: &SyncSender<FlagRequest>, budget: Duration) -> Option<u64> {
    // A late snapshot belongs only to the event that requested it.
    let (reply, flags) = mpsc::sync_channel(1);
    probe.try_send(reply).ok()?;
    flags.recv_timeout(budget).ok()
}

// CoreGraphics CGEventSourceFlagsState returns the current global modifier flags without requiring any special permissions
#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventSourceFlagsState(stateID: i32) -> u64;
}

const K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE: i32 = 1;

// CGEventFlags bitmask constants from <CoreGraphics/CGEventTypes.h>
const K_CG_EVENT_FLAG_MASK_SHIFT: u64 = 0x0002_0000;
const K_CG_EVENT_FLAG_MASK_CONTROL: u64 = 0x0004_0000;
const K_CG_EVENT_FLAG_MASK_ALTERNATE: u64 = 0x0008_0000; // Option key
const K_CG_EVENT_FLAG_MASK_COMMAND: u64 = 0x0010_0000;

fn flags() -> u64 {
    // SAFETY: CGEventSourceFlagsState is a stable, public CoreGraphics API
    // available since macOS 10.4. Integer in, integer out, no pointers
    // cross the boundary.
    unsafe { CGEventSourceFlagsState(K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE) }
}

/// Returns the currently held modifiers. If the native probe is unavailable
/// within one 120 Hz frame, keep the modifiers delivered by the terminal.
pub fn snapshot() -> super::ModifierState {
    let Some(f) = PROBE
        .as_ref()
        .and_then(|probe| read_flags(probe, Duration::from_millis(8)))
    else {
        return super::ModifierState::default();
    };
    super::ModifierState {
        command: f & K_CG_EVENT_FLAG_MASK_COMMAND != 0,
        option: f & K_CG_EVENT_FLAG_MASK_ALTERNATE != 0,
        shift: f & K_CG_EVENT_FLAG_MASK_SHIFT != 0,
        control: f & K_CG_EVENT_FLAG_MASK_CONTROL != 0,
    }
}

#[cfg(test)]
mod tests;
