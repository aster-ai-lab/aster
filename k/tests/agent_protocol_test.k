import std;
import os;
import sync;
import json;
import aster_json;
import aster_core;
import aster_sdk;
import aster_release;
import aster_protocol;
import .sdk_fixture;

const IMAGE_ID = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
const TEST_RELEASE = """
agent_release {
    schema = "aster.code.agent-release.v1"
    protocol = "aster.code.agent.v1"
    artifact {
        digest = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
        media_type = "application/vnd.oci.image.manifest.v1+json"
    }
    entrypoint { command = "/usr/bin/aster" args = ["code", "harness", "--manifest", "/app/.aster/asset.acl"] }
    storage { workspace = "ephemeral" cache = "none" persistent_data = "none" }
    health { transport = "http" port = 8080 readiness_path = "/ready" liveness_path = "/live" shutdown_grace_seconds = 5 }
    capability "runtime.service" { level = 1 }
    provenance "source" { digest = "sha256:2222222222222222222222222222222222222222222222222222222222222222" uri = "urn:test" }
}
""";

fn start(id: const protocol::Identity&, prompt: const u8[:]) -> u8[>..] {
    return str("{\"action\":\"start\",\"request\":{\"schema\":\"", protocol::START, "\",\"request_id\":\"launch\",\"identity\":",
        protocol::encode(id)[..], ",\"prompt\":", value::quoted(prompt)[..], "}}");
}

fn test_agent_protocol_binds_image_replays_once_and_pages_by_exact_identity() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let owner = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    var manifest = release::Manifest { .. };
    assert(release::admit(TEST_RELEASE, manifest));
    var host = protocol::Host { .. };
    assert(protocol::from_manifest(app, owner, manifest, host));
    let id = protocol::Identity { artifact: IMAGE_ID, session: host.session[..], run: "run:opaque/\"1" };
    let command = start(id, "sample");
    var wrong = id;
    wrong.artifact = manifest.identity;
    var denied: u8[>..] = [];
    assert(!protocol::execute(app, host, start(wrong, "sample"), denied));
    assert(!app.sessions[owner].active);
    let limits = runview::Limits { runs: 2, events: 2, bytes: 500000 };
    runview::begin(app.views, app.blocks, owner, 1, host.session, id.run, "sample", limits, 200);
    let usage = agent::Usage { .. };
    runview::record(app.views[0], app.blocks, agent::RUN_OPENED, "", id.run, "", usage, 201);
    runview::record(app.views[0], app.blocks, agent::TEXT, "", "answer", "", usage, 202);
    runview::record(app.views[0], app.blocks, agent::FINISHED, "end_turn", "", "", usage, 203);
    var receipt: u8[>..] = [];
    assert(protocol::execute(app, host, command, receipt));
    assert(find(receipt, "\"replayed\":true") >= 0 && !app.sessions[owner].active);
    assert(!protocol::execute(app, host, start(id, "altered"), denied));
    let query = str("{\"schema\":\"", protocol::PAGE_REQUEST, "\",\"identity\":", protocol::encode(id)[..], ",\"limit\":1}");
    var first: u8[>..] = [];
    assert(protocol::event_page(app, host, query, first));
    assert(find(first, "\"retention_gap\":true") >= 0 && find(first, "\"has_more\":true") >= 0);
    assert(find(first, "\"type\":\"text_delta\"") >= 0 && find(first, "\"next_after_event_sequence\":1") >= 0);
    var last: u8[>..] = [];
    assert(protocol::event_page_for(app, host, id, 1, 64, last));
    assert(find(last, "\"has_more\":false") >= 0 && find(last, "\"type\":\"agent_end\"") >= 0);
    assert(!protocol::event_page_for(app, host, id, 3, 1, denied));
    assert(!protocol::event_page_for(app, host, wrong, -1, 1, denied));
    app.views[0].release_id = host.artifact;
    var foreign = host;
    foreign.artifact = wrong.artifact;
    assert(!protocol::event_page_for(app, foreign, wrong, -1, 1, denied));
    assert(!protocol::execute(app, foreign, start(wrong, "sample"), denied));
    assert(!protocol::change_set_for(app, host, id, denied));
    assert(!protocol::event_page_for(app, host, id, 1, 65, denied));
    sdk::close(app);
}

thread_fn wait_cancel(owner: i64, token: sync::CancelToken) {
    while !sync::cancel_token_is_canceled(token) { sleep_ms(1); }
    agent::post(agent::Event { kind: agent::FINISHED, owner: owner, key: "cancelled", .. });
}

fn test_agent_protocol_cancel_wait_preserves_other_events() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let owner = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let other = sdk::session(app);
    assert(sdk::begin_invocation(app, other));
    assert(sdk::begin_invocation(app, owner));
    runctl::begin(app.sessions[owner].control, "sid", "p", 1, "r");
    app.sessions[owner].thread = thread_spawn(wait_cancel, owner, app.sessions[owner].cancel);
    app.sessions[other].thread = thread_spawn(wait_cancel, other, app.sessions[other].cancel);
    agent::post(agent::Event { kind: agent::TEXT, owner: other, data: "still visible", .. });
    assert(sdk::cancel_run_and_wait_for_release(app, owner, "r"));
    let update, ready = sdk::stream(app, 10);
    assert(ready && update.owner == other && update.data == "still visible");
    assert(sdk::cancel(app, other));
    let done, ended = sdk::stream(app, 1000);
    assert(ended && done.kind == agent::FINISHED && done.owner == other);
    sdk::close(app);
}

fn test_recovery_identity_is_independent_of_prompt_text() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let owner = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    var manifest = release::Manifest { .. };
    assert(release::admit(TEST_RELEASE, manifest));
    var host = protocol::Host { .. };
    assert(protocol::from_manifest(app, owner, manifest, host));
    let id = protocol::Identity { artifact: IMAGE_ID, session: host.session[..], run: "target" };
    let literal = "<resume run=source>";
    let command = start(id, literal);
    let resume = str("{\"action\":\"recover\",\"request\":{\"schema\":\"", protocol::RECOVER,
        "\",\"request_id\":\"retry\",\"identity\":", protocol::encode(id)[..], ",\"checkpoint_run_id\":\"source\"}}");
    runview::begin(app.views, app.blocks, owner, 1, host.session, id.run, literal, runview::Limits { .. }, 200);
    var receipt: u8[>..] = [];
    assert(protocol::execute(app, host, command, receipt));
    var denied: u8[>..] = [];
    assert(!protocol::execute(app, host, resume, denied));
    app.views[0].checkpoint = "source";
    assert(!protocol::execute(app, host, command, denied));
    receipt.clear();
    assert(protocol::execute(app, host, resume, receipt));
    assert(find(receipt, "\"replayed\":true") >= 0);
    app.views[0].checkpoint = "other";
    assert(!protocol::execute(app, host, resume, denied));
    assert(denied.len == 0 && !app.sessions[owner].active);
    sdk::close(app);
}
