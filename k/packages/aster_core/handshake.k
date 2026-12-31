// Each active handshake has an independent process or connection and a
// bounded mailbox. Merge in declaration order, not in arrival order.
namespace mcp;
import std;
import json;
import sync;
import channel;
import .mcp;
import .value;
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
    peer: connector::Declaration = connector::Declaration { .. },
}

fn record_probe(item: const connector::Declaration&, status_doc: const u8[:], offers: const u8[:], failure: const u8[:],
                out: u8[>..]&, statuses: u8[>..]&, failures: u8[>..]&, ready: i64&, failed: i64&, disabled: i64&, total: i64&) {
    total++;
    var doc: json::Node[>..] = [];
    var raw: u8[>..] = [];
    let node, err = json::parse(status_doc, doc, raw);
    if err.len != 0 || !value::is_object(node) {
        let why = "MCP discovery worker returned an unreadable status record";
        push_json_item(statuses, server_status(item, "degraded", "probe", "transport_failed", true, why, 0));
        push_json_item(failures, status(item, "probe", "transport_failed", true));
        failed++;
        return;
    }
    let state = value::text(node, "state");
    if state == "ready" {
        if out.len + offers.len + 1 > 262144 {
            let why = "MCP tool catalog exceeds the 256 KiB session catalog budget";
            push_json_item(statuses, server_status(item, "degraded", "tools/list", "catalog_limit", false, why, 0));
            push_json_item(failures, status(item, "tools/list", "catalog_limit", false));
            failed++;
            return;
        }
        push_json_item(statuses, status_doc);
        if offers.len > 0 {
            if out.len > 0 { out.push(','); }
            out.append(offers);
        }
        ready++;
        return;
    }
    push_json_item(statuses, status_doc);
    if state == "disabled" {
        disabled++;
        return;
    }
    failed++;
    if failure.len > 0 { push_json_item(failures, failure); }
}

thread_fn lookup(probe: Probe) {
    var offers: u8[>..] = [];
    var item_status: u8[>..] = [];
    var failure: u8[>..] = [];
    discover_full(probe.workspace, probe.peer, probe.token, offers, item_status, failure);
    let payload = str(item_status[..], "\0", offers[..], "\0", failure[..]);
    channel::try_send(probe.box, payload);
}

fn gather(tickets: const Ticket[:], out: u8[>..]&, statuses: u8[>..]&, failures: u8[>..]&,
          ready: i64&, failed: i64&, disabled: i64&, total: i64&) {
    for ticket in tickets {
        let joined = thread_wait(ticket.thread);
        var payload: u8[>..] = [];
        if joined && channel::try_recv(ticket.box, payload) == 1 {
            let status_doc, rest, ok1 = split_once(payload[..], '\0');
            let offers, failure, ok2 = split_once(rest, '\0');
            if ok1 && ok2 {
                record_probe(ticket.peer, status_doc, offers, failure, out, statuses, failures, ready, failed, disabled, total);
            } else {
                let why = "MCP discovery worker returned a malformed status frame";
                record_probe(ticket.peer, server_status(ticket.peer, "degraded", "probe", "transport_failed", true, why, 0)[..], "", "",
                    out, statuses, failures, ready, failed, disabled, total);
            }
        } else {
            let why = "MCP discovery worker did not return a status result";
            let fallback = server_status(ticket.peer, "degraded", "probe", "transport_failed", true, why, 0);
            record_probe(ticket.peer, fallback[..], "", status(ticket.peer, "probe", "transport_failed", true)[..],
                out, statuses, failures, ready, failed, disabled, total);
        }
        channel::close(ticket.box);
        channel::release(ticket.box);
    }
}

thread_fn handshake(opening: Opening) {
    var work: Ticket[>..] = [];
    var out: u8[>..] = [];
    var statuses = str("[");
    var failures = str("[");
    var ready = 0;
    var failed = 0;
    var disabled = 0;
    var total = 0;
    var cancelled = false;
    for item in opening.peers {
        if sync::cancel_token_is_canceled(opening.cancel) { cancelled = true; }
        if cancelled {
            let why = "MCP discovery was cancelled before probing this server";
            record_probe(item, server_status(item, "degraded", "initialize", "cancelled", false, why, 0)[..], "",
                status(item, "initialize", "cancelled", false)[..], out, statuses, failures, ready, failed, disabled, total);
            continue;
        }
        if !item.enabled {
            record_probe(item, server_status(item, "disabled", "admission", "", false, "MCP server is disabled by configuration", 0)[..],
                "", "", out, statuses, failures, ready, failed, disabled, total);
            continue;
        }
        let box = channel::open_bytes(1, 524288);
        let probe = Probe { peer: copy(item), workspace: opening.workspace[..], token: opening.cancel, box: box };
        let th = thread_spawn_contained(lookup, copy(probe));
        if th == 0 {
            channel::close(box);
            channel::release(box);
            let why = "MCP discovery worker thread could not be started";
            record_probe(item, server_status(item, "degraded", "probe", "spawn_failed", true, why, 0)[..], "",
                status(item, "probe", "spawn_failed", true)[..], out, statuses, failures, ready, failed, disabled, total);
            continue;
        }
        work.push(Ticket { thread: th, box: box, peer: copy(item) });
        if work.len == 8 {
            gather(work, out, statuses, failures, ready, failed, disabled, total);
            work.clear();
        }
    }
    gather(work, out, statuses, failures, ready, failed, disabled, total);
    statuses.push(']');
    failures.push(']');
    let meta = str("{\"statuses\":", statuses[..], ",\"failures\":", failures[..], ",\"ready\":", ready,
        ",\"failed\":", failed, ",\"disabled\":", disabled, ",\"total\":", total, "}");
    agent::post(agent::Event { kind: agent::MCP_RESULT, owner: opening.slot, key: opening.request[..],
        data: out[..], directory: opening.params[..], turns: if opening.load { 1 } else { 0 }, metadata: meta[..], .. });
}
