import aster_core;
import aster_os;
import std;
import os;
import json;
import sync;
import channel;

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

fn test_question_answer_keeps_legacy_tool_cycle_only_for_continuation() {
    var log = effects::Journal { cycle: 2, .. };
    assert(!log.question_compat && !effects::valid_tool_cycle(log, 3));
    assert(effects::decode(log, "{\"seq\":1,\"type\":\"question.answered\",\"key\":\"question:q\",\"cause\":null,\"payload\":{\"text\":\"ok\"}}"));
    assert(log.question_compat && effects::valid_tool_cycle(log, 3));
    assert(effects::decode(log, "{\"seq\":2,\"type\":\"model.turn\",\"key\":\"model:2:2\",\"cause\":null,\"payload\":{\"kind\":\"tool\"}}"));
    assert(log.question_compat && effects::valid_tool_cycle(log, 3));
    assert(effects::decode(log, "{\"seq\":3,\"type\":\"tool.prepared\",\"key\":\"tool-prepared:q\",\"cause\":null,\"payload\":{\"prepared\":{\"schema\":\"aster.code.tool-prepared.v1\",\"tool_name\":\"bash\",\"identity\":{\"turn\":0,\"cycle\":3,\"batch_index\":0,\"tool_call_id\":\"q\"},\"original_args_digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000000\",\"effective_args_digest\":\"sha256:0000000000000000000000000000000000000000000000000000000000000000\",\"recovery\":\"replay_safe\"}}}"));
    assert(!log.question_compat && !effects::valid_tool_cycle(log, 3));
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

fn test_background_exit_and_failure_evidence() {
    assert(jobs::release_proven(0, true));
    assert(jobs::release_proven(17, true));
    assert(jobs::release_proven(process::CANCELLED, true));
    assert(jobs::release_proven(process::TIMED_OUT, true));
    assert(!jobs::release_proven(-1, true));
    assert(!jobs::release_proven(0, false));
    assert(!jobs::release_proven(process::CANCELLED, false));
    assert(jobs::recoverable_observation_failure("Background workspace observation is incomplete (task x, attempts 3)"));
    assert(!jobs::recoverable_observation_failure("Background process release or exit code is unproved (task x)"));
    let common = """{"event":"exited","process_settled":true,"execution_future_released":true,"output_facts_retained":true,"process_settlement_basis":"execution_returned","disposition":"completed","cancelled":false,"timed_out":false,"output_complete":true,"observation_incomplete":false,""";
    for end in [
        """"exit_code":null,"effects":{"completeness":"complete","changes":[]}}""",
        """"exit_code":-1,"effects":{"completeness":"complete","changes":[]}}""",
        """"effects":{"completeness":"complete","changes":[]}}""",
        """"exit_code":0}""",
        """"exit_code":0,"observation_timed_out":true,"effects":{"completeness":"complete","changes":[]}}""",
        """"exit_code":0,"effects":{"completeness":"complete","changes":[],"budget_exceeded":true}}""",
        """"exit_code":0,"effects":{"completeness":"incomplete","changes":[],"budget_exceeded":true}}""",
    ] {
        var log = effects::Journal { verified: true, verified_suite: 1, .. };
        effects::fold(log, "background.output", "bg:task:0", "", str(common, end), 1);
        assert(log.changed && log.incomplete && !log.verified && log.verified_suite == -1);
    }
}

fn test_background_observation_gap_is_caller_visible_and_unverified() {
    let incomplete = jobs::Chunk { settled: true, incomplete: true, attempts: 3, .. };
    assert(jobs::observation_status(incomplete) == "unresolved");
    assert(jobs::observation_reason(incomplete) == "background_observation_incomplete");
    let complete = jobs::Chunk { settled: true, incomplete: false, .. };
    assert(jobs::observation_status(complete) == "complete");
    assert(jobs::observation_reason(complete).len == 0);
    let unsettled = jobs::Chunk { settled: false, incomplete: true, .. };
    assert(jobs::observation_status(unsettled) == "unresolved");
    assert(jobs::observation_reason(unsettled) == "background_process_unsettled");

    var log = effects::Journal { .. };
    let start = """{"event":"started","source_run":"r","task_id":"gap"}""";
    let gap = """{"event":"exited","task_id":"gap","run":"r","source_run":"r","process_settled":true,"execution_future_released":true,"output_facts_retained":true,"process_settlement_basis":"execution_returned","disposition":"completed","cancelled":false,"timed_out":false,"output_complete":true,"observation_incomplete":true,"observation_status":"unresolved","reason_code":"background_observation_incomplete","observation_attempts":3,"exit_code":0,"effects":{"completeness":"incomplete","changes":[]}}""";
    effects::fold(log, "background.output", "bg:gap:start", "", start, 1);
    effects::fold(log, "background.output", "bg:gap:1", "", gap, 1);
    assert(log.changed && !log.verified && !log.incomplete);
    assert(effects::unresolved(log)[..] != "[]");

    var views: taskview::State[>..] = [];
    taskview::observe(views, "session", """{"sessionUpdate":"subagent_spawned","subagent_id":"gap","subagent_type":"local_bash","description":"background gap","startedAt":100}""");
    taskview::observe(views, "session", """{"sessionUpdate":"subagent_finished","subagent_id":"gap","status":"unresolved","disposition":"completed","output":"background_observation_incomplete","reason_code":"background_observation_incomplete","observation_attempts":3}""");
    let rendered = taskview::render(views, "session");
    assert(find(rendered, "\"status\":\"unresolved\"") >= 0);
    assert(find(rendered, "background_observation_incomplete") >= 0);
    assert(find(rendered, "\"disposition\":\"completed\"") >= 0);
    assert(find(rendered, "\"error\":\"background_observation_incomplete\"") >= 0);
}

fn test_late_background_mutation_invalidates_earlier_proof_live_and_on_replay() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-background-", dir));
    defer { os::remove_dir_all(dir); }
    assert(store::write_private(config::join_path(dir, "sample.jsonl"), ""));
    var log = effects::Journal { .. };
    assert(effects::open(log, dir, "sample").len == 0);
    assert(effects::begin(log, "background build"));
    log.verified = true;
    log.verified_suite = 7;
    let record = """{"event":"exited","process_settled":true,"execution_future_released":true,"output_facts_retained":true,"process_settlement_basis":"execution_returned","disposition":"completed","cancelled":false,"timed_out":false,"output_complete":true,"observation_incomplete":false,"exit_code":0,"effects":{"completeness":"complete","changes":[{"path":"late.txt","after":{"kind":"file","mode":420,"content_digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}]}}""";
    assert(effects::append(log, "background.output", "bg:writer:1", "", record));
    assert(log.changed && !log.incomplete && !log.verified && log.verified_suite == -1);
    assert(log.entries.len == 1 && effects::entry_index(log, "late.txt") == 0 && !log.entries[0].checked);
    let digest = effects::current_digest(log);
    effects::close(log);
    var replay = effects::Journal { .. };
    assert(effects::open(replay, dir, "sample").len == 0);
    defer { effects::close(replay); }
    assert(!replay.incomplete && replay.changed && replay.entries.len == 1);
    assert(effects::current_digest(replay)[..] == digest[..]);
}

