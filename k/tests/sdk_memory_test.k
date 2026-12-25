import std;
import os;
import aster_core;
import aster_sdk;
import .sdk_fixture;

fn test_sdk_memory_keeps_history_out_of_recall_after_resume() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    assert(!sdk::memory(app, id));
    app.memory_dir.append(config::join_path(app.workspace, ".aster/memory"));
    assert(sdk::memory(app, id));
    var stats = sdk::MemoryStats { .. };
    assert(sdk::memory_stats(app, id, stats) && stats.long_term_count == 0);
    assert(!sdk::remember(app, id, "bad", "unrecognized"));
    assert(!sdk::remember(app, id, "bad", "active", "semantic", "[false]"));
    assert(!sdk::remember(app, id, "bad", "active", "semantic", "[]", 2.0));
    assert(sdk::remember(app, id, "cedar code Bright2"));
    assert(sdk::remember(app, id, "cedar code Dark1", "superseded"));
    assert(sdk::remember(app, id, "cedar code Night0", "tombstoned"));
    assert(sdk::memory_stats(app, id, stats));
    assert(stats.long_term_count == 3 && stats.recallable == 1 && stats.generation > 0);
    let sid = app.sessions[id].session;
    assert(sdk::close_session(app, id));
    let resumed = sdk::resume_session(app, sid);
    assert(resumed > id);
    var output: u8[>..] = [];
    assert(!sdk::recall(app, id, "cedar", 5, output));
    assert(sdk::recall(app, resumed, "cedar", 5, output));
    assert(find(output[..], "Bright2") >= 0 && find(output[..], "Dark1") < 0 && find(output[..], "Night0") < 0);
    assert(!sdk::recall(app, resumed, "cedar", 0, output));
    assert(sdk::memory_stats(app, resumed, stats) && stats.long_term_count == 3);
    sdk::close(app);
}

fn test_sdk_output_artifacts_are_session_owned_and_survive_resume() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let sid = app.sessions[id].session;
    let other = sdk::session(app);
    var body: u8[>..] = [];
    for i in 500 { format(body, "a synthetic output row with a serial number ", i, "\n"); }
    let uri = artifacts::uri("bash", body);
    var bag = artifacts::Bag { .. };
    assert(artifacts::add(bag, "bash", uri, body, 4096, false, false));
    var encoded: u8[>..] = [];
    artifacts::array_json(bag, encoded);
    let session = app.sessions[id];
    var log = effects::Journal { .. };
    assert(effects::open(log, session.directory, sid).len == 0);
    var usage = agent::Usage { .. };
    assert(snapshot::auxiliary(app.sessions_dir, app.workspace, session.directory, sid, usage, encoded));
    effects::close(log);
    var content: u8[>..] = [];
    assert(!sdk::get_artifact(app, other, uri, content));
    assert(!sdk::get_artifact(app, id, "aster://tool-output/bash", content));
    assert(sdk::get_artifact(app, id, uri, content) && content[..] == body[..]);
    assert(sdk::close_session(app, id));
    let resumed = sdk::resume_session(app, sid);
    assert(resumed > id);
    content.clear();
    assert(sdk::get_artifact(app, resumed, uri, content) && content[..] == body[..]);
    sdk::close(app);
}
