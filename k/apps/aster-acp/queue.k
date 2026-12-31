import std;
import aster_core;
import .protocol;
import .transport;

// Acknowledgements show arrival order, including a newly registered
// sendNow. Promotion is FIFO within each priority in one session.
fn queue_changed(server: const Server&, index: i64, started: bool, text: const u8[:]) {
    let s = server.sessions[index];
    var body = str("{\"sessionId\":\"", s.id[..], "\"");
    if s.prompt_id.len > 0 { format(body, ",\"runningPromptId\":", value::quoted(s.prompt_id)[..]); }
    if started { format(body, ",\"runningText\":", value::quoted(text)[..], ",\"runningKind\":\"prompt\""); }
    var count = 0;
    for pending in server.queue {
        if pending.owner != index || pending.id_size == 0 { continue; }
        let text_at = pending.start + pending.id_size;
        let id = server.queue_bytes[pending.start..text_at];
        let body_text = server.queue_bytes[text_at..text_at + pending.text_size];
        if count == 0 { body.append(",\"entries\":["); }
        else { body.push(','); }
        format(body, "{\"id\":", value::quoted(id)[..], ",\"version\":0,\"kind\":\"prompt\",\"text\":",
            value::quoted(body_text)[..], ",\"position\":", count, "}");
        count++;
    }
    if count > 0 { body.push(']'); }
    body.push('}');
    notify_for(s.connection, "_aster/queue/changed", body[..]);
}

fn invalidate_urgent(server: Server&, index: i64) {
    for item, i in server.queue {
        server.queue[i].invalidated = policy::cancel_waiter(item.owner == index, item.urgent, item.invalidated);
    }
}

fn enqueue(server: Server&, index: i64, prompt_id: const u8[:], text: const u8[:], frame: const u8[:], urgent: bool = false) -> bool {
    var count = 0;
    var bytes = 0;
    for entry in server.queue {
        if entry.owner == index { count++; }
        bytes += entry.frame_size;
    }
    if !policy::can_queue(count) || !policy::frame_fits(bytes, frame.len) { return false; }
    // Never cancel an active or queued turn before reserving capacity. An
    // urgent prompt supersedes earlier urgent waiters, never the normal FIFO.
    if urgent { invalidate_urgent(server, index); }
    server.queue.push(Queued { owner: index, start: server.queue_bytes.len, id_size: prompt_id.len,
        connection: wire::incoming, client: server.client,
        text_size: text.len, frame_size: frame.len, urgent: urgent, .. });
    server.queue_bytes.append(prompt_id);
    server.queue_bytes.append(text);
    server.queue_bytes.append(frame);
    if prompt_id.len > 0 { queue_changed(server, index, false, ""); }
    return true;
}

fn take_next(server: Server&, index: i64, line: u8[>..]&, entry: Queued&) -> bool {
    var pos = -1;
    for item, i in server.queue {
        if policy::next_waiter(item.owner == index, pos >= 0, item.urgent, pos >= 0 && server.queue[pos].urgent) {
            pos = i;
            if item.urgent { break; }
        }
    }
    if pos < 0 { return false; }
    entry = remove_at(server.queue, pos);
    let size = entry.id_size + entry.text_size + entry.frame_size;
    let end = entry.start + size;
    line.append(server.queue_bytes[end - entry.frame_size..end]);
    for i in end..server.queue_bytes.len { server.queue_bytes[i - size] = server.queue_bytes[i]; }
    server.queue_bytes.resize(server.queue_bytes.len - size);
    for i in pos..server.queue.len { server.queue[i].start -= size; }
    return true;
}
