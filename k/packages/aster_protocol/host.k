namespace protocol;
import std;
import base64;
import aster_packages;
import os;
import json;
import channel;
import aster_json;
import aster_core;
import aster_sdk;
import aster_release;
import .commands;

struct Host {
    owner: i64 = -1,
    session: u8[..128] = "",
    artifact: u8[..71] = "",
}

fn from_manifest(app: const sdk::Agent&, owner: i64, manifest: const release::Manifest&, host: Host&) -> bool {
    host = Host { .. };
    if !sdk::valid(app, owner) || !release::verify(manifest) { return false; }
    let image = release::artifact_digest(manifest);
    if image.len != 71 { return false; }
    host = Host { owner: owner, session: app.sessions[owner].session, artifact: image[..] };
    return true;
}

fn matches(app: const sdk::Agent&, host: const Host&, id: const Identity&) -> bool {
    return sdk::valid(app, host.owner) && app.sessions[host.owner].session[..] == host.session[..] &&
        host.artifact[..] == id.artifact[..] && host.session[..] == id.session[..];
}

root struct View {
    state: u8[..16] = "",
    total: i64 = 0,
    updated: i64 = 0,
    latest: bool = false,
    sdk_window: bool = false,
    checkpoint: u8[..256] = "",
    prompt: u8[>..] = [],
    saved: u8[>..] = [],
    changes: u8[>..] = [],
    answer: u8[>..] = [],
}

fn snapshot_fields(node: json::Node?, id: const u8[:], session: const u8[:], view: View&) -> bool {
    let status = value::text(node, "status");
    let count = value::number(node, "event_count", -1);
    let stamp = value::number(node, "updated_at_ms", -1);
    if value::text(node, "id") != id || value::text(node, "session_id") != session || count < 0 || stamp < 0 ||
       (status != "created" && status != "planning" && status != "executing" && status != "verifying" &&
        !runview::terminal(status)) { return false; }
    view.state.append(status);
    view.total = count;
    view.updated = stamp;
    if json::member(node, "checkpoint_run_id") {
        let checkpoint = value::text(node, "checkpoint_run_id");
        if !single_line(checkpoint) || checkpoint == id { return false; }
        view.checkpoint.append(checkpoint);
    }
    view.prompt.append(value::text(node, "prompt"));
    view.answer.append(value::text(node, "result_text"));
    return true;
}

// A missing run is distinct from an unverifiable store. Never execute a fresh
// command if the persisted snapshot may contain an already admitted run.
fn lookup(app: const sdk::Agent&, host: const Host&, run: const u8[:], view: View&, durable_only: bool = false) -> bool {
    let owner = host.owner;
    if !sdk::valid(app, owner) || app.sessions[owner].session[..] != host.session[..] { return false; }
    let position = runview::find_run(app.views, owner, run);
    if position >= 0 && app.views[position].release_id.len > 0 &&
        app.views[position].release_id[..] != host.artifact[..] { return false; }
    if position >= 0 && !durable_only {
        view.checkpoint = app.views[position].checkpoint;
        let raw = sdk::run_snapshot(app, owner, run);
        var nodes: json::Node[>..] = [];
        var words: u8[>..] = [];
        let node, err = json::parse(raw, nodes, words);
        return err.len == 0 && snapshot_fields(node, run, host.session, view);
    }
    let state = app.sessions[owner];
    if state.active || !snapshot::verify(app.sessions_dir, app.workspace, state.directory, host.session,
            channel::ByteChannel { id: 0 }, state.package_context.binding) { return false; }
    let root = store::snapshot_root(app.sessions_dir);
    var data: u8[>..] = [];
    if !store::read_bounded(store::snapshot_path(root, host.session), store::MAX_HISTORY, data) { return false; }
    var nodes: json::Node[>..] = [];
    var words: u8[>..] = [];
    let record, err = json::parse(data, nodes, words);
    let rows = json::member(record, "run_records");
    guard rows else { return false; }
    if err.len > 0 || !value::is_array(rows) { return false; }
    json::each(rows) { row =>
        let item = json::member(row, "snapshot");
        if value::text(item, "session_id") != host.session[..] { return false; }
        view.latest = value::text(item, "id") == run;
        if view.latest {
            if view.state.len > 0 || !snapshot_fields(item, run, host.session, view) { return false; }
            let release_id = value::text(item, "agent_release_identity");
            if release_id.len > 0 && release_id != host.artifact[..] { return false; }
            let changes = json::member(item, "workspace_change_set");
            if changes { value::write(view.changes, changes); }
            let window = json::member(row, "protocol_window");
            if window {
                if release_id.len == 0 || !runview::terminal(view.state) { return false; }
                view.total = value::number(window, "total", -1);
                view.updated = value::number(window, "updated", -1);
                if view.total <= 0 || view.updated < 0 { return false; }
                view.sdk_window = true;
            }
            let events = if window { json::member(window, "events") } else { json::member(row, "events") };
            if !value::is_array(events) { return false; }
            value::write(view.saved, events);
        }
    }
    return true;
}

