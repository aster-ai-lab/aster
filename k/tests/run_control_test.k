import std;
import channel;
import os;
import .sdk_fixture;
import aster_core;
import aster_sdk;

fn test_controls_persist_exact_terminal_input_before_completion() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer { os::remove_dir_all(dir); }
    assert(sdk::begin_invocation(app, id));
    var run = sdk::make_run(app, id, "start");
    runctl::begin(app.sessions[id].control, run.session, "terminal", app.sessions[id].epoch);
    run.host_run = app.sessions[id].control.run_id;
    let epoch = app.sessions[id].epoch;
    var log = effects::Journal { .. };
    assert(effects::open(log, run.directory, run.session).len == 0);
    log.run_id.clear();
    log.run_id.append(run.host_run);
    assert(effects::begin(log, "start"));
    var history = str("""{"role":"user","content":"start"},{"role":"assistant","content":"denied"}""");
    let input = "  continue\n取件码 Cedar7  ";
    assert(sdk::steer(app, id, epoch, "request", input));
    assert(agent::seal_controls(run, log, history));
    assert(!sdk::steer(app, id, epoch, "other", "late"));
    assert(!sdk::interrupt(app, id, epoch, "another"));
    assert(sdk::steer(app, id, epoch, "request", input));
    assert(effects::complete(log, "end_turn"));
    effects::close(log);
    let event, ok = sdk::stream(app, 3000);
    assert(ok && event.kind == agent::STEER_RESULT);
    let item, known = sdk::control_receipt(app, id, epoch, "request");
    assert(known && item.state == runctl::APPLIED);
    assert(ends_with(history[..], str(",{\"role\":\"user\",\"content\":", value::quoted(input)[..], "}")));
    var facts: u8[>..] = [];
    assert(read_file(config::join_path(run.directory, str(run.session[..], ".jsonl")), facts));
    let key = effects::steer_key(run.session, run.host_run, "request");
    let pos = find(facts[..], key);
    assert(pos > 0 && find(facts[..], value::quoted(input)) > pos && find(facts[..], "turn.complete") > pos);
    sdk::release_turn(app.sessions[id]);
    app.active--;
    sdk::close(app);
}

fn test_controls_bind_target_deadline_and_retained_identity() {
    var state = runctl::Snapshot { .. };
    var records: runctl::Receipt[>..] = [];
    let box = channel::open_bytes(64, 135169);
    defer channel::release(box);
    defer channel::close(box);
    runctl::begin(state, "sid", "instance", 7);
    runctl::open_turn(state);
    assert(state.turn_id[..] == "turn-1" && state.run_id[..] == "run-instance");
    let stale, _ = runctl::submit(records, state, box, 2, 7, "k", "input", false, "run-instance", 0, 0, 200);
    let expired, _ = runctl::submit(records, state, box, 2, 7, "k", "input", false, "", -1, 199, 200);
    let wrong_run, _ = runctl::submit(records, state, box, 2, 7, "k", "input", false, "other", 1, 0, 200);
    let old_epoch, _ = runctl::submit(records, state, box, 2, 6, "k", "input", false, "", 1, 0, 200);
    assert(!stale && !expired && !wrong_run && !old_epoch && records.len == 0);
    let ok, cancel = runctl::submit(records, state, box, 2, 7, "k", "input", false, "run-instance", 1, 200, 200);
    let duplicate, _ = runctl::submit(records, state, box, 2, 7, "k", "input", false, "run-instance", 1, 200, 201);
    let conflict, _ = runctl::submit(records, state, box, 2, 7, "k", "other", false, "run-instance", 1, 200, 200);
    assert(ok && !cancel && duplicate && !conflict && channel::len(box) == 1);
    assert(state.queued_controls == 1 && records.len == 1 && records[0].sequence == 1);
    runctl::acknowledge(records, state, 3, "k", true);
    assert(state.queued_controls == 1);
    runctl::acknowledge(records, state, 2, "k", true);
    assert(records[0].state == runctl::APPLIED && state.queued_controls == 0);
    let pending, _ = runctl::submit(records, state, box, 2, 7, "late", "input", false, "", 1, 0, 202);
    let stop, fire = runctl::submit(records, state, box, 2, 7, "stop", "", true, "", 1, 0, 203);
    let retry, fired = runctl::submit(records, state, box, 2, 7, "stop", "", true, "", 1, 0, 204);
    assert(pending && stop && fire && retry && !fired && !state.active && state.interrupt_requested);
    let sealed, _ = runctl::submit(records, state, box, 2, 7, "closed", "x", false, "", 1, 0, 205);
    assert(!sealed);
    runctl::finish(records, state, 2, true);
    assert(records.len == 3 && state.queued_controls == 0);
    runctl::acknowledge(records, state, 2, "late", true);
    assert(records[0].state == runctl::APPLIED && records[1].state == runctl::SETTLED && records[2].state == runctl::APPLIED);
    runctl::evict(records, 2, true);
    assert(records.len == 0);
}

fn test_controls_bound_pending_and_terminal_receipts() {
    var state = runctl::Snapshot { .. };
    var receipts: runctl::Receipt[>..] = [];
    let mailbox = channel::open_bytes(64, 135169);
    defer channel::release(mailbox);
    defer channel::close(mailbox);
    runctl::begin(state, "s", "p", 1);
    for i in 64 {
        let key = str("id-", i);
        let accepted, _ = runctl::submit(receipts, state, mailbox, 1, 1, key, "hello", false, "", -1, 0, 120);
        assert(accepted);
    }
    let refused, _ = runctl::submit(receipts, state, mailbox, 1, 1, "full", "input", false, "", -1, 0, 121);
    assert(!refused && state.queued_controls == 64);
    for i in 300 {
        var line: u8[>..] = [];
        assert(channel::try_recv(mailbox, line) == 1);
        let key, _, valid = split_once(line[..], '\n');
        assert(valid);
        runctl::acknowledge(receipts, state, 1, key, true);
        let next = str("id-", i+64);
        let accepted, _ = runctl::submit(receipts, state, mailbox, 1, 1, next, "next", false, "", -1, 0, 122);
        assert(accepted && receipts.len <= 256);
    }
    assert(receipts.len == 256 && state.queued_controls == 64 && state.last_sequence == 364);
    runctl::finish(receipts, state, 1, false);
    assert(state.queued_controls == 0 && !state.active);
    for item in receipts { assert(item.state != runctl::ACCEPTED); }
}