thread_fn send_incomplete_background_terminal(out: channel::ByteChannel) {
    let bytes = to_bytes([jobs::Chunk { stream: 0, code: 0, settled: true, attempts: 3, incomplete: true,
        text: "{\"completeness\":\"incomplete\",\"changes\":[]}\n", .. }]);
    channel::try_send(out, bytes);
    channel::close(out);
}

fn test_background_finish_reports_recoverable_unresolved_without_losing_facts() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-background-unresolved-", dir));
    defer { os::remove_dir_all(dir); }
    assert(store::write_private(config::join_path(dir, "sample.jsonl"), ""));
    var log = effects::Journal { .. };
    assert(effects::open(log, dir, "sample").len == 0);
    defer { effects::close(log); }
    assert(effects::begin(log, "background unresolved"));
    var job = jobs::Job { timeout: 1000, stop: sync::cancel_token_new(),
        out: channel::open_bytes(4, 4096), extend: channel::open<i64>(1), .. };
    job.uid.append("gap");
    let started = str("{\"event\":\"started\",\"source_run\":", value::quoted(log.run_id)[..],
        ",\"task_id\":\"gap\"}");
    assert(effects::append(log, "background.output", "bg:gap:start", "", started));
    job.thread = thread_spawn(send_incomplete_background_terminal, job.out);
    var active: jobs::Job[>..] = [];
    active.push(job);
    var error: u8[>..] = [];
    var unresolved = false;
    assert(jobs::finish_status(active, log, error, unresolved));
    assert(unresolved && error.len == 0 && log.changed && !log.verified);
    assert(effects::unresolved(log)[..] != "[]");
    let sequence = log.seq;
    unresolved = false;
    assert(jobs::finish_status(active, log, error, unresolved));
    assert(unresolved && log.seq == sequence);
}

thread_fn exit_without_background_terminal(out: channel::ByteChannel) {
    channel::close(out);
}

fn test_background_close_cannot_erase_a_missing_terminal_on_retry() {
    var job = jobs::Job { timeout: 1000, stop: sync::cancel_token_new(),
        out: channel::open_bytes(4, 4096), extend: channel::open<i64>(1), .. };
    job.thread = thread_spawn(exit_without_background_terminal, job.out);
    var jobs_list: jobs::Job[>..] = [];
    jobs_list.push(job);
    var log = effects::Journal { .. };
    for _ in 2 {
        var error: u8[>..] = [];
        assert(!jobs::finish(jobs_list, log, error));
        assert(find(error, "terminal evidence is missing") >= 0 && !jobs_list[0].done && jobs_list[0].joined && log.seq == 0);
    }
}

