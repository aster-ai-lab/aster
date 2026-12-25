import aster_core;
import aster_os;
import std;
import os;
import sync;

extern fn duplicate_lease(fd: i32) -> i32 = "dup";
extern fn close_duplicate(fd: i32) -> i32 = "close";

fn test_writer_can_reenter_while_spawn_inherits_a_cloexec_descriptor() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-lease-", dir));
    defer { os::remove_dir_all(dir); }
    let file = config::join_path(dir, "writer.lock");
    assert(store::write_private(file, ""));
    let writer = filelock::acquire(file, true);
    assert(writer != 0);
    // dup shares the open file description in the same way as a child
    // between fork and exec, without relying on scheduling the child.
    let inherited = duplicate_lease((writer - 1) as! i32);
    assert(inherited >= 0);
    defer { close_duplicate(inherited); }
    assert(filelock::acquire(file, true) == 0);
    filelock::release(writer);
    let next = filelock::acquire(file, true);
    assert(next != 0);
    defer filelock::release(next);
    assert(filelock::acquire(file, false) == 0);
}

fn test_prompt_usage_is_local_to_the_inference_that_reported_it() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-usage-", dir));
    defer { os::remove_dir_all(dir); }
    let path = config::join_path(dir, "sample.jsonl");
    assert(store::write_private(path, ""));
    var log = effects::Journal { .. };
    assert(effects::open(log, dir, "sample").len == 0);
    defer { effects::close(log); }
    assert(effects::begin(log, "test"));
    var reply = model::Completion { has_usage: true, input: 127, output: 31, cached: 49, .. };
    reply.text.append("answer");
    var calls: model::Call[>..] = [];
    assert(effects::model_turn(log, reply, calls));
    var first: u8[>..] = [];
    assert(store::read_bounded(path, 8192, first));
    assert(find(first, "\"prompt_tokens\":127,") >= 0);
    log.cycle++;
    reply.has_usage = false;
    assert(effects::model_turn(log, reply, calls));
    log.cycle++;
    reply.has_usage = true;
    reply.input = 0;
    assert(effects::model_turn(log, reply, calls));
    var all: u8[>..] = [];
    assert(store::read_bounded(path, 8192, all));
    assert(all.len > first.len && find(all[first.len..], "\"prompt_tokens\":") < 0);
}

fn test_settlement_is_scoped_to_owned_host_commands() {
    assert(!tools::settled_shell("write", 0));
    assert(!tools::settled_shell("mcp__server__tool", -3));
    assert(!tools::settled_shell("bash", -1));
    assert(tools::settled_shell("bash", 0) && tools::settled_shell("bash", 1));
    assert(tools::settled_shell("bash", process::CANCELLED));
    assert(tools::settled_shell("bash", process::TIMED_OUT));
    assert(!tools::settled_shell("bash", process::OUTPUT_LIMIT));
}

fn test_failed_search_keeps_engine_observations_without_claiming_success() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-engine-", dir));
    defer { os::remove_dir_all(dir); }
    let path = config::join_path(dir, "sample.jsonl");
    assert(store::write_private(path, ""));
    var log = effects::Journal { .. };
    assert(effects::open(log, dir, "sample").len == 0);
    defer { effects::close(log); }
    assert(effects::begin(log, "search"));
    let call = model::Call { id: "search1", name: "web_search", .. };
    let id = """{"turn":1,"cycle":0,"tool_call_id":"search1","batch_index":0}""";
    assert(effects::prepare(log, id, call, "{}", false));
    let delta = """{"completeness":"complete","changes":[]}""";
    let details = """{"status":"failed","engine_failures":[{"http_status":429}]}""";
    assert(!effects::result(log, id, call, false, false, false, "", delta, -1, "", "", "",
        """{"verification_author":"host"}"""));
    assert(effects::result(log, id, call, false, false, false, "Unavailable", delta, -1, "", "", "", details));
    assert(log.tool_runs == 0);
    var content: u8[>..] = [];
    assert(store::read_bounded(path, 65536, content));
    assert(find(content, "engine_failures") >= 0 && find(content, "http_status\\\":429") >= 0);
    assert(find(content, "\"outcome\":\"failed\"") >= 0 && find(content, "verification_author") < 0);
}

