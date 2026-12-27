namespace tui;
import std;
import json;
import aster_json;
import aster_acp_client.policy;

struct Confirmation {
    received: i64 = 0,
    seconds: i64 = -1,
    displayed: i64 = -1,
    call: u8[>..] = [],
}

fn begin_confirmation(params: json::Node?, form: bool, now: i64) -> Confirmation {
    let id = if form { value::text(params, "formId") } else { value::text(json::member(params, "toolCall"), "toolCallId") };
    let timing = json::member(json::member(params, "_meta"), "aster/confirmationTimeout");
    let seconds = if value::flag(timing, "neverExpires") { 0 } else { value::number(timing, "timeoutSecs", -1) };
    return Confirmation { received: now, seconds: seconds, displayed: seconds, call: str(id) };
}

fn confirmation_tick(timer: Confirmation&, now: i64) -> bool {
    if timer.seconds <= 0 || timer.displayed == 0 { return false; }
    let remaining = tuipolicy::confirmation_remaining(timer.seconds, (now - timer.received) / 1000000000);
    if remaining == timer.displayed { return false; }
    timer.displayed = remaining;
    return true;
}

fn confirmation_badge(timer: const Confirmation&) -> u8[>..] {
    let remaining = timer.displayed;
    if timer.seconds < 0 { return []; }
    if timer.seconds == 0 { return str("[no timeout]"); }
    if remaining == 0 { return str("[timed out]"); }
    if remaining >= 3600 {
        let minutes = remaining % 3600 / 60;
        if minutes == 0 { return str("[", remaining / 3600, "h left]"); }
        return str("[", remaining / 3600, "h ", minutes, "m left]");
    }
    if remaining >= 60 {
        let seconds = remaining % 60;
        if seconds == 0 { return str("[", remaining / 60, "m left]"); }
        return str("[", remaining / 60, "m ", if seconds < 10 { "0" } else { "" }, seconds, "s left]");
    }
    return str("[", remaining, "s left]");
}