fn test_background_gap_is_bound_to_one_task_until_operator_reconciliation() {
    var log = effects::Journal { .. };
    let start = """{"event":"started","source_run":"r","task_id":"one"}""";
    let complete = """{"event":"exited","task_id":"two","run":"r","source_run":"r","process_settled":true,"execution_future_released":true,"output_facts_retained":true,"process_settlement_basis":"execution_returned","disposition":"completed","cancelled":false,"timed_out":false,"output_complete":true,"observation_incomplete":false,"exit_code":0,"effects":{"completeness":"complete","changes":[]}}""";
    let gap = """{"event":"exited","task_id":"one","run":"r","source_run":"r","process_settled":true,"execution_future_released":true,"output_facts_retained":true,"process_settlement_basis":"execution_returned","disposition":"completed","cancelled":false,"timed_out":false,"output_complete":true,"observation_incomplete":true,"exit_code":0,"effects":{"completeness":"incomplete","changes":[]}}""";
    effects::fold(log, "background.output", "bg:one:start", "", start, 1);
    let pending = effects::unresolved(log);
    assert(pending[..] != "[]");
    effects::fold(log, "background.output", "bg:two:1", "", complete, 1);
    assert(effects::unresolved(log)[..] == pending[..]);
    effects::fold(log, "background.output", "bg:one:1", "", gap, 1);
    assert(effects::unresolved(log)[..] == pending[..]);
    assert(log.changed && !log.verified && !log.incomplete);
    log.subject.append("subject");
    log.resumable = true;
    let ack = effects::reconciliation(log.subject, pending, "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", 1);
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let payload, err = json::parse(ack, nodes, strings);
    assert(err.len == 0 && effects::acknowledge(log, effects::reconcile_key(ack), payload));
    assert(effects::unresolved(log)[..] == "[]" && !log.resumable && !log.verified);
    var legacy = effects::Journal { .. };
    effects::fold(legacy, "background.output", "bg:one:1", "", gap, 1);
    assert(effects::unresolved(legacy)[..] == pending[..] && !legacy.incomplete && legacy.changed);
    var unbound = effects::Journal { .. };
    effects::fold(unbound, "background.output", "bg:one:1", "",
        """{"event":"exited","source_run":"r","run":"mismatch","task_id":"one","observation_incomplete":true}""", 1);
    assert(unbound.incomplete && effects::unresolved(unbound)[..] == "[]");
}

fn test_background_observation_order_is_independent_of_tail_order() {
    var log = effects::Journal { .. };
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let latest, latest_err = json::parse("""[{"path":"same","after":{"kind":"directory","mode":448}}]""", nodes, text);
    assert(latest_err.len == 0);
    var earlier_nodes: json::Node[>..] = [];
    var earlier_text: u8[>..] = [];
    let earlier, earlier_err = json::parse("""[{"path":"same","after":{"kind":"directory","mode":493}},{"path":"other","after":{"kind":"directory","mode":493}}]""", earlier_nodes, earlier_text);
    assert(earlier_err.len == 0);
    let recent = effects::observed("first-run", 30, 40);
    assert(effects::remember_paths(log, latest, recent) == 1);
    log.entries[0].checked = true;
    // An old observation cannot replace a newer bound mode. Its unrelated
    // change must still be recorded.
    assert(effects::remember_paths(log, earlier, effects::observed("first-run", 10, 20)) == 1);
    assert(log.entries.len == 2 && log.entries[0].mode == 448 && log.entries[0].checked);
    assert(log.entries[1].mode == 493 && !log.entries[1].checked);
    // Conflicting snapshots whose reads overlap have no provable order.
    assert(effects::remember_paths(log, earlier, effects::observed("first-run", 38, 45)) == 2);
    assert(log.entries[0].kind == -1 && !log.entries[0].checked);
    // An unrelated run may use a different monotonic time origin.
    assert(effects::remember_paths(log, latest, effects::observed("next-run", 2, 3)) == 1);
    assert(log.entries[0].kind == 2 && log.entries[0].mode == 448);
}

fn test_unchanged_unreadable_file_does_not_mark_small_workspace_incomplete() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-unreadable-", dir));
    let locked = config::join_path(dir, "locked.dat");
    let work = config::join_path(dir, "work.txt");
    defer {
        chmod(locked, 384);
        os::remove_dir_all(dir);
    }
    assert(write_file(locked, "secret-bytes") && chmod(locked, 0));
    assert(write_file(work, "v1"));
    var before = effects::Snapshot { .. };
    effects::capture(before, dir);
    assert(!before.partial);
    sleep_ms(20);
    assert(write_file(work, "v2-updated"));
    var after = effects::Snapshot { .. };
    effects::capture(after, dir);
    assert(!after.partial);
    var changed = false;
    let delta = effects::delta(before, after, changed);
    assert(changed);
    assert(find(delta[..], "\"completeness\":\"complete\"") >= 0);
    assert(find(delta[..], "\"path\":\"work.txt\"") >= 0);
    assert(find(delta[..], "locked.dat") < 0);
}
