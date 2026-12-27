// The persistent shell endpoint has its own login methods and session
// lifecycle. A normal aster-acp child continues to use the ACL contract.
namespace shellrpc;
import std;
import os;
import json;
import path;
import aster_core;
import aster_core.store_files;

// The shell protocol publishes the aster-version package version.
const SHELL_VERSION = "9.1.4";

struct Profile {
    api: bool = false,
    login: bool = false,
    instance: u8[..36] = "",
    identity: u8[..128] = "",
}

var profile = Profile { .. };

fn configure(api: bool, login: bool, identity: const u8[:]) {
    profile.api = api;
    profile.login = login;
    profile.instance.append(store::unique()[..]);
    if identity.len > 0 && identity.len <= profile.identity.cap { profile.identity.append(identity); }
    else { profile.identity.append(store::unique()[..]); }
}

fn authorized() -> bool { return profile.api || profile.login; }

fn metadata() -> u8[>..] {
    var raw: u8[>..] = [];
    if !env("GROK_AGENT_METADATA", raw) || raw.len > 1048576 { return str("null"); }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let data, err = json::parse(raw, nodes, decoded);
    if err.len > 0 || !value::is_object(data) { return str("null"); }
    return value::encode(data);
}

fn initialize(cat: const config::Catalog&, workspace: const u8[:], effort: const u8[:]) -> u8[>..] {
    var host: u8[>..] = [];
    hostname(host);
    var out = str("""{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":false,"audio":false,"embeddedContext":true},"mcpCapabilities":{"http":false,"sse":false},"sessionCapabilities":{"list":{},"resume":{},"close":{}},"auth":{}},"authMethods":[""");
    if profile.api {
        out.append("""{"id":"aster.api_key","name":"aster.api_key","description":"ASTER_API_KEY or api_key/env_key in config.toml"},""");
    }
    out.append("""{"id":"aster","name":"Aster Code","description":"Sign in with Aster Code"}],"_meta":{"grokShell":true,"defaultAuthMethodId":""");
    if profile.api { out.append("\"aster.api_key\""); }
    else if profile.login { out.append("\"aster\""); }
    else { out.append("null"); }
    format(out, ",\"currentWorkingDirectory\":", value::quoted(workspace)[..],
        ",\"agentVersion\":", value::quoted(SHELL_VERSION)[..],
        ",\"agentId\":", value::quoted(profile.identity)[..],
        ",\"agentInstanceId\":", value::quoted(profile.instance)[..],
        ",\"hostname\":", value::quoted(host)[..],
        ",\"modelState\":", config::state(cat, cat.current, effort)[..],
        ",\"mcpServers\":", mcp::configured_names(cat)[..],
        ",\"mcpApps\":false,\"metadata\":", metadata()[..],
        ",\"availableCommands\":", commands::global()[..],
        ",\"cancelRewind\":false,\"sessionRecap\":false,\"feedbackTraceOffer\":false,\"voiceMode\":false}}");
    return out;
}

fn git_root(workspace: const u8[:]) -> u8[>..] {
    var dir = str(workspace);
    while dir.len > 0 {
        let kind = stat_kind(config::join_path(dir, ".git"), false);
        if kind == 1 || kind == 2 { return dir; }
        let parent = path::dir(dir);
        if parent.len == dir.len { break; }
        dir.resize(parent.len, 0);
    }
    return [];
}
