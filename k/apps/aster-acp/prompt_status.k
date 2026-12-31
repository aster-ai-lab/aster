import std;
import sync;
import json;
import text.unicode;
import aster_core;
import .protocol;

// A pending cancellation has no stop reason. Keep a separate FIFO quota
// so it cannot evict a receipt that the terminal still needs to recover.
fn receipt_index(server: const Server&, index: i64, prompt: const u8[:]) -> i64 {
    for entry, i in server.receipts {
        if entry.owner == index && entry.prompt[..] == prompt { return i; }
    }
    return -1;
}

fn forget_prompt(server: Server&, index: i64, prompt: const u8[:]) -> bool {
    let at = receipt_index(server, index, prompt);
    if at < 0 { return false; }
    let old = server.receipts[at];
    server.receipts[at].owner = -1;
    return old.stop.len == 0;
}

fn completion(sid: const u8[:], entry: const Receipt&) -> u8[>..] {
    let detail = if entry.stop[..] == "error" { value::quoted(entry.detail) } else { str("null") };
    let kind = if entry.kind.len > 0 { value::quoted(entry.kind) } else { str("null") };
    return str("{\"sessionId\":", value::quoted(sid)[..], ",\"promptId\":", value::quoted(entry.prompt)[..],
        ",\"stopReason\":", value::quoted(entry.stop)[..], ",\"agentResult\":", detail[..], ",\"errorKind\":", kind[..], "}");
}

fn remember(server: Server&, index: i64, prompt: const u8[:], stop: const u8[:], detail: const u8[:] = "", kind: const u8[:] = "") {
    if prompt.len == 0 || prompt.len > 4096 || stop.len > 64 { return; }
    if stop.len == 0 && receipt_index(server, index, prompt) >= 0 { return; }
    forget_prompt(server, index, prompt);
    var first = -1;
    var count = 0;
    var free = -1;
    for entry, i in server.receipts {
        if entry.owner < 0 { free = i; }
        if entry.owner == index && (entry.stop.len == 0) == (stop.len == 0) {
            if first < 0 || entry.sequence < server.receipts[first].sequence { first = i; }
            count++;
        }
    }
    let cap = if stop.len == 0 { 32 } else { 33 };
    if count >= cap { free = first; }
    server.receipt_count++;
    var receipt = Receipt { owner: index, sequence: server.receipt_count, .. };
    receipt.prompt.append(prompt);
    receipt.stop.append(stop);
    receipt.detail.append(unicode::truncate_utf8(detail, receipt.detail.cap));
    receipt.kind.append(unicode::truncate_utf8(kind, receipt.kind.cap));
    if free >= 0 { server.receipts[free] = receipt; }
    else { server.receipts.push(receipt); }
    if stop.len > 0 && server.client.terminal_markdown {
        notify_for(server.sessions[index].connection, "_aster/session/prompt_complete", completion(server.sessions[index].id, receipt));
    }
}

fn remember_end(server: Server&, index: i64, event: const agent::Event&, expired: bool, saved: bool) {
    let s: Session& = server.sessions[index];
    if !s.prompt_active || s.prompt_id.len == 0 { return; }
    let prompt = str(s.prompt_id[..]);
    if event.kind == agent::ERROR && event.data == effects::UNAVAILABLE {
        remember(server, index, prompt, "error", "Durable fact store unavailable");
    } else if !saved { remember(server, index, prompt, "error", "Cannot persist result file"); }
    else if expired || (server.unattended && event.kind == agent::ERROR && event.usage.last_status >= 400) {
        remember(server, index, prompt, "end_turn");
    } else if event.kind == agent::ERROR {
        var doc: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let data, err = json::parse(event.key, doc, bytes);
        let detail = value::text(data, "message");
        remember(server, index, prompt, "error", if err.len == 0 && detail.len > 0 { detail } else { event.data }, value::text(data, "kind"));
    } else { remember(server, index, prompt, if event.key == "compacted" { "end_turn" } else { event.key }); }
}

fn status_frame(done: const u8[:], state: const u8[:], active: const u8[:], durable: const u8[:]) -> u8[>..] {
    let running = if active.len > 0 { value::quoted(active) } else { str("null") };
    let recovered = if durable.len > 0 { value::quoted(durable) } else { str("null") };
    return str("{\"completion\":", done, ",\"sessionState\":\"", state, "\",\"activePromptId\":", running[..],
        ",\"durableState\":", recovered[..], "}");
}

thread_fn durable_status(slot: i64, id: u8[], dir: u8[], sid: u8[]) {
    var log = effects::Journal { .. };
    let error = effects::inspect(log, dir, sid);
    let state = if error.len > 0 { "" } else if effects::unresolved(log)[..] != "[]" { "recovery_required" }
        else if transcript::can_resume(log) { "resumable" } else { "idle" };
    let result = status_frame("null", "idle", "", state);
    agent::post(agent::Event { kind: agent::STATUS_RESULT, owner: slot, key: id[..], data: result[..], .. });
}

fn prompt_status(server: Server&, index: i64, id: const u8[:], params: json::Node?) {
    let sid = value::text(params, "sessionId");
    let key = value::text(params, "promptId");
    if !value::fields(params, " sessionId promptId ") || trim(sid).len == 0 || sid.len > 4096 || trim(key).len == 0 || key.len > 4096 {
        invalid(id, "Invalid session or prompt identity");
        return;
    }
    if index < 0 { send_result(id, status_frame("null", "unknown", "", "")); return; }
    let s: Session& = server.sessions[index];
    let at = receipt_index(server, index, key);
    let valid = at >= 0 && server.receipts[at].stop.len > 0;
    let done = if valid { completion(s.id, server.receipts[at]) } else { str("null") };
    if s.active && s.prompt_active {
        let state = if sync::cancel_token_is_canceled(s.cancel) { "cancelling" } else { "running" };
        send_result(id, status_frame(done, state, s.prompt_id, ""));
    } else if valid { send_result(id, status_frame(done, "idle", "", "")); }
    else {
        for thread, slot in server.status_threads {
            if thread != 0 { continue; }
            server.status_threads[slot] = thread_spawn(durable_status, slot, id[..], s.directory[..], s.id[..]);
            server.searching++;
            return;
        }
        send_result(id, status_frame("null", "idle", "", ""));
    }
}
