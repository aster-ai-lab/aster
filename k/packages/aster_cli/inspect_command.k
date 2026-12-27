// Inspect the K client's local configuration without running discovery
// subprocesses, initializing a profile, or serializing credential values.
namespace inspection;
import std;
import .user_guide;
import os;
import path;
import json;
import text.unicode;
import aster_json;
import aster_core.config_paths;
import aster_core.acl;
import aster_core.store_files;

fn setup(machine: bool) -> i32 {
    let home = store::product_home();
    var raw: u8[>..] = [];
    // Neither the team authentication store nor a managed TOML overlay can
    // safely be interpreted as "no principal" by the offline command.
    if env("GROK_DEPLOYMENT_KEY", raw) || env("ASTER_DEPLOYMENT_KEY", raw) ||
       env("GROK_CONFIG", raw) || stat_kind(config::join_path(home, "auth.json"), false) != 0 ||
       stat_kind(config::join_path(home, "config.toml"), false) != 0 {
        write_stderr("Error: Managed configuration discovery with credentials or overlays is unavailable offline.\n");
        return 1;
    }
    if machine {
        write_stderr("Your team doesn't have a managed configuration yet. A team admin can set one up at docs.aster.ai.\n");
        print("{\n  \"source\": null,\n  \"configured\": false,\n  \"deploymentId\": null,\n  \"teamId\": null,\n  \"managedConfig\": null,\n  \"requirements\": null,\n  \"failClosed\": false\n}");
        return 0;
    }
    write_stderr("No deployment key or team sign-in found.\n\nTo install managed configuration, sign in with a team using `aster login`,\nor set a deployment key:\n\n  export ASTER_DEPLOYMENT_KEY=<your-key>\n  aster setup\n\nOr add the key to ~/.aster/config.toml:\n\n  [endpoints]\n  deployment_key = \"<your-key>\"\n\nIf you don't have a deployment key, contact your organization's Aster administrator.\n");
    return 1;
}

fn ancestor(dir: const u8[:], repository: bool) -> u8[>..] {
    var root = dir;
    while root.len > 0 {
        let marker = config::join_path(root, if repository { ".git" } else { ".aster/config.acl" });
        if repository {
            if file_exists(marker) || file_exists(config::join_path(marker, "HEAD")) { return str(root); }
        } else if stat_kind(marker, false) == 1 { return marker; }
        let parent = path::dir(root);
        if parent.len >= root.len { break; }
        root = parent;
    }
    return [];
}

// Check tokenization and balanced groups only. Evaluating providers here
// would resolve credentials or load workspace values into the host process.
fn readable(file: const u8[:]) -> bool {
    var source: u8[>..] = [];
    if !store::read_bounded(file, 1048576, source) || !unicode::valid_utf8(source) { return false; }
    var input = acl::Scanner { source: source, .. };
    loop {
        let tag = acl::next(input).tag;
        if tag == 0 { return true; }
        if contains("!)]}", tag) { return false; }
        if contains("([{", tag) && !acl::group(input, tag) { return false; }
    }
}

fn layer(out: u8[>..]&, file: const u8[:], trusted: bool, machine: bool) {
    if file.len == 0 { return; }
    let ok = readable(file);
    let role = if trusted { "user" } else { "project" };
    if !machine {
        print("  ", role, "    ", file, if ok { "" } else { " (unreadable or invalid ACL)" });
        return;
    }
    if out.len > 0 { out.push(','); }
    format(out, "{\"role\":\"", role, "\",\"path\":", value::quoted(file)[..]);
    if !ok { out.append(",\"note\":\"parse error\""); }
    out.push('}');
}

fn run(machine: bool, version: const u8[:]) -> i32 {
    guide::extract(store::product_home());
    var work: u8[>..] = [];
    if !cwd(work) || !unicode::valid_utf8(work) {
        write_stderr("Error: Cannot determine working directory\n");
        return 1;
    }
    let root = ancestor(work, true);
    var layers: u8[>..] = [];
    if !machine { print("Aster ", version, "\nWorking directory: ", work[..], "\n\nConfiguration"); }
    var explicit: u8[>..] = [];
    if env("ASTER_CONFIG", explicit) && explicit.len > 0 {
        if !unicode::valid_utf8(explicit) { write_stderr("Error: Invalid configuration path\n"); return 1; }
        layer(layers, explicit, true, machine);
    } else {
        let file = config::join_path(config::home(), ".aster/config.acl");
        if file_exists(file) { layer(layers, file, true, machine); }
        let local = ancestor(work, false);
        if local[..] != file[..] { layer(layers, local, false, machine); }
    }
    if !machine { print("\nProject Instructions"); }
    var docs: u8[>..] = [];
    for name in ["AGENTS.md", "CLAUDE.md", "GROK.md"] {
        let file = config::join_path(work, name);
        let stat, valid = os::lstat(file);
        if !valid || stat.kind != 1 { continue; }
        if !machine { print("  ", file[..], " (", stat.size, " bytes)"); continue; }
        if docs.len > 0 { docs.push(','); }
        format(docs, "{\"path\":", value::quoted(file)[..], ",\"scope\":\"project\",\"fileType\":\"agents_md\",\"sizeBytes\":",
            stat.size, ",\"approxTokens\":", stat.size / 4, "}");
    }
    if machine {
        let project_root = if root.len > 0 { value::quoted(root) } else { str("null") };
        print("{\"grokVersion\":", value::quoted(version)[..], ",\"channel\":\"unknown\",\"cwd\":", value::quoted(work)[..],
            ",\"projectRoot\":", project_root[..], ",\"projectInstructions\":[", docs[..], "],\"configSources\":{\"layers\":[", layers[..], "]}}");
    }
    return 0;
}
