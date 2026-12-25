import std;
import os;
import aster_core;
import aster_sdk;
import .sdk_fixture;

fn test_session_scope_limits_offers_and_direct_execution() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let owner = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    assert(sdk::restrict_tools(app, owner, "[\"read\",\"ls\"]"));
    let offered = sdk::tool_definitions(app, owner);
    assert(find(offered, "\"name\":\"read\"") >= 0);
    assert(find(offered, "\"name\":\"ls\"") >= 0);
    assert(find(offered, "\"name\":\"write\"") < 0);
    assert(!sdk::restrict_tools(app, owner, "[\"write\"]"));
    assert(!sdk::restrict_tools(app, owner, "[\"read\",\"read\"]"));
    assert(!sdk::restrict_tools(app, owner, "[\"read\\nls\"]"));
    assert(!sdk::restrict_tools(app, owner, "[false]"));
    assert(!sdk::restrict_tools(app, owner, "{}"));
    assert(sdk::tool_definitions(app, owner)[..] == offered[..]);
    var output: u8[>..] = [];
    assert(!sdk::write_file(app, owner, "denied.txt", "never", output));
    assert(stat_kind(config::join_path(dir, "denied.txt"), false) == 0);
    assert(write_file(config::join_path(dir, "sample.txt"), "sample"));
    var data: u8[>..] = [];
    assert(sdk::read_file(app, owner, "sample.txt", data));
    assert(sdk::restrict_tools(app, owner, "[]"));
    assert(sdk::tool_definitions(app, owner)[..] == "[]");
    var denied: u8[>..] = [];
    assert(!sdk::read_file(app, owner, "sample.txt", denied));
    sdk::close(app);
}
