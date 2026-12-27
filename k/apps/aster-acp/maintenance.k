// Keep file hashing and durable review commits off the stdio dispatcher.
import std;
import json;
import aster_core;
import .protocol;

thread_fn worktree_command(slot: i64, id: u8[], operation: u8[], raw: u8[]) {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let params, err = json::parse(raw, nodes, decoded);
    var result: u8[>..] = [];
    var status = registry::INVALID;
    if err.len == 0 {
        if operation == "db/path" {
            let home = store::product_home();
            let path = registry::path(home, registry::shared(home));
            format(result, "{\"path\":", value::quoted(path)[..], "}");
            status = 0;
        } else if operation == "list" { status = registry::list(params, result); }
        else if operation == "gc" { status = worktree_gc::collect(params, result); }
        else { status = worktree_admin::run(operation, params, result); }
    }
    agent::post(agent::Event { kind: agent::WORKTREE_RESULT, owner: slot, key: id[..],
        data: if status == registry::FAILED { "" } else { result[..] }, turns: status, .. });
}

fn worktrees(server: Server&, id: const u8[:], operation: const u8[:], params: json::Node?) {
    if operation == "create_from_worktree_sync" || operation == "resume_session" {
        let label = if operation == "resume_session" { "resume a session in a worktree" } else { "create worktree" };
        failure(id, -32601, "Method not found", str("aster-acp cannot ", label,
            "; create the worktree with system Git, then start Aster with \x60aster --cwd <path>\x60"));
        return;
    }
    if operation != "list" && operation != "gc" && operation != "db/path" && !worktree_admin::handles(operation) {
        failure(id, -32601, "Method not found", str("aster/git/worktree/", operation));
        return;
    }
    let encoded = value::encode(params);
    if server.unattended || id.len > 4096 || encoded.len > 1048576 { invalid(id, "Invalid worktree request"); return; }
    for handle, slot in server.registry_threads {
        if handle != 0 { continue; }
        server.registry_threads[slot] = thread_spawn(worktree_command, slot, id[..], operation[..], encoded[..]);
        server.searching++;
        return;
    }
    failure(id, -32603, "Internal error", "Worktree registry busy");
}

fn finish_worktree(server: Server&, event: const agent::Event&) {
    thread_wait(server.registry_threads[event.owner]);
    server.registry_threads[event.owner] = 0;
    server.searching--;
    if event.turns == registry::INVALID { invalid(event.key, if event.data.len > 0 { event.data[..] } else { "Invalid worktree parameters" }); }
    else if event.turns != 0 { failure(event.key, -32603, "Internal error", "Worktree registry unavailable"); }
    else { send_result(event.key, str("{\"result\":", event.data[..], ",\"error\":null}")); }
}

struct Maintenance {
    owner: i64,
    id: u8[],
    method: u8[],
    frame: u8[],
    sid: u8[],
    workspace: u8[],
    directory: u8[],
    configured: u8[],
    policy: i64,
}

thread_fn update_session(job: Maintenance) {
    var table: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let params, issue = json::parse(job.frame, table, strings);
    var answer: u8[>..] = [];
    let ok = issue.len == 0 && review::update(job.directory, job.sid, job.workspace, job.configured, job.policy, job.method, params, answer);
    agent::post(agent::Event { kind: agent::HOST_RESULT, owner: job.owner, key: job.id[..], data: if ok { answer[..] } else { "" }, .. });
}

fn maintenance(server: Server&, cat: const config::Catalog&, index: i64, id: const u8[:], method: const u8[:], params: json::Node?) {
    if index < 0 { failure(id, -32002, "Resource not found"); return; }
    let s: Session& = server.sessions[index];
    let frame = value::encode(params);
    if s.maintenance != 0 || s.active || server.unattended || frame.len > 2097152 || id.len > 4096 {
        invalid(id, "Session busy or invalid host request");
        return;
    }
    let job = Maintenance { owner: index, id: id, method: method, frame: frame[..], sid: s.id[..], workspace: s.workspace[..],
        directory: s.directory[..], configured: cat.sessions_dir[..], policy: s.engineering };
    s.maintenance = thread_spawn(update_session, copy(job));
    server.running++;
}
