// Each active handshake has an independent process or connection and a
// bounded mailbox. Merge in declaration order, not in arrival order.
namespace mcp;
import std;
import sync;
import channel;
import .mcp;
import .turn;

struct Opening {
    slot: i64,
    request: u8[],
    params: u8[],
    load: bool,
    workspace: u8[],
    peers: connector::Declaration[],
    cancel: sync::CancelToken,
}

struct Probe {
    peer: connector::Declaration,
    workspace: u8[],
    token: sync::CancelToken,
    box: channel::ByteChannel,
}

struct Ticket {
    thread: i64,
    box: channel::ByteChannel,
}

thread_fn lookup(probe: Probe) {
    var offers: u8[>..] = [];
    discover_one(probe.workspace, probe.peer, probe.token, offers);
    if offers.len > 0 { channel::try_send(probe.box, offers); }
}

fn gather(tickets: const Ticket[:], out: u8[>..]&) {
    for ticket in tickets {
        let joined = thread_wait(ticket.thread);
        var tools: u8[>..] = [];
        if joined && channel::try_recv(ticket.box, tools) == 1 && tools.len > 0 && out.len + tools.len + 1 <= 262144 {
            if out.len > 0 { out.push(','); }
            out.append(tools[..]);
        }
        channel::close(ticket.box);
        channel::release(ticket.box);
    }
}

thread_fn handshake(opening: Opening) {
    var work: Ticket[>..] = [];
    var out: u8[>..] = [];
    for item in opening.peers {
        if sync::cancel_token_is_canceled(opening.cancel) { break; }
        let box = channel::open_bytes(1, 262144);
        let probe = Probe { peer: copy(item), workspace: opening.workspace[..], token: opening.cancel, box: box };
        work.push(Ticket { thread: thread_spawn_contained(lookup, copy(probe)), box: box });
        if work.len == 8 { gather(work, out); work.clear(); }
    }
    gather(work, out);
    agent::post(agent::Event { kind: agent::MCP_RESULT, owner: opening.slot, key: opening.request[..],
        data: out[..], directory: opening.params[..], turns: if opening.load { 1 } else { 0 }, .. });
}
