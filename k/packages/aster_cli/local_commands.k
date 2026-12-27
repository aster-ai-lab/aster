// Share the reviewed text projection only. Refresh identity and policy before
// sending content, then keep the same account for the whole transaction.
namespace localcmd;
import std;
import os;
import json;
import uuid;
import crypto;
import http.client;
import text.unicode;
import aster_json;
import aster_core.store;
import aster_core.store_files;
import aster_core.config_paths;
import .command_args;
import .command_output;
import .export_command;
import .host_transport;
import .host_service;
import .privacy;

// The paired pager currently disables both the command and the review UI.
const SHARING_ENABLED = false;
const SHARING_DISABLED = "Session sharing is temporarily disabled";
const EMPTY = "No messages to share yet.";
const POLICY = "Session sharing is disabled by your team's data retention policy.";
const LOGIN = "Sign in to share a session.";

fn printable(text: const u8[:]) -> bool {
    var pos = 0;
    var cp: u32 = 0;
    var width = 0;
    while pos < text.len {
        if !unicode::decode_rune(text, pos, cp, width) || (cp < 32 && cp != 9 && cp != 10 && cp != 13) ||
           (cp >= 127 && cp <= 159) { return false; }
        pos += width;
    }
    return true;
}

fn agent_id() -> u8[>..] {
    var name: u8[>..] = [];
    if env("GROK_AGENT_ID", name) && name.len > 0 {
        if !store::valid_id(name) { return []; }
        return str(name[..]);
    }
    let file = config::join_path(store::product_home(), "agent_id");
    if stat_kind(file, false) == 0 {
        let fresh = store::unique();
        if store::publish_new(file, fresh) { return fresh; }
    }
    if !store::read_bounded(file, 256, name) { return []; }
    let _, valid = uuid::parse(trim(name));
    if !valid { return []; }
    return str(trim(name));
}

fn site() -> u8[>..] {
    var root: u8[>..] = [];
    if !env("GROK_CODE_WEB_URL", root) { root.append("https://aster"); }
    while root.len > 0 && root[root.len - 1] == '/' { root.pop(); }
    if !host_transport::valid_url(root) { return []; }
    return root;
}

fn snapshot(doc: transcript_export::Document&, id: const u8[:], workspace: const u8[:], digest: u8[>..]&) -> const u8[:] {
    if !store::valid_id(id) { return "Invalid session identifier."; }
    doc.sharing = true;
    let problem = transcript_export::read(doc, id, workspace);
    if problem.len > 0 { return problem; }
    if doc.count == 0 || trim(doc.markdown).len == 0 { return EMPTY; }
    if !printable(doc.title) || !printable(doc.workspace) || !printable(doc.markdown) { return "Unsupported session text."; }
    crypto::sha256_hex(str(id, "\x00", doc.workspace[..], "\x00", doc.title[..], "\x00", doc.messages[..]), digest);
    return "";
}

fn preview(id: const u8[:], workspace: const u8[:], digest: u8[>..]&) -> u8[>..] {
    digest.clear();
    var doc = transcript_export::Document { .. };
    let error = snapshot(doc, id, workspace, digest);
    if error.len > 0 { return str(error); }
    return str("Anyone with the link can read this text. The service also receives the session ID, title, working directory and agent ID.",
        "\nTool calls, results, attachments and private reasoning are excluded.\n\n",
        doc.title[..], "\n", doc.workspace[..], "\n", id, "\n\n", doc.markdown[..]);
}

fn ok(status: i32) -> bool { return status >= 200 && status < 300; }

fn publish(id: const u8[:], workspace: const u8[:], expected: const u8[:], link: u8[>..]&) -> const u8[:] {
    var doc = transcript_export::Document { .. };
    var digest: u8[>..] = [];
    let error = snapshot(doc, id, workspace, digest);
    if error.len > 0 { return error; }
    if expected.len > 0 && expected != digest[..] { return "The conversation changed. Review it again with /share."; }
    let website = site();
    if website.len == 0 { return "Invalid Aster web URL."; }
    var auth = http::Request { .. };
    defer secure_zero(auth.headers[..]);
    var base: u8[>..] = [];
    var deployment = false;
    if !host_service::prepare(auth, base, deployment) || auth.headers.len == 0 { return LOGIN; }
    let endpoint = str("/sessions/", id);
    if base.len + endpoint.len + 6 > auth.url.cap { return "Invalid account service URL."; }
    var data: u8[>..] = [];
    let checked = host_service::authenticated(base, auth.headers, "GET", "/user", "", data);
    if checked == 401 { return LOGIN; }
    if checked != 200 { return "Could not verify the account sharing policy."; }
    let pref = privacy::profile(data);
    if pref.access == .Zdr { return POLICY; }
    if pref.access != .Editable && pref.access != .Admin { return "Could not verify the account sharing policy."; }
    let agent = agent_id();
    if agent.len == 0 { return "Cannot load the local agent identifier."; }
    let title = value::quoted(doc.title);
    let work = value::quoted(doc.workspace);
    let metadata = str("{\"title\":", title[..], ",\"cwd\":", work[..], ",\"total_messages\":", doc.count, "}");
    let upsert = str("{\"session\":{\"title\":", title[..], ",\"cwd\":", work[..],
        ",\"status\":\"active\",\"metadata\":", metadata[..], "},\"agentId\":", value::quoted(agent), "}");
    data.clear();
    if !ok(host_service::authenticated(base, auth.headers, "PUT", endpoint, upsert, data)) {
        return "Cannot register the session for sharing.";
    }
    let body = str("{\"messages\":[", doc.messages[..], "],\"metadata\":", metadata[..], "}");
    data.clear();
    let saved = host_service::authenticated(base, auth.headers, "POST", str(endpoint[..], "/data"), body, data);
    if saved == 413 { return "Session is too large to share. No link created."; }
    if !ok(saved) { return "Session upload failed. No link created."; }
    data.clear();
    if !ok(host_service::authenticated(base, auth.headers, "POST", str(endpoint[..], "/share"), "", data)) {
        return "The session was uploaded but the service did not return a share link.";
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let result, err = json::parse(data, nodes, decoded);
    let permission = value::text(result, "permissionId");
    if err.len > 0 || !store::valid_id(permission) { return "Invalid share response."; }
    format(link, website[..], "/build/share/", permission);
    return "";
}

fn share(start: i32) -> i32 {
    var args = cmdargs::Args { .. };
    let status = cmdargs::parse(args, "share", start);
    if status >= 0 { return status; }
    if !SHARING_ENABLED { return cmdout::fail(SHARING_DISABLED); }
    var link: u8[>..] = [];
    let problem = publish(cmdargs::get(args, "session_id"), "", "", link);
    if problem.len != 0 { return cmdout::fail(problem); }
    write_stdout(str(link[..], "\n"));
    return 0;
}
