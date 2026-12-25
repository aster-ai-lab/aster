import std;
import json;
import text.unicode;
import channel;
import sync;
import aster_core;
import .protocol;

fn suggestion_reply(id: const u8[:], generation: i64, answer: const u8[:]) {
    if generation < 0 { send_result(id, str("{\"suggestions\":", answer, "}")); }
    else { send_result(id, str("{\"generation\":", generation, ",\"suggestion\":", answer, "}")); }
}

thread_fn expire_suggestion(token: sync::CancelToken, done: sync::CancelToken) {
    if !sync::cancel_token_wait_done(done, 5000) { sync::cancel_token_cancel(token); }
}

thread_fn generate_suggestion(slot: i64, run: agent::Run, id: u8[], prompt: u8[], response: u8[], ghost: bool) {
    let done = sync::cancel_token_new();
    let timer = thread_spawn(expire_suggestion, run.cancel, done);
    let result = followup::suggest(run, prompt, response, ghost);
    sync::cancel_token_mark_done(done);
    thread_wait(timer);
    sync::cancel_token_release(done);
    agent::post(agent::Event { kind: agent::SUGGESTION_RESULT, owner: slot, key: id[..],
        data: if sync::cancel_token_is_canceled(run.cancel) { "null" } else { result[..] }, .. });
}

fn start_suggestion(server: Server&, cat: const config::Catalog&, id: const u8[:], index: i64, params: json::Node?, ghost: bool) {
    let session = value::text(params, "sessionId");
    let generation, ok = json::as_i64(json::member(params, "generation"));
    let sequence = if ghost { generation } else { -1 };
    let text = value::text(params, "prompt");
    let answer = value::text(params, "response");
    let _, has_session = json::as_string(json::member(params, "sessionId"));
    if !has_session ||
        (ghost && (!ok || generation < 0 || value::encode(params).len > 16384)) ||
        (!ghost && (!value::fields(params, " sessionId prompt response ") || trim(session).len == 0 ||
          trim(text).len == 0 || trim(answer).len == 0 || unicode::rune_count(text) > 16000 || unicode::rune_count(answer) > 24000)) {
        invalid(id, "invalid follow-up request");
        return;
    }
    if index < 0 || server.unattended {
        if ghost { suggestion_reply(id, sequence, "null"); }
        else { invalid(id, "unknown session id"); }
        return;
    }
    let s: Session& = server.sessions[index];
    if ghost && (s.active || s.last_request.len == 0 || s.last_answer.len == 0) {
        suggestion_reply(id, sequence, "null");
        return;
    }
    let prompt = if ghost { str(s.last_request[..]) } else { str(text) };
    let response = if ghost { str(s.last_answer[..]) } else { str(answer) };
    if ghost { s.last_request.clear(); s.last_answer.clear(); }
    for job, slot in server.suggestions {
        if job.thread != 0 { continue; }
        let token = sync::cancel_token_new();
        let selected = cat.models[s.model];
        var run = agent::Run { owner: -1, session: s.id, workspace: s.workspace, client_workspace: s.client_workspace,
            root: s.state, directory: s.directory, model: selected, provider: cat.providers[selected.provider],
            role: s.role, mode: s.mode, cancel: token, replies: channel::ByteChannel { id: 0 }, .. };
        for level in split("none minimal low medium high xhigh max ultracode", ' ') {
            if config::supports(selected.control, level) { run.effort.append(level); break; }
        }
        let worker = thread_spawn(generate_suggestion, slot, copy(run), id[..], prompt[..], response[..], ghost);
        server.suggestions[slot] = SuggestionSlot { thread: worker, owner: index, epoch: s.epoch, generation: sequence, cancel: token, .. };
        server.searching++;
        return;
    }
    suggestion_reply(id, sequence, "null");
}

fn finish_suggestion(server: Server&, event: const agent::Event&) {
    let job = server.suggestions[event.owner];
    thread_wait(job.thread);
    sync::cancel_token_release(job.cancel);
    server.suggestions[event.owner].thread = 0;
    server.searching--;
    let current: Session& = server.sessions[job.owner];
    let stale = current.id.len == 0 || (job.generation >= 0 && job.epoch != current.epoch);
    suggestion_reply(event.key, job.generation, if stale { "null" } else { event.data[..] });
}

thread_fn generate_title(slot: i64, run: agent::Run, prompt: u8[], ready: sync::CancelToken) {
    let done = sync::cancel_token_new();
    let timer = thread_spawn(expire_suggestion, run.cancel, done);
    var totals = agent::Usage { .. };
    let title = titles::generate(run, prompt, totals);
    sync::cancel_token_mark_done(done);
    thread_wait(timer);
    sync::cancel_token_release(done);
    agent::post(agent::Event { kind: agent::TITLE_RESULT, owner: slot, key: run.session[..],
        data: if sync::cancel_token_is_canceled(run.cancel) { "" } else { title[..] }, usage: totals, .. });
    sync::cancel_token_mark_done(ready);
    sync::cancel_token_release(ready);
}

fn start_title(server: Server&, run: const agent::Run&, prompt: const u8[:], explicit: bool) -> sync::CancelToken {
    let index = run.owner;
    if server.sessions[index].turns > 0 || trim(prompt).len == 0 { return sync::cancel_token_none(); }
    let epoch = server.sessions[index].epoch;
    for item, i in server.suggestions {
        if item.thread != 0 { continue; }
        let cancel = sync::cancel_token_new();
        let ready = sync::cancel_token_new();
        let wait = if explicit { sync::cancel_token_clone(ready) } else { sync::cancel_token_none() };
        var scoped = agent::Run { owner: -1, session: run.session, workspace: run.workspace,
            client_workspace: run.client_workspace, root: run.root, directory: run.directory,
            model: run.model, provider: run.provider, role: run.role, mode: run.mode,
            cancel: cancel, replies: channel::ByteChannel { id: 0 }, .. };
        // Reasoning chat models include hidden reasoning in max_tokens.
        // The visible title still has a hard limit of 128 Unicode scalars.
        if scoped.model.max_output <= 0 || scoped.model.max_output > 512 { scoped.model.max_output = 512; }
        for level in split("none minimal low", ' ') {
            if config::supports(scoped.model.control, level) { scoped.effort.append(level); break; }
        }
        let worker = thread_spawn(generate_title, i, copy(scoped), followup::prefix(prompt, 4000), ready);
        server.suggestions[i] = SuggestionSlot { thread: worker, owner: index, epoch: epoch, is_title: true, explicit: explicit, cancel: cancel, .. };
        server.searching++;
        return wait;
    }
    return sync::cancel_token_none();
}

fn finish_title(server: Server&, event: const agent::Event&, configured: const u8[:]) {
    let job = server.suggestions[event.owner];
    thread_wait(job.thread);
    let stopped = sync::cancel_token_is_canceled(job.cancel);
    sync::cancel_token_release(job.cancel);
    server.suggestions[event.owner].thread = 0;
    server.searching--;
    let s: Session& = server.sessions[job.owner];
    if event.key != s.id[..] { return; }
    background_usage(s, configured, event.usage);
    if stopped || event.data.len == 0 || server.reader_done { return; }
    if job.explicit {
        if s.active && s.epoch == job.epoch {
            if event.data.len <= s.reply_title.cap { s.reply_title.append(event.data[..]); }
        } else { title_update(s, event.data); }
    } else { title_update(s, titles::save(s.directory, s.workspace, s.id, event.data)); }
}
