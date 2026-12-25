import std;
import os;
import json;
import aster_core;
import aster_sdk;

fn local_sdk(app: sdk::Agent&, dir: u8[>..]&) -> i64 {
    assert(os::create_temp_dir("aster-sdk-", dir));
    let path = config::join_path(dir, "local.acl");
    let source = """
        default_model = "local/offline"
        providers "local" { base_url="http://127.0.0.1:1/v1" api_key="unused" models "offline" {} }
        memory { llm_extraction=false }
        """;
    assert(write_file(path, source));
    assert(sdk::create(app, dir, path));
    app.sessions_dir.clear();
    app.sessions_dir.append(config::join_path(app.workspace, "snapshots"));
    app.memory_dir.clear();
    let id = sdk::session(app);
    assert(id == 0);
    return id;
}
