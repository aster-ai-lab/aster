// Shared event types for the K Desktop Host single-owner central event loop.
namespace desktopev;

import std;
import channel;

const WS_OPENED = 1;
const WS_RPC = 2;
const WS_CONTROL = 3;
const WS_CLOSED = 4;
const RPC_REPLY = 5;

const ACP_READY = 10;
const ACP_THOUGHT = 11;
const ACP_TEXT = 12;
const ACP_TOOL_ADD = 13;
const ACP_TOOL_UPDATE = 14;
const ACP_COMMANDS = 15;
const ACP_PLAN = 16;
const ACP_PERMISSION = 17;
const ACP_USAGE = 18;
const ACP_TURN_DONE = 19;
const ACP_RAW = 20;
const ACP_ERROR = 21;
const ACP_EXITED = 22;

struct HostEvent {
    kind: i64,
    slot: i64 = -1,
    socket: i64 = 0,
    thread_handle: i64 = 0,
    flag: bool = false,
    code: i64 = 0,
    key: u8[] = "",
    data: u8[] = "",
    extra: u8[] = "",
    mailbox: channel::ByteChannel = channel::ByteChannel { id: 0 },
}

fn post(event: HostEvent) {
    while !qput(event) { sleep_ms(1); }
}
