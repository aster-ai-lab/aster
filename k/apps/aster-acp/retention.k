import std;
import sync;
import channel;
import aster_core;
import .protocol;

fn start_memory(server: Server&, cat: const config::Catalog&, event: const agent::Event&) {
    let s: Session& = server.sessions[event.owner];
    if !s.active || server.unattended || !cat.memory.extract || s.source_review || sync::cancel_token_is_canceled(s.cancel) { return; }
    let selected = cat.models[s.model];
    var run = agent::Run { owner: -1, session: s.id, workspace: s.workspace, client_workspace: s.client_workspace, root: s.state,
        directory: s.directory, model: selected, provider: cat.providers[selected.provider], role: "", mode: 1,
        cancel: sync::cancel_token_none(), replies: channel::ByteChannel { id: 0 },
        memory_dir: memory::directory(cat.memory_dir, s.workspace)[..], memory: cat.memory, .. };
    if retention_host::start(server.extraction, server.extraction_serial, server.task_views, run, s.epoch, event) {
        server.searching++;
    }
}

fn finish_memory(server: Server&, event: const agent::Event&, configured: const u8[:]) {
    let index = find_session(server, server.extraction[event.owner].session);
    retention_host::finish(server.extraction, server.task_views, event);
    if index >= 0 { background_usage(server.sessions[index], configured, event.usage); }
    server.searching--;
}
