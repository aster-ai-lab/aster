namespace packages;
import std;
import json;
import channel;
import sync;
import .identity;
import .knowledge;

const CONTEXT_QUERY = 1;
const RUNTIME_TASK = 2;

struct Invocation {
    kind: i64 = 0,
    session: u8[] = "",
    tool: u8[] = "",
    payload: u8[] = "",
    deadline_ms: i64 = 0,
    reply: channel::ByteChannel = channel::ByteChannel { id: 0 },
}

struct Endpoint {
    inbox: channel::Channel<Invocation> = channel::Channel<Invocation> { id: 0 },
    name: u8[..256] = "",
    timeout_ms: i64 = 30000,
}

struct Context {
    provider: Endpoint = Endpoint { .. },
    binding: u8[..8192] = "",
}

fn connected(port: const Endpoint&) -> bool {
    return port.inbox.id != 0 && !channel::is_closed(port.inbox) && plain(port.name, 256) &&
        port.timeout_ms > 0 && port.timeout_ms <= 3600000;
}

fn open_inbox(capacity: i64 = 8) -> channel::Channel<Invocation> {
    return channel::open<Invocation>(capacity, 67108864);
}

fn receive(inbox: channel::Channel<Invocation>) -> Invocation, i64 {
    let message = channel::try_recv_any(inbox);
    match message {
        Value v => { return copy(v.item), 1; },
        Empty => { return Invocation { .. }, 0; },
        Closed => { return Invocation { .. }, -1; },
    }
}

fn reply(request: const Invocation&, response: const u8[:]) -> bool {
    return request.reply.id != 0 && time_ns() / 1000000 < request.deadline_ms &&
        channel::try_send(request.reply, response) == 1;
}

fn invoke(port: const Endpoint&, kind: i64, session: const u8[:], tool: const u8[:],
          payload: const u8[:], timeout: i64, cancel: sync::CancelToken, out: u8[>..]&) -> bool {
    if !connected(port) || payload.len == 0 || sync::cancel_token_is_canceled(cancel) || timeout <= 0 { return false; }
    let limit = min(timeout, port.timeout_ms);
    let until = clock_ns() + limit * 1000000;
    let mailbox = channel::open_bytes(1, if kind == CONTEXT_QUERY { 262144 } else { 201588736 });
    if mailbox.id == 0 { return false; }
    defer channel::release(mailbox);
    let message = Invocation { kind: kind, session: session, tool: tool, payload: payload,
        deadline_ms: time_ns() / 1000000 + limit, reply: mailbox };
    if channel::try_send(port.inbox, copy(message)) != 1 { return false; }
    while clock_ns() < until && !sync::cancel_token_is_canceled(cancel) {
        let status = channel::try_recv(mailbox, out);
        if status > 0 { return out.len > 0; }
        if status < 0 || channel::is_closed(port.inbox) { break; }
        sleep_ms(1);
    }
    return false;
}

fn context(port: const Endpoint&, raw: const u8[:], out: Context&) -> bool {
    if !connected(port) || port.name.len > 128 || raw.len == 0 { return false; }
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let node, err = json::parse(raw, nodes, bytes);
    if err.len > 0 { return false; }
    let encoded = binding(node);
    if encoded.len == 0 || encoded.len > out.binding.cap { return false; }
    out = Context { provider: port, .. };
    out.binding.append(encoded);
    return true;
}

fn ready(ctx: const Context&) -> bool {
    if ctx.binding.len == 0 { return ctx.provider.inbox.id == 0; }
    var checked = Context { .. };
    return context(ctx.provider, ctx.binding, checked) && checked.binding[..] == ctx.binding[..];
}

fn query(ctx: const Context&, session: const u8[:], text: const u8[:], token: sync::CancelToken, out: u8[>..]&) -> bool {
    var digest: u8[>..] = [];
    var response: u8[>..] = [];
    let request = context_request(ctx.binding, session, text, digest);
    return invoke(ctx.provider, CONTEXT_QUERY, session, "", request, ctx.provider.timeout_ms, token, response) &&
        render_response(response, ctx.binding, digest, out);
}
