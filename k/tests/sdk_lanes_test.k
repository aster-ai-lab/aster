import std;
import os;
import aster_core;
import aster_sdk;
import .sdk_fixture;

fn test_sdk_external_query_receipt_is_one_shot_and_session_scoped() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let other = sdk::session(app);
    let setting = lanes::Handler { mode: lanes::EXTERNAL, timeout_ms: 1500 };
    assert(sdk::set_lane_handler(app, id, lanes::QUERY, setting));
    assert(!sdk::set_lane_handler(app, id, -1, setting));
    let args = """{"file_path":"absent.txt"}""";
    assert(sdk::governed_tool(app, id, "read", args));
    var delivered = false;
    var external = 0;
    while app.sessions[id].active {
        let event, ok = sdk::stream(app);
        if !ok { continue; }
        if event.kind == agent::EXTERNAL_TASK {
            external++;
            let stats, valid = sdk::queue_stats(app, id);
            assert(valid && stats.lanes[lanes::QUERY].active == 1 && stats.external_pending == 1);
            assert(sdk::pending_external_tasks(app, id)[..] == str("[", event.data, "]")[..]);
            assert(find(event.data, "\"lane\":\"Query\"") >= 0 && find(event.data, args) > 0);
            assert(!sdk::set_lane_handler(app, id, lanes::QUERY, lanes::Handler { .. }));
            assert(!sdk::complete_external_task(app, other, event.key, true, "wrong owner"));
            assert(!sdk::complete_external_task(app, id, "wrong", true, "wrong key"));
            assert(sdk::complete_external_task(app, id, event.key, true, "accepted"));
            assert(!sdk::complete_external_task(app, id, event.key, true, "duplicate"));
        }
        if event.kind == agent::HOST_TOOL_RESULT { delivered = event.key == "completed" && event.data == "accepted"; }
    }
    let idle, ok = sdk::queue_stats(app, id);
    assert(ok && idle.total_active == 0 && idle.external_pending == 0 && idle.total_pending == 0);
    assert(external == 1 && delivered && sdk::pending_external_tasks(app, id)[..] == "[]");
    assert(sdk::close_session(app, id) && !sdk::set_lane_handler(app, id, lanes::QUERY, setting));
    sdk::close(app);
}

fn test_sdk_external_does_not_bypass_confirmation_or_fall_back_on_timeout() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let setting = lanes::Handler { mode: lanes::EXTERNAL, timeout_ms: 100 };
    assert(sdk::set_lane_handler(app, id, lanes::EXECUTE, setting));
    let args = """{"file_path":"held.txt","content":"unsafe"}""";
    for allowed in [false, true] {
        assert(sdk::governed_tool(app, id, "write", args));
        var asks = 0;
        var external = 0;
        var failure = false;
        while app.sessions[id].active {
            let e, ok = sdk::stream(app);
            if !ok { continue; }
            if e.kind == agent::REQUEST {
                asks++;
                assert(sdk::confirm_tool_use(app, id, e.key, allowed));
            }
            if e.kind == agent::EXTERNAL_TASK {
                assert(allowed && asks == 1);
                external++;
                sleep_ms(140);
                assert(!sdk::complete_external_task(app, id, e.key, true, "late"));
                assert(sdk::pending_external_tasks(app, id)[..] == "[]");
            }
            if e.kind == agent::HOST_TOOL_RESULT { failure = e.key != "completed"; }
        }
        assert(failure && asks == 1 && (external == 1) == allowed);
        assert(stat_kind(config::join_path(dir, "held.txt"), false) == 0);
    }
    assert(sdk::set_lane_handler(app, id, lanes::EXECUTE, lanes::Handler { mode: lanes::HYBRID, .. }));
    assert(sdk::tool_with_events(app, id, "write", args));
    var notices = 0;
    while app.sessions[id].active {
        let e, ok = sdk::stream(app);
        if ok && e.kind == agent::HYBRID_TASK {
            notices++;
            assert(!sdk::complete_external_task(app, id, e.key, true, "shadow"));
        }
    }
    assert(notices == 1 && stat_kind(config::join_path(dir, "held.txt"), false) == 1);
    sdk::close(app);
}