fn test_blocked_turn_carries_unverified_identity_across_two_reopens() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-unsettled-", dir));
    defer { os::remove_dir_all(dir); }
    let path = config::join_path(dir, "sample.jsonl");
    assert(store::write_private(path, ""));
    var log = effects::Journal { .. };
    assert(effects::open(log, dir, "sample").len == 0);
    assert(effects::begin(log, "modify"));
    let call = model::Call { id: "call_1", name: "write", .. };
    let id = """{"turn":1,"cycle":0,"tool_call_id":"call_1","batch_index":0}""";
    assert(effects::prepare(log, id, call, "{}", true));
    let delta = """{"completeness":"complete","changes":[{"path":"output","after":{"kind":"file","mode":420,"content_digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}]}""";
    assert(effects::result(log, id, call, true, false, false, "ok", delta));
    assert(!effects::complete(log, "cancelled"));
    effects::close(log);
    var second = effects::Journal { .. };
    assert(effects::open(second, dir, "sample").len == 0 && second.changed);
    let original = effects::current_digest(second);
    assert(original.len == 64 && effects::begin(second, "inspect"));
    assert(!second.changed && second.previous[..] == original[..]);
    effects::close(second);
    var third = effects::Journal { .. };
    assert(effects::open(third, dir, "sample").len == 0);
    defer { effects::close(third); }
    assert(third.previous[..] == original[..] && third.entries.len == 1);
    assert(policy::verdict(third.changed, false, false, true, third.previous.len > 0, false) == 4);
    var raw: u8[>..] = [];
    assert(store::read_bounded(path, 65536, raw));
    assert(find(raw, "\"turn.complete\"") < 0);
}

fn observe_metadata(s: effects::Snapshot&, dir: const u8[:]) {
    s.root.append(dir);
    effects::scan(s, dir, "");
    effects::finish_capture(s, true);
    assert(!s.partial);
    assert(s.items.len == 1 && s.items[0].deferred && s.items[0].versioned);
}

fn test_deferred_change_evidence_survives_matching_size_and_mtime() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-stamp-", dir));
    defer { os::remove_dir_all(dir); }
    let path = config::join_path(dir, "note");
    assert(write_file(path, "one") && utimes(path, 1700000000));
    var first = effects::Snapshot { .. };
    observe_metadata(first, dir);
    var stable = effects::Snapshot { .. };
    observe_metadata(stable, dir);
    var changed = false;
    assert(find(effects::delta(first, stable, changed), "\"changes\":[]") >= 0 && !changed);
    sleep_ms(20);
    assert(write_file(path, "two") && utimes(path, 1700000000));
    var second = effects::Snapshot { .. };
    observe_metadata(second, dir);
    let delta = effects::delta(first, second, changed);
    assert(changed && find(delta, "\"before\":null") >= 0);
    assert(find(delta, "\"content_digest\":\"sha256:3fc4ccfe") >= 0);
    assert(find(delta, "\"complete\"") >= 0);
    assert(write_file_atomic(path, "new") && utimes(path, 1700000000));
    var replaced = effects::Snapshot { .. };
    observe_metadata(replaced, dir);
    assert(replaced.items[0].version[1] != second.items[0].version[1]);
    let stale = effects::delta(first, second, changed);
    assert(find(stale, "\"incomplete\"") >= 0 && find(stale, "content_digest") < 0);
    var signature: u64[6] = [0; 6];
    assert(!filelock::node_stamp(path, 4, 1700000000, signature));
    assert(!filelock::node_stamp(path, 3, 1700000100, signature));
}

fn test_cancelled_observation_is_incomplete() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-interrupted-", dir));
    defer { os::remove_dir_all(dir); }
    let token = sync::cancel_token_new();
    defer { sync::cancel_token_release(token); }
    sync::cancel_token_cancel(token);
    var before = effects::Snapshot { .. };
    effects::capture(before, dir);
    var after = effects::Snapshot { .. };
    effects::capture(after, dir, token);
    var changed = false;
    assert(before.partial == false && after.partial);
    assert(find(effects::delta(before, after, changed), "\"incomplete\"") >= 0 && changed);
}

fn test_host_task_snapshots_have_one_owner_and_one_terminal_result() {
    var views: taskview::State[>..] = [];
    let created = """{"sessionUpdate":"subagent_spawned","subagent_id":"a","subagent_type":"general","description":"read note","startedAt":451}""";
    taskview::observe(views, "first", created);
    taskview::observe(views, "second", created);
    assert(views.len == 2);
    assert(taskview::index(views, "third", "a") == -1);
    taskview::observe(views, "first", """{"sessionUpdate":"subagent_progress","subagent_id":"a","duration_ms":43}""");
    taskview::observe(views, "first", """{"sessionUpdate":"subagent_finished","subagent_id":"a","status":"stopped","duration_ms":104,"error":"user requested stop"}""");
    taskview::observe(views, "first", """{"sessionUpdate":"subagent_finished","subagent_id":"a","status":"completed","duration_ms":105,"output":"wrong"}""");
    let first = taskview::render(views, "first");
    let second = taskview::render(views, "second");
    assert(find(first, "\"completedAt\":555") >= 0 && find(first, "\"durationMs\":104") >= 0);
    assert(find(first, "\"status\":\"stopped\"") >= 0 && find(first, "\"error\":\"user requested stop\"") >= 0);
    assert(find(first, "wrong") < 0 && find(second, "user requested stop") < 0);
    assert(find(second, "\"completedAt\":null") >= 0 && find(second, "\"status\":\"in_progress\"") >= 0);
}
