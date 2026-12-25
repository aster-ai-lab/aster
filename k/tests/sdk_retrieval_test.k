import std;
import os;
import json;
import aster_core;
import aster_sdk;
import .sdk_fixture;

fn test_sdk_workspace_status_and_verified_hybrid_search() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let id = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let file = config::join_path(app.workspace, "parcel.k");
    assert(write_file(file, "const REDWOOD_PACKAGE = 829;\n"));
    var state: u8[>..] = [];
    assert(sdk::workspace_retrieval_status(app, id, state));
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let status, issue = json::parse(state, nodes, bytes);
    assert(issue.len == 0 && value::text(status, "phase") == "disabled");
    assert(value::number(status, "catalog_revision", -1) == 0);
    assert(value::number(status, "catalog_chunks", -1) == 0);
    assert(value::number(status, "catalog_files", -1) == 0);
    assert(value::number(status, "vector_bytes", -1) == 0);
    assert(value::number(status, "coverage_bps", -1) == 0);
    var result: u8[>..] = [];
    assert(!sdk::semantic_search(app, id, "REDWOOD_PACKAGE", result));
    result.clear();
    assert(sdk::hybrid_search(app, id, "REDWOOD_PACKAGE", result));
    assert(find(result[..], "parcel.k") >= 0 && find(result[..], "829") >= 0);
    assert(write_file(file, "const RETIRED = 333;\n"));
    result.clear();
    assert(sdk::hybrid_search(app, id, "REDWOOD_PACKAGE", result));
    assert(find(result[..], "829") < 0);
    assert(sdk::close_session(app, id));
    assert(!sdk::workspace_retrieval_status(app, id, state));
    sdk::close(app);
    assert(app.search.id == 0 && app.index_thread < 0);
}
