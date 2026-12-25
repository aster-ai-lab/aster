import std;
import json;
import sync;
import channel;
import aster_core;
import .protocol;

thread_fn side_question(slot: i64, run: agent::Run, id: u8[], messages: u8[], user: u8[]) {
    let text = btw::answer(run, messages);
    agent::post(agent::Event { kind: agent::BTW_RESULT, owner: slot, key: id[..], data: text[..], metadata: user[..], .. });
}

fn side_request(server: Server&, cat: const config::Catalog&, id: const u8[:], index: i64, params: json::Node?, cancel: bool) {
    let field = json::member(params, "threadId");
    let name = if field { value::text(params, "threadId") } else { "default" };
    if server.unattended || index < 0 || index != server.side_owner || trim(name).len == 0 || name.len > 128 ||
        !value::fields(params, if cancel { " sessionId threadId " } else { " sessionId threadId question content " }) {
        invalid(id, "Invalid side question session or thread"); return;
    }
    var slot: i64 = -1;
    var existing = false;
    var count = 0;
    for job, i in server.side {
        if job.lane.name.len > 0 { count++; }
        if job.lane.name[..] == name { slot = i; existing = true; break; }
        if job.lane.name.len == 0 && job.thread == 0 { slot = i; }
    }
    if cancel {
        if !existing || server.side[slot].thread == 0 { invalid(id, "No pending side question"); return; }
        sync::cancel_token_cancel(server.side[slot].cancel);
        send_result(id, "{}");
        return;
    }
    if slot < 0 && server.side.len < btw::LIMIT {
        slot = server.side.len;
        server.side.push(SideSlot { .. });
    }
    if slot < 0 || !btw::admitted(count, existing, server.side[slot].thread != 0, server.side[slot].lane.turns) {
        invalid(id, "Side thread busy or at capacity"); return;
    }
    let question = value::text(params, "question");
    let blocks = json::member(params, "content");
    var user: u8[>..] = [];
    var text: u8[>..] = [];
    if blocks {
        if !agent::convert_prompt(blocks, text, user) { invalid(id, "Invalid side content"); return; }
    } else {
        if trim(question).len == 0 || question.len > btw::BUDGET { invalid(id, "Invalid question"); return; }
        format(user, "{\"role\":\"user\",\"content\":", value::quoted(question)[..], "}");
    }
    if user.len > btw::BUDGET { invalid(id, "Side input exceeds context budget"); return; }
    let s: Session& = server.sessions[index];
    let selected = cat.models[s.model];
    let token = sync::cancel_token_new();
    let run = agent::Run { owner: -1,
        session: s.id, workspace: "", client_workspace: "", root: "", directory: "",
        model: selected, provider: cat.providers[selected.provider], role: "", mode: s.mode,
        cancel: token, replies: channel::ByteChannel { id: 0 }, effort: s.effort, .. };
    let job: SideSlot& = server.side[slot];
    if !existing { job.lane.name.append(name); }
    let messages = btw::context(job.lane.history, user);
    job.cancel = token;
    job.thread = thread_spawn(side_question, slot, copy(run), id[..], messages[..], user[..]);
    server.searching++;
}

fn side_result(server: Server&, event: const agent::Event&) {
    let job: SideSlot& = server.side[event.owner];
    thread_wait(job.thread);
    let cancelled = sync::cancel_token_is_canceled(job.cancel) || job.lane.name.len == 0;
    sync::cancel_token_release(job.cancel);
    job.thread = 0;
    server.searching--;
    if cancelled || event.data.len == 0 {
        if job.lane.turns == 0 { job.lane.name.clear(); }
        if cancelled { failure(event.key, -32800, "Side question cancelled"); }
        else { failure(event.key, -32603, "Side question unavailable"); }
        return;
    }
    btw::record(job.lane, event.metadata, event.data);
    send_result(event.key, str("{\"result\":{\"answer\":", value::quoted(event.data)[..], "}}"));
}