fn receipt(cmd: const Command&, view: const View&, replayed: bool, out: u8[>..]&) -> bool {
    if view.state.len == 0 || (cmd.action[..] == "cancel" && !runview::terminal(view.state)) { return false; }
    format(out, "{\"schema\":\"", RECEIPT, "\",\"action\":\"", cmd.action[..], "\",\"request_id\":",
        value::quoted(cmd.request_id)[..], ",\"identity\":", encode(cmd.identity)[..],
        ",\"command_digest\":\"", cmd.digest[..], "\",\"state\":\"", view.state[..],
        "\",\"latest_event_sequence_exclusive\":", view.total, ",\"observed_at_ms\":",
        max(time_ns() / 1000000, view.updated), ",\"replayed\":", replayed, "}");
    return true;
}

fn execute(app: sdk::Agent&, host: const Host&, raw: const u8[:], out: u8[>..]&) -> bool {
    var cmd = Command { .. };
    if !decode(raw, cmd) || !matches(app, host, cmd.identity) { return false; }
    let id = cmd.identity.run;
    var before = View { .. };
    if !lookup(app, host, id, before) { return false; }
    if cmd.action[..] == "cancel" {
        if before.state.len == 0 { return false; }
        if runview::terminal(before.state) { return receipt(cmd, before, true, out); }
        if !sdk::cancel_run_and_wait_for_release(app, host.owner, id, 1000) { return false; }
    } else {
        let recovery = cmd.action[..] == "recover";
        let prompt = if recovery { str("<resume run=", cmd.checkpoint[..], ">") } else { str(cmd.prompt[..]) };
        if before.state.len > 0 {
            if before.checkpoint[..] != cmd.checkpoint[..] || (!recovery && before.prompt[..] != prompt[..]) { return false; }
            return receipt(cmd, before, true, out);
        }
        if recovery {
            var prior = View { .. };
            if !lookup(app, host, cmd.checkpoint, prior, true) || !prior.latest ||
                 (prior.state[..] != "cancelled" && prior.state[..] != "failed") ||
                 !sdk::spawn_turn(app, host.owner, prompt, "", "", id, true, host.artifact, cmd.checkpoint) { return false; }
        } else if !sdk::spawn_run_with_id(app, host.owner, id, prompt, host.artifact) { return false; }
    }
    var current = View { .. };
    return lookup(app, host, id, current) && receipt(cmd, current, false, out);
}

fn valid_patch(encoded: const u8[:], size: i64, digest: const u8[:]) -> bool {
    var bytes: u8[>..] = [];
    return base64::decode_strict(bytes, encoded) && bytes.len == size && packages::sha256(bytes)[..] == digest;
}

fn change_set_for(app: const sdk::Agent&, host: const Host&, id: const Identity&, out: u8[>..]&) -> bool {
    if !matches(app, host, id) { return false; }
    var view = View { .. };
    if !lookup(app, host, id.run, view, true) || !runview::terminal(view.state) || view.changes.len == 0 { return false; }
    var nodes: json::Node[>..] = [];
    var words: u8[>..] = [];
    let changes, err = json::parse(view.changes, nodes, words);
    let base = value::text(changes, "base_tree");
    let result = value::text(changes, "result_tree");
    let digest = value::text(changes, "patch_digest");
    let encoded, is_text = json::as_string(json::member(changes, "patch_base64"));
    let size = value::number(changes, "patch_bytes", -1);
    let stamp = value::number(changes, "observed_at_ms", -1);
    if err.len > 0 || !value::fields(changes, " base_tree result_tree patch_digest patch_bytes patch_base64 observed_at_ms ") ||
       !starts_with(base, "git-tree:") || !gitops::tree_id(base[9..]) ||
       !starts_with(result, "git-tree:") || !gitops::tree_id(result[9..]) ||
       !is_text ||
       stamp <= 0 || size < 0 || size > 4194304 || encoded.len > 5592408 ||
       !valid_patch(encoded, size, digest) { return false; }
    format(out, "{\"schema\":\"", CHANGE_SET, "\",\"identity\":", encode(id)[..],
        ",\"state\":\"", view.state[..], "\",\"format\":\"git_unified_diff_v1\",\"encoding\":\"base64\",",
        "\"base_tree\":\"", base, "\",\"result_tree\":\"", result,
        "\",\"patch_digest\":\"", digest, "\",\"patch_bytes\":", size,
        ",\"patch_base64\":\"", encoded, "\",\"observed_at_ms\":", stamp, "}");
    return true;
}

fn change_set(app: const sdk::Agent&, host: const Host&, raw: const u8[:], out: u8[>..]&) -> bool {
    if raw.len == 0 || raw.len > 16384 { return false; }
    var nodes: json::Node[>..] = [];
    var words: u8[>..] = [];
    let request, err = json::parse(raw, nodes, words);
    var id = Identity { .. };
    return err.len == 0 && value::fields(request, " schema identity ") && value::text(request, "schema") == CHANGE_REQUEST &&
        identity(json::member(request, "identity"), id) && change_set_for(app, host, id, out);
}
