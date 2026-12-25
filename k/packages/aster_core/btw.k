namespace btw;
import std;
import sync;
import .turn;
import .transport;
import .value;

const LIMIT = 32;
const TURNS = 50;
const BUDGET = 32768;

struct Lane {
    name: u8[..128] = "",
    turns: i64 = 0,
    history: u8[..32768] = "",
}

fn admitted(count: i64, existing: bool, busy: bool, turns: i64) -> bool {
    return !busy && turns < TURNS && (existing || count < LIMIT);
}

// A newline separates complete JSON pairs. String newlines are escaped on the wire.
fn context(history: const u8[:], user: const u8[:]) -> u8[>..] {
    var start = 0;
    for c, i in history {
        if history.len - start + user.len + 1 <= BUDGET { break; }
        if c == '\n' { start = i + 1; }
    }
    var result: u8[>..] = [];
    for c in history[start..] { result.push(if c == '\n' { ',' } else { c }); }
    result.append(user);
    return result;
}

fn record(lane: Lane&, user: const u8[:], answer: const u8[:]) {
    let pair = str(user, ",{\"role\":\"assistant\",\"content\":", value::quoted(answer)[..], "}\n");
    lane.turns++;
    if pair.len > BUDGET { lane.history.clear(); return; }
    var start = 0;
    for c, i in lane.history {
        if lane.history.len - start + pair.len <= BUDGET { break; }
        if c == '\n' { start = i + 1; }
    }
    if start > 0 {
        let tail = str(lane.history[start..]);
        lane.history.clear();
        lane.history.append(tail[..]);
    }
    lane.history.append(pair[..]);
}

fn answer(run: const agent::Run&, messages: const u8[:]) -> u8[>..] {
    var usage = agent::Usage { .. };
    var reply = model::Completion { .. };
    var detail: u8[>..] = [];
    let purpose = "Answer this independent side question in the user's language. No tools are available. Do not claim to have performed actions.";
    if !model::infer(run, messages, reply, usage, false, run.cancel, detail, false, purpose, false, false) ||
        reply.refused || reply.limited || reply.invalid_name || reply.calls.len != 0 || reply.text.len > BUDGET ||
        sync::cancel_token_is_canceled(run.cancel) { return str(""); }
    return str(trim(reply.text[..]));
}
