import std;
import os;
import json;
import aster_core;
import aster_sdk;
import .sdk_fixture;

fn valid_reader_request(app: const sdk::Agent&, id: i64, direct: bool) -> bool {
    let form = """{"tasks":[{"agent":"parcel-reader","description":"test","prompt":"read the parcel"}]}""";
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let task, err = json::parse(form, nodes, bytes);
    var batch = agent::Batch { .. };
    let profiles = sdk::worker_agents(app, id);
    return err.len == 0 && agent::valid_batch(task, json::member(task, "tasks"), batch, profiles, direct);
}

fn test_sdk_worker_visibility_scope_and_replacement() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let other = sdk::session(app);
    assert(!valid_reader_request(app, id, true));
    var spec = workers::Spec { name: "parcel-reader", description: "Read one parcel", hidden: true, .. };
    assert(sdk::register_worker_agent(app, id, spec));
    assert(valid_reader_request(app, id, true) && !valid_reader_request(app, id, false));
    assert(find(sdk::tool_definitions(app, id)[..], "parcel-reader") < 0);
    assert(!valid_reader_request(app, other, true));
    spec.hidden = false;
    spec.max_steps = 2;
    spec.permissions.append("read");
    assert(sdk::register_worker_agent(app, id, spec));
    let profiles = sdk::worker_agents(app, id);
    assert(profiles.len == 1 && workers::limit(profiles[0]) == 2);
    assert(agent::child_tools(true, profiles[0].permissions, "") == 1);
    assert(agent::child_tools(true, profiles[0].permissions, "read") == 0);
    assert(valid_reader_request(app, id, false));
    assert(sdk::offered(app, id, "task"));
    assert(find(sdk::tool_definitions(app, id)[..], "\"verification\",\"parcel-reader\"") >= 0);
    spec.model.append("wrong/model");
    assert(!sdk::register_worker_agent(app, id, spec));
    spec.model.clear();
    spec.max_steps = -1;
    assert(!sdk::register_worker_agent(app, id, spec));
    assert(!sdk::register_worker_agent(app, id, workers::Spec { name: "explore", description: "reserved", .. }));
    assert(!sdk::register_worker_agent(app, id, workers::Spec { name: "bad\"name", description: "quotes", .. }));
    assert(sdk::unregister_worker_agent(app, id, "parcel-reader"));
    assert(!valid_reader_request(app, id, true));
    assert(find(sdk::tool_definitions(app, id)[..], "parcel-reader") < 0);
    sdk::close(app);
}

fn test_sdk_worker_file_grants_intersect_session_and_role() {
    let exact = "write(data/out.txt)\nedit(data/out.txt)\npatch(data/out.txt)";
    for mode in 5 {
        for enabled in [false, true] {
            for foreground in [false, true] {
                let granted = policy::worker_files(enabled, foreground, mode);
                assert(granted == (enabled && foreground && (mode == 2 || mode == 3)));
                let mask = agent::child_tools(true, exact, "edit", granted);
                assert(mask == (if granted { 40 } else { 0 }));
                let tools = tools::schemas(false, true, mode, "", tools::HostFeatures { child_mask: mask, .. });
                assert((find(tools[..], "\"name\":\"write\"") >= 0) == granted);
                assert((find(tools[..], "\"name\":\"patch\"") >= 0) == granted);
                assert(find(tools[..], "\"name\":\"edit\"") < 0 && find(tools[..], "\"name\":\"bash\"") < 0);
                assert(!agent::worker_offered(mask, "task") && !agent::worker_offered(mask, "bash"));
            }
        }
    }
    let multi = """{"patches":[{"file_path":"data/out.txt"},{"file_path":"data/other.txt"}]}""";
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let args, err = json::parse(multi, nodes, text);
    assert(err.len == 0);
    assert(agent::worker_permitted("patch(data/*)", "patch", "/ws", args));
    assert(!agent::worker_permitted(exact, "patch", "/ws", args));
    assert(!agent::worker_permitted("patch(other/*)", "patch", "/ws", args));
}
