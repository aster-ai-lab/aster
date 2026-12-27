import std;
import sync;
import channel;
import crypto;
import aster_core;
import .protocol;

fn isolated_task(server: Server&, cat: const config::Catalog&, owner: i64, model: i64,
        effort: const u8[..16], label: const u8[:], prompt: const u8[:], child: u8[..128]&) -> bool {
    let s: Session& = server.sessions[owner];
    if s.id.len == 0 || model < 0 || model >= cat.models.len || s.source_review || server.unattended ||
       permissions::restricted(s.denies, "task") || permissions::matches(s.denies, "task", true) { return false; }
    let selected = cat.models[model];
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    var run = agent::Run { owner: owner, session: s.id, workspace: s.workspace, client_workspace: s.client_workspace,
        root: s.state, directory: s.directory, model: selected, provider: cat.providers[selected.provider],
        role: "", mode: 1, cancel: token, replies: channel::ByteChannel { id: 0 }, english_ui: server.client.english_ui,
        effort: effort, denies: s.denies, allows: s.allows, governance: copy(server.governance), .. };
    let task = str("{\"agent\":\"explore\",\"background\":true,\"description\":", value::quoted(label)[..],
        ",\"prompt\":", value::quoted(prompt)[..], "}");
    var digest: u8[>..] = [];
    crypto::sha256_hex(task, digest);
    let mailbox = channel::open_bytes(1);
    defer channel::release(mailbox);
    let event = agent::Event { kind: agent::TASK_START, owner: owner, token: sync::cancel_token_none(), data: task[..],
        metadata: digest[..], mailbox: mailbox, .. };
    var spawn: u8[>..] = [];
    // A user cancelling a foreground turn must not cancel a separate task.
    if !taskhost::start(s.family, -1, run, event, spawn) { return false; }
    child = s.family.children[s.family.children.len-1].uid;
    taskview::observe(server.task_views, s.id, spawn);
    update(s, spawn, "", true, false, true);
    server.running++;
    return true;
}
