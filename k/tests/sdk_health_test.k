import std;
import os;
import aster_core;
import aster_sdk;
import aster_web.circuit;

fn test_sdk_health_from_config_isolated_between_sessions() {
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("sdk-health-", dir));
    defer os::remove_dir_all(dir);
    let file = config::join_path(dir, "host.acl");
    assert(write_file(file, """
        default_model = "local/offline"
        providers "local" { base_url="http://127.0.0.1:1/v1" api_key="unused" models "offline" {} }
        memory { llm_extraction=false }
        search { health { max_failures=1 suspend_seconds=120 } }
        """));
    var app = sdk::Agent { .. };
    assert(sdk::create(app, dir, file));
    app.sessions_dir.clear();
    app.sessions_dir.append(config::join_path(app.workspace, "snapshots"));
    let first = sdk::session(app);
    let second = sdk::session(app);
    assert(first >= 0 && second >= 0 && first != second);
    assert(sdk::begin_invocation(app, first));
    assert(sdk::begin_invocation(app, second));
    let left = sdk::make_run(app, first, "first");
    let right = sdk::make_run(app, second, "second");
    let ticket = breaker::admit(left.circuit, 0, 0);
    assert(ticket >= 0);
    breaker::settle(left.circuit, 0, ticket, "network", 1, 1);
    let remaining = -1 - breaker::admit(left.circuit, 0, 1);
    assert(remaining >= 120000 && remaining <= 132000);
    assert(breaker::admit(right.circuit, 0, 1) >= 0);
    sdk::release_turn(app.sessions[first]);
    sdk::release_turn(app.sessions[second]);
    app.active -= 2;
    sdk::close(app);
}
