import aster_core;
import std;
import json;
import sync;
import os;

fn test_bash_timeout_uses_the_owned_process_status() {
    let old = "Command cancelled or timed out";
    let stopped = render::raw("bash", "{}", false, process::CANCELLED, old);
    let timeout = render::raw("bash", "{}", false, process::TIMED_OUT, "command did not finish");
    let other = render::raw("bash", "{}", false, -1, old);
    assert(find(stopped, "\"timed_out\":false") > 0);
    assert(find(timeout, "\"timed_out\":true") > 0);
    assert(find(other, "\"timed_out\":false") > 0);
    assert(policy::command_stop(true, true, true) == process::CANCELLED);
    assert(policy::command_stop(false, true, true) == process::TIMED_OUT);
    assert(policy::command_stop(true, true, false) == -1);
    assert(policy::command_stop(false, false, true) == -1);
}

fn test_explicit_turn_limit_is_not_clamped_by_unattended_default() {
    assert(policy::turn_limit(0, true) == 256);
    assert(policy::turn_limit(0, false) == 64);
    assert(policy::turn_limit(256, true) == 256);
    assert(policy::turn_limit(257, true) == 257);
    assert(policy::turn_limit(1024, false) == 1024);
    assert(policy::turn_limit(-1, true) == 256);
}

fn test_cancelled_and_expired_commands_have_distinct_receipts() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-stop-", dir));
    defer { os::remove_dir_all(dir); }
    var platform: u8[>..] = [];
    host_os(platform);
    let command = if platform[..] == "windows" { "ping.exe -n 4 127.0.0.1" } else { "sleep 3" };
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let raw = str("{\"command\":", value::quoted(command)[..], ",\"timeout\":100}");
    let args, err = json::parse(raw, nodes, strings);
    assert(err.len == 0);
    let cancel = sync::cancel_token_new();
    defer { sync::cancel_token_release(cancel); }
    var run = agent::Run { cancel: cancel, .. };
    run.workspace.append(dir[..]);
    var output: u8[>..] = [];
    var status = -1;
    assert(!tools::shell(run, args, output, status));
    assert(status == process::TIMED_OUT && output[..] == "Command timed out");
    sync::cancel_token_cancel(cancel);
    output.clear();
    assert(!tools::shell(run, args, output, status));
    assert(status == process::CANCELLED && output[..] == "Command cancelled");
}

fn test_saved_request_rollback_preserves_verified_suffix() {
    assert(policy::recovery_cut(80, 120, 24, true) == 24);
    assert(policy::recovery_cut(80, 120, 24, false) == 80);
    assert(policy::recovery_cut(-1, 120, 24, false) == -1);
    assert(policy::recovery_cut(0, 120, 24, true) == 0);
    assert(policy::recovery_cut(120, 120, 120, true) == 120);
    assert(policy::recovery_cut(-2, 120, 24, false) == -2);
    assert(policy::recovery_cut(121, 120, 24, false) == -2);
    assert(policy::recovery_cut(80, 120, 0, true) == -2);
    assert(policy::recovery_cut(80, 120, 121, false) == -2);
}

fn test_truncation_retries_once_and_only_before_side_effects() {
    assert(policy::retry_limited(false, false, false, true, true, false, 200, 1, true, 0, false, false, true));
    assert(policy::retry_limited(false, false, false, true, true, false, 200, 1, false, 1, true, true, false));
    assert(!policy::retry_limited(true, false, false, true, true, false, 200, 1, false, 1, true, true, false));
    assert(!policy::retry_limited(false, false, false, true, true, false, 200, 1, true, 1, true, true, false));
    assert(!policy::retry_limited(false, false, false, true, true, false, 200, 1, false, 2, true, true, false));
    assert(!policy::retry_limited(false, false, true, true, true, false, 200, 1, true, 0, false, false, true));
    assert(!policy::retry_limited(false, false, false, true, true, true, 200, 1, false, 1, true, true, false));
    assert(!policy::retry_limited(false, false, false, true, true, false, 200, 0, false, 1, true, true, false));
}

fn test_only_complete_nonempty_catalogs_can_be_persistent() {
    assert(policy::index_complete(false, 1));
    assert(policy::index_complete(false, 100000));
    assert(!policy::index_complete(false, 0));
    assert(!policy::index_complete(false, 100001));
    assert(!policy::index_complete(true, 1));
}

fn test_late_cancellation_does_not_relabel_a_timed_out_receipt() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-restore-", dir));
    defer { os::remove_dir_all(dir); }
    let file = config::join_path(dir, "sample.jsonl");
    assert(store::write_private(file, ""));
    var log = effects::Journal { .. };
    assert(effects::open(log, dir, "sample").len == 0);
    defer { effects::close(log); }
    assert(effects::begin(log, "task"));
    let turn = """{"kind":"tool","call":{"id":"id1","name":"bash","args":{},"needs_confirmation":false},"tool_effect_protocol":1}""";
    assert(effects::append(log, "model.turn", "model:1:0", "infer:1:0", turn));
    let call = model::Call { id: "id1", name: "bash", .. };
    let id = """{"turn":1,"cycle":0,"tool_call_id":"id1","batch_index":0}""";
    assert(effects::prepare(log, id, call, "{}", true));
    var pending = effects::Journal { .. };
    assert(effects::inspect(pending, dir, "sample").len == 0);
    assert(!transcript::can_resume(pending));
    let delta = """{"completeness":"complete","changes":[]}""";
    assert(effects::result(log, id, call, false, false, true, "timeout", delta, process::TIMED_OUT));
    var saved: u8[>..] = [];
    assert(store::read_bounded(file, 65536, saved));
    assert(find(saved, "\"outcome\":\"failed\"") >= 0);
    effects::close(log);
    var recovered = effects::Journal { .. };
    assert(effects::open(recovered, dir, "sample").len == 0);
    defer { effects::close(recovered); }
    assert(transcript::can_resume(recovered));
    let cut = effects::cut(recovered.state);
    var history = str("""{"role":"user","content":"task"}""");
    var prompt: u8[>..] = [];
    assert(transcript::interrupted(recovered, history, prompt, recovered.bytes));
    assert(prompt[..] == "task" && find(history, "\"role\":\"tool\"") > 0);
    let projected = str(history[..]);
    assert(transcript::interrupted(recovered, history, prompt, recovered.bytes));
    assert(history[..] == projected[..] && effects::cut(recovered.state)[..] == cut[..]);
    var after: u8[>..] = [];
    assert(store::read_bounded(file, 65536, after) && saved[..] == after[..]);
}
