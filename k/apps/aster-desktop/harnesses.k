// Local harness discovery shared by the K Desktop Host and its launchers.
namespace desktopharness;

import std;
import os;
import path;
import json;
import aster_core.store_files;
import aster_core.accounts;
import aster_core.config;
import aster_core.value;

struct ClientAccess {
    managed: bool = false,
    credentials: bool = false,
    history: bool = true,
    skills: bool = true,
    agent: bool = true,
}

struct Preference {
    access: ClientAccess,
    id: u8[..32] = "",
    enabled: bool = true,
    binary: u8[..4096] = "",
    search: u8[..16384] = "",
    model: u8[..1281] = "",
    args: u8[..8193] = "",
    version: u8[..128] = "",
    imports: config::Imports,
    deny: bool = false,
}

fn model_patch(patch: json::Node?, model: u8[>..]&) -> bool {
    let args = json::member(json::member(json::member(patch, "agents"), "aster"), "extraArgs");
    if !args || !value::is_array(args) { return false; }
    model.clear();
    var count = 0;
    json::each(args) { item =>
        let arg, ok = json::as_string(item);
        if !ok { return false; }
        count++;
        if count == 1 {
            if arg != "--model" { return false; }
        } else {
            if count != 2 || !valid_model_option(arg) { return false; }
            model.append(arg);
        }
    }
    return count == 0 || count == 2;
}

fn valid_model_option(arg: const u8[:]) -> bool {
    let separator = find(arg, "/");
    return separator > 0 && separator + 1 < arg.len && arg.len <= 1281 &&
           arg[0] != '-' && config::clean(arg);
}

fn update_preference(pref: Preference&, patch: json::Node?, local: bool) -> bool {
    let keys = if local { " enabled binaryPath extraArgs env " } else { " enabled " };
    if !value::fields(patch, keys) { return false; }
    let enabled = json::member(patch, "enabled");
    if enabled {
        let flag, ok = json::as_bool(enabled);
        if !ok { return false; }
        pref.enabled = flag;
    }
    let binary = json::member(patch, "binaryPath");
    if binary {
        pref.binary.clear();
        if value::encode(binary)[..] != "null" {
            let file, ok = json::as_string(binary);
            if !ok || pref.id == "aster" || file.len > 4096 || !path::is_abs(file) || !config::clean(file) { return false; }
            pref.binary.append(file);
        }
    }
    let environment = json::member(patch, "env");
    if environment {
        if !value::fields(environment, if pref.id == "aster" { " ASTER_CODEX_MODEL_VERSION " } else { " PATH " }) { return false; }
        pref.version.clear();
        if json::member(environment, "ASTER_CODEX_MODEL_VERSION") {
            let version = value::text(environment, "ASTER_CODEX_MODEL_VERSION");
            if accounts::codex_release(version) < 0 { return false; }
            pref.version.append(version);
        }
        pref.search.clear();
        if json::member(environment, "PATH") {
            let dirs = value::text(environment, "PATH");
            if dirs.len == 0 || dirs.len > 16384 || !config::clean(dirs) { return false; }
            for dir in split(dirs, if windows() { ';' } else { ':' }) {
                if !path::is_abs(dir) { return false; }
            }
            pref.search.append(dirs);
        }
    }
    let args = json::member(patch, "extraArgs");
    if !args { return true; }
    if !value::is_array(args) { return false; }
    pref.args.clear();
    pref.model.clear();
    var selecting = false;
    pref.imports = config::Imports { .. };
    pref.deny = false;
    var list = false;
    var imported = false;
    json::each(args) { item =>
        let arg, ok = json::as_string(item);
        if !ok || arg.len == 0 || !config::clean(arg) || pref.args.len + arg.len > 8192 { return false; }
        var forward = true;
        if pref.id == "aster" {
            if selecting {
                if !valid_model_option(arg) { return false; }
                pref.model.append(arg);
                selecting = false;
                forward = false;
            } else if list {
                if !config::cli_accounts(pref.imports, arg) { return false; }
                list = false;
                imported = true;
            } else if arg == "--import-accounts" { list = true; }
            else if arg == "--model" && pref.model.len == 0 { selecting = true; forward = false; }
            else if arg == "--deny-account-imports" { pref.deny = true; }
            else { return false; }
        }
        if forward { pref.args.append(arg); pref.args.push(0); }
    }
    return !selecting && !list && !(imported && pref.deny);
}

fn patch_agents(prefs: Preference[>..]&, agents: json::Node?, local: bool) -> bool {
    if !agents { return true; }
    if !value::is_object(agents) { return false; }
    var seen: u8[>..] = [];
    json::each(agents) { patch =>
        if !known(patch.key) { return false; }
        for id in split(seen, 0) { if id == patch.key { return false; } }
        seen.append(patch.key);
        seen.push(0);
        var slot = prefs.len;
        for pref, i in prefs { if pref.id == patch.key { slot = i; break; } }
        if slot == prefs.len {
            var pref = Preference { .. };
            pref.id.append(patch.key);
            prefs.push(pref);
        }
        if !update_preference(prefs[slot], patch, local) { return false; }
    }
    return true;
}

fn patch_access(prefs: Preference[>..]&, entries: json::Node?) -> bool {
    if !entries { return true; }
    if !value::is_object(entries) { return false; }
    var seen: u8[>..] = [];
    json::each(entries) { entry =>
        let id = entry.key;
        if id == "aster" || (!known(id) && id != "quark") ||
           !value::fields(entry, " credentials history skills agent ") { return false; }
        for existing in split(seen, 0) { if existing == id { return false; } }
        seen.append(id);
        seen.push(0);
        let credentials, c = json::as_bool(json::member(entry, "credentials"));
        let history, h = json::as_bool(json::member(entry, "history"));
        let skills, s = json::as_bool(json::member(entry, "skills"));
        let agent, a = json::as_bool(json::member(entry, "agent"));
        if !c || !h || !s || !a { return false; }
        if credentials && id != "codex" && id != "grok" && id != "cursor" && id != "quark" { return false; }
        if (history || skills) && id != "codex" && id != "claude" { return false; }
        if agent && id == "quark" { return false; }
        var slot = prefs.len;
        for pref, i in prefs { if pref.id == id { slot = i; break; } }
        if slot == prefs.len {
            var pref = Preference { .. };
            pref.id.append(id);
            prefs.push(pref);
        }
        prefs[slot].access = ClientAccess { managed: true, credentials: credentials, history: history, skills: skills, agent: agent };
    }
    return true;
}

fn access_json(state: const u8[:], out: u8[>..]&) {
    var prefs: Preference[>..] = [];
    if !read_preferences(state, prefs) { return; }
    out.append(",\"clientAccess\":{");
    var first = true;
    for pref in prefs {
        let access = pref.access;
        if !access.managed { continue; }
        if !first { out.push(','); }
        first = false;
        format(out, value::quoted(pref.id)[..], ":{\"credentials\":", access.credentials,
            ",\"history\":", access.history, ",\"skills\":", access.skills, ",\"agent\":", access.agent, "}");
    }
    out.push('}');
}

fn read_preferences(state: const u8[:], prefs: Preference[>..]&) -> bool {
    var raw: u8[>..] = [];
    let file = config::join_path(state, "desktop-settings.jsonl");
    if stat_kind(file, false) == 0 { return true; }
    if !store::read_bounded(file, 1048576, raw) { return false; }
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let record, err = json::parse(line, nodes, buf);
        // Old logs contain unvalidated RPC payloads. Never execute their agent fields.
        if err.len != 0 { return false; }
        let patch = json::member(json::member(record, "params"), "patch");
        if value::flag(record, "startupModelV1") {
            var model: u8[>..] = [];
            if !model_patch(patch, model) { return false; }
            var found = false;
            for pref, i in prefs {
                if pref.id != "aster" { continue; }
                prefs[i].model.clear();
                prefs[i].model.append(model[..]);
                found = true;
                break;
            }
            if !found {
                var initial = Preference { .. };
                initial.id.append("aster");
                initial.model.append(model[..]);
                prefs.push(initial);
            }
            continue;
        }
        if !value::flag(record, "launchSettingsV1") { continue; }
        if !patch_agents(prefs, json::member(patch, "agents"), true) { return false; }
        if value::flag(record, "clientAccessV1") && !patch_access(prefs, json::member(patch, "clientAccess")) { return false; }
    }
    return true;
}

fn preference(prefs: const Preference[:], id: const u8[:]) -> Preference {
    for pref in prefs { if pref.id == id { return copy(pref); } }
    return Preference { .. };
}

fn settings(state: const u8[:], id: const u8[:]) -> Preference {
    var prefs: Preference[>..] = [];
    if !read_preferences(state, prefs) {
        return Preference { access: ClientAccess { managed: true, history: false, skills: false, agent: false, .. },
                            enabled: id == "aster", deny: true, .. };
    }
    var pref = preference(prefs, id);
    if !pref.access.agent { pref.enabled = false; }
    return pref;
}

fn settings_json(state: const u8[:], local: bool, out: u8[>..]&) {
    var prefs: Preference[>..] = [];
    read_preferences(state, prefs);
    out.push('{');
    var emitted = false;
    for pref in prefs {
        if pref.id == "quark" { continue; }
        if emitted { out.push(','); }
        emitted = true;
        format(out, value::quoted(pref.id)[..], ":{\"enabled\":", pref.enabled, ",\"binaryPath\":");
        if local && pref.binary.len > 0 { out.append(value::quoted(pref.binary)); }
        else { out.append("null"); }
        out.append(",\"extraArgs\":[");
        if local {
            var first = true;
            for arg in split(pref.args, 0) {
                if arg.len == 0 { continue; }
                if !first { out.push(','); }
                out.append(value::quoted(arg));
                first = false;
            }
            if pref.model.len > 0 {
                if !first { out.push(','); }
                format(out, "\"--model\",", value::quoted(pref.model)[..]);
            }
        }
        out.append("],\"env\":{");
        if local && pref.version.len > 0 { format(out, "\"ASTER_CODEX_MODEL_VERSION\":", value::quoted(pref.version)[..]); }
        if local && pref.search.len > 0 { format(out, "\"PATH\":", value::quoted(pref.search)[..]); }
        out.append("}}");
    }
    out.push('}');
}

fn apply_arguments(pref: const Preference&, argv: u8[>..]&) {
    if pref.args.len == 0 { return; }
    argv.resize(argv.len - 1, 0);
    argv.append(pref.args);
    argv.push(0);
}

fn windows() -> bool {
    var platform: u8[>..] = [];
    return host_os(platform) && platform[..] == "windows";
}

fn executable_name(command: const u8[:]) -> u8[>..] {
    return if windows() { str(command, ".exe") } else { str(command) };
}

fn try_command_dir(dir: const u8[:], command: const u8[:], out: u8[>..]&) -> bool {
    if dir.len == 0 { return false; }
    let candidate = config::join_path(dir, executable_name(command)[..]);
    if stat_kind(candidate[..], true) == 1 {
        out.append(candidate[..]);
        return true;
    }
    if windows() {
        for suffix in [".cmd", ".bat"] {
            let shim = config::join_path(dir, str(command, suffix)[..]);
            if stat_kind(shim[..], true) == 1 {
                out.append(shim[..]);
                return true;
            }
        }
    }
    return false;
}

fn append_path_entry(path: u8[>..]&, entry: const u8[:]) {
    if entry.len == 0 { return; }
    let separator: u8 = if windows() { ';' } else { ':' };
    for existing in split(path[..], separator) {
        if existing[..] == entry { return; }
    }
    if path.len > 0 { path.push(separator); }
    path.append(entry);
}

fn augmented_path(out: u8[>..]&) {
    out.clear();
    var configured_path: u8[>..] = [];
    if env("PATH", configured_path) { out.append(configured_path[..]); }
    var home: u8[>..] = [];
    if !env("HOME", home) { env("USERPROFILE", home); }
    if home.len > 0 {
        for relative in [".local/bin", ".bun/bin", ".npm-global/bin", ".cargo/bin",
                         "AppData/Roaming/npm", "AppData/Local/pnpm"] {
            let dir = config::join_path(home[..], relative);
            append_path_entry(out, dir[..]);
        }
    }
    for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
        append_path_entry(out, dir);
    }
    if windows() {
        for dir in ["C:/Program Files/nodejs", "C:/Program Files/Git/bin"] {
            append_path_entry(out, dir);
        }
    }
}

fn find_on_path(command: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var search: u8[>..] = [];
    augmented_path(search);
    let separator: u8 = if windows() { ';' } else { ':' };
    for entry in split(search[..], separator) {
        if try_command_dir(entry[..], command, out) { return true; }
    }
    return false;
}

fn configured(name: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if !env(name, out) || out.len == 0 || out[..] == "none" || out[..] == "off" { out.clear(); return false; }
    if stat_kind(out[..], true) == 1 { return true; }
    out.clear();
    return false;
}

// Preserve an explicit executable value even when it is missing. Callers can
// then return a stable not-found result without silently selecting another
// provider from PATH.
fn declared(name: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if !env(name, out) || out.len == 0 || out[..] == "none" || out[..] == "off" {
        out.clear();
        return false;
    }
    return true;
}

// Only promote a previously responsive CLI if it is still discoverable.
// Explicit paths are authoritative even when their handshake fails.
fn codebuddy_candidates(pref: const Preference&, state: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var explicit = str(pref.binary[..]);
    if explicit.len > 0 || declared("ASTER_CODEBUDDY_BIN", explicit) {
        if stat_kind(explicit, true) == 1 { out.append(explicit); out.push(0); }
        return false;
    }
    var search = str(pref.search[..]);
    if search.len == 0 { augmented_path(search); }
    var preferred: u8[>..] = [];
    if state.len > 0 { store::read_bounded(config::join_path(state, "codebuddy.path"), 4096, preferred); }
    var rest: u8[>..] = [];
    var count = 0;
    for dir in split(search[..], if windows() { ';' } else { ':' }) {
        if count >= 8 { break; }
        var candidate: u8[>..] = [];
        if !path::is_abs(dir) || !try_command_dir(dir, "codebuddy", candidate) || candidate.len > 4096 { continue; }
        if candidate[..] == preferred[..] {
            if out.len == 0 { out.append(candidate); out.push(0); }
        } else {
            var duplicate = false;
            for previous in split(rest[..], 0) {
                if previous == candidate[..] { duplicate = true; break; }
            }
            if duplicate { continue; }
            rest.append(candidate);
            rest.push(0);
        }
        count++;
    }
    out.append(rest);
    let bundle = "/Applications/WorkBuddy.app/Contents/Resources/app.asar.unpacked/cli/bin/codebuddy";
    if !windows() && stat_kind(bundle, true) == 1 {
        for candidate in split(out[..], 0) { if candidate == bundle { return true; } }
        out.append(bundle);
        out.push(0);
    }
    return true;
}

fn resolve_binary(id: const u8[:], out: u8[>..]&, state: const u8[:]) -> bool {
    let pref = settings(state, id);
    return pref.enabled && resolve_path(id, out, pref, state);
}

fn resolve_path(id: const u8[:], out: u8[>..]&, pref: const Preference&, state: const u8[:]) -> bool {
    if id == "codebuddy" {
        var candidates: u8[>..] = [];
        codebuddy_candidates(pref, state, candidates);
        let first, _, _ = split_once(candidates[..], 0);
        out.clear();
        out.append(first);
        return out.len > 0;
    }
    if pref.binary.len > 0 {
        out.clear();
        out.append(pref.binary);
        return stat_kind(out, true) == 1;
    }
    out.clear();
    if id == "aster" { return false; }
    if id == "claude" {
        if configured("ASTER_CLAUDE_BIN", out) || configured("CLAUDE_BIN", out) { return true; }
        if find_on_path("claude", out) { return true; }
        var home: u8[>..] = [];
        if env("HOME", home) {
            let local = config::join_path(home[..], ".local/bin/claude");
            if stat_kind(local[..], true) == 1 { out.append(local[..]); return true; }
        }
        return false;
    }
    if id == "codex" {
        if declared("ASTER_CODEX_BIN", out) || declared("CODEX_BIN", out) {
            return stat_kind(out[..], true) == 1;
        }
        // The application bundle is the version shipped with the desktop
        // client and is checked before PATH, which may contain an older
        // Homebrew installation that cannot resume paginated threads.
        for candidate in [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex-cli/bin/codex"
        ] {
            if stat_kind(candidate, true) == 1 { out.append(candidate); return true; }
        }
        if find_on_path("codex", out) { return true; }
        return false;
    }
    if id == "gemini" {
        if configured("ASTER_GEMINI_BIN", out) || configured("GEMINI_BIN", out) { return true; }
        return find_on_path("gemini", out);
    }
    if id == "devin" {
        if configured("ASTER_DEVIN_BIN", out) || configured("DEVIN_BIN", out) { return true; }
        if find_on_path("devin", out) { return true; }
        for candidate in [
            "/Applications/Devin.app/Contents/Resources/app/extensions/windsurf/devin/bin/devin",
            "/Applications/Devin.app/Contents/Resources/app/extensions/windsurf/devin/bin/devin.exe"
        ] {
            if stat_kind(candidate, true) == 1 { out.append(candidate); return true; }
        }
        return false;
    }
    if configured(str("ASTER_", id, "_BIN")[..], out) { return true; }
    return find_on_path(id, out);
}

// Return the source of the selected Codex executable without guessing from
// arbitrary filenames. Explicit configuration remains authoritative.
fn codex_source(binary: const u8[:], out: u8[>..]&, state: const u8[:]) {
    out.clear();
    let pref = settings(state, "codex");
    if pref.binary.len > 0 && pref.binary[..] == binary { out.append("configured"); return; }
    var configured_path: u8[>..] = [];
    if env("ASTER_CODEX_BIN", configured_path) && configured_path == binary {
        out.append("configured");
        return;
    }
    configured_path.clear();
    if env("CODEX_BIN", configured_path) && configured_path == binary {
        out.append("configured");
        return;
    }
    for candidate in [
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        "/Applications/Codex.app/Contents/Resources/codex-cli/bin/codex"
    ] {
        if candidate == binary { out.append("bundled"); return; }
    }
    out.append("path");
}

fn append_codex_candidate(path: const u8[:], out: u8[>..]&, seen: u8[>..]&) {
    if path.len == 0 { return; }
    for existing in split(seen[..], 0) {
        if existing[..] == path { return; }
    }
    seen.append(path);
    seen.push(0);
    if out.len > 1 { out.push(','); }
    out.append(value::quoted(path)[..]);
}

// Return only declared Codex candidates in stable priority order. Explicit
// configuration suppresses fallbacks unless discovery explicitly requests alternatives. When
// no explicit executable is configured, the two declared bundle locations are
// followed by the existing augmented PATH resolver, with exact-path dedup.
fn codex_candidates(out: u8[>..]&, state: const u8[:], include_alternatives: bool = false) {
    out.clear();
    out.append("[");
    var seen: u8[>..] = [];
    let pref = settings(state, "codex");
    var explicit = str(pref.binary[..]);
    if explicit.len > 0 || declared("ASTER_CODEX_BIN", explicit) || declared("CODEX_BIN", explicit) {
        append_codex_candidate(explicit[..], out, seen);
        if !include_alternatives { out.append("]"); return; }
    }
    for candidate in [
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        "/Applications/Codex.app/Contents/Resources/codex-cli/bin/codex"
    ] {
        if stat_kind(candidate, true) == 1 { append_codex_candidate(candidate, out, seen); }
    }
    var search: u8[>..] = [];
    augmented_path(search);
    let separator: u8 = if windows() { ';' } else { ':' };
    for entry in split(search[..], separator) {
        var candidate: u8[>..] = [];
        if try_command_dir(entry[..], "codex", candidate) {
            append_codex_candidate(candidate[..], out, seen);
        }
    }
    out.append("]");
}

fn known(id: const u8[:]) -> bool {
    for item in ["aster", "claude", "codex", "gemini", "devin", "opencode", "cursor", "copilot", "goose", "cline", "kimi", "qwen-code", "droid", "amp", "auggie", "vibe", "kilo", "grok", "deepseek", "codebuddy", "pi"] {
        if id == item { return true; }
    }
    return false;
}

fn name(id: const u8[:]) -> const u8[:] {
    if id == "aster" { return "Aster"; }
    if id == "claude" { return "Claude Code"; }
    if id == "codex" { return "Codex"; }
    if id == "gemini" { return "Gemini CLI"; }
    if id == "devin" { return "Devin"; }
    if id == "opencode" { return "OpenCode"; }
    if id == "cursor" { return "Cursor"; }
    if id == "copilot" { return "GitHub Copilot"; }
    if id == "goose" { return "Goose"; }
    if id == "cline" { return "Cline"; }
    if id == "kimi" { return "Kimi Code"; }
    if id == "qwen-code" { return "Qwen Code"; }
    if id == "droid" { return "Factory Droid"; }
    if id == "codebuddy" { return "CodeBuddy"; }
    if id == "pi" { return "Pi"; }
    return id;
}

fn kind(id: const u8[:]) -> const u8[:] {
    if id == "claude" { return "claude"; }
    if id == "codex" { return "codex"; }
    return "acp";
}

fn is_acp(id: const u8[:]) -> bool { return id != "claude" && id != "codex"; }

fn find_aster(out: u8[>..]&) -> bool {
    out.clear();
    if env("ASTER_ACP_BIN", out) && out.len > 0 && out[..] != "none" && out[..] != "off" && stat_kind(out[..], true) == 1 { return true; }
    out.clear();
    var invoked: u8[>..] = [];
    var executable: u8[>..] = [];
    arg(0, invoked);
    if invoked.len > 0 && realpath(invoked, executable) && executable.len > 0 {
        let sibling = config::join_path(path::dir(executable[..]), "aster-acp");
        if stat_kind(sibling[..], true) == 1 { out.append(sibling[..]); return true; }
        let windows_sibling = config::join_path(path::dir(executable[..]), "aster-acp.exe");
        if stat_kind(windows_sibling[..], true) == 1 { out.append(windows_sibling[..]); return true; }
    }
    return false;
}

fn append_capabilities(id: const u8[:], out: u8[>..]&) {
    let image = id == "aster" || id == "claude" || id == "codex" || id == "gemini";
    let mid = id == "claude" || id == "codex";
    let resume = id == "aster" || id == "claude" || id == "codex";
    let listed = id == "aster" || id == "claude" || id == "codex";
    let fork = id == "claude" || id == "codex";
    let manage = id == "aster";
    format(out, "\"capabilities\":{\"imageInput\":", image,
        ",\"midTurnInput\":", mid, ",\"resume\":", resume,
        ",\"listSessions\":", listed,
        ",\"fork\":{\"whole\":", fork, ",\"atTurn\":false}",
        ",\"historyEdit\":{\"rollbackConversation\":false,\"rewindFiles\":false,\"previewRewindFiles\":false}",
        ",\"sideQuestion\":false",
        ",\"mentionTargets\":false,\"sessionManagement\":{\"rename\":", manage, ",\"delete\":", manage, ",\"archive\":", manage, ",\"autoTitle\":false}}");
}

root struct CodeBuddyProbe {
    binary: u8[>..] = [],
    version: u8[>..] = [],
    issue: u8[>..] = [],
}

fn append_agent(id: const u8[:], product: const u8[:], out: u8[>..]&, pref: const Preference&, state: const u8[:], probe: const CodeBuddyProbe&) {
    var binary: u8[>..] = [];
    if id == "codebuddy" { binary.append(probe.binary); }
    let installed = id == "aster" || binary.len > 0 || resolve_path(id, binary, pref, state);
    let issue = if id == "codebuddy" { probe.issue[..] } else { "" };
    let version = if id == "codebuddy" && probe.version.len > 0 { value::quoted(probe.version) } else { str("null") };
    let path_json: u8[>..] = if installed && id != "aster" { value::quoted(binary[..]) } else if id == "aster" {
        var aster: u8[>..] = [];
        if find_aster(aster) { value::quoted(aster[..]) } else { str("\"aster-acp\"") }
    } else { str("null") };
    let error_json: u8[>..] = if issue.len > 0 { value::quoted(issue) } else if installed { str("null") } else {
        value::quoted(str("Command not found: ", if id == "qwen-code" { "qwen" } else { id })[..])
    };
    format(out, "{\"id\":", value::quoted(id)[..], ",\"name\":", value::quoted(if id == "aster" { product } else { name(id) })[..],
        ",\"kind\":", value::quoted(kind(id))[..], ",\"installed\":", installed,
        ",\"path\":", path_json[..], ",\"version\":", version[..], ",\"auth\":{\"state\":\"",
        if id == "aster" { "ok" } else { "unknown" }, "\",\"methods\":[],\"account\":null},");
    append_capabilities(id, out);
    format(out, ",\"error\":", error_json[..], ",\"rateLimits\":[],\"rateLimitsUpdatedAt\":null}");
}

fn agents_json(product: const u8[:], out: u8[>..]&, state: const u8[:], probe: const CodeBuddyProbe&) {
    var prefs: Preference[>..] = [];
    read_preferences(state, prefs);
    out.clear();
    out.append("{\"agents\":[");
    var first = true;
    for id in ["aster", "claude", "codex", "gemini", "devin", "opencode", "cursor", "copilot", "goose", "cline", "kimi", "qwen-code", "droid", "amp", "auggie", "vibe", "kilo", "grok", "deepseek", "codebuddy", "pi"] {
        if !first { out.push(','); }
        first = false;
        append_agent(id, product, out, preference(prefs, id), state, probe);
    }
    out.append("]}");
}

fn append_argv(id: const u8[:], binary: const u8[:], cwd: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    out.append(binary);
    out.push(0);
    if id == "gemini" || id == "codebuddy" { out.append("--acp\0"); }
    else if id == "devin" { out.append("acp\0--process-model\0in-process\0"); }
    else if id == "opencode" || id == "cursor" || id == "goose" || id == "cline" || id == "kimi" { out.append("acp\0"); }
    else if id == "qwen-code" { out.append("--acp\0"); }
    else if id == "droid" { out.append("exec\0--output-format\0acp-daemon\0"); }
    else if id == "aster" {
        out.append("--cwd\0"); out.append(cwd); out.push(0);
        out.append("--always-approve\0");
    }
    out.push(0);
    return out.len > 1;
}

fn append_claude_argv(binary: const u8[:], session_id: const u8[:], model: const u8[:], mode: const u8[:], out: u8[>..]&,
                      resume: bool = false, fork_from: const u8[:] = "") {
    out.clear();
    out.append(binary); out.push(0);
    out.append("-p\0--input-format\0stream-json\0--output-format\0stream-json\0--verbose\0");
    out.append("--include-partial-messages\0--permission-prompts\0host\0--permission-prompt-tool=stdio\0");
    out.append("--allow-dangerously-skip-permissions\0--include-hook-events\0--replay-user-messages\0--forward-subagent-text\0");
    if fork_from.len > 0 {
        out.append("--resume\0"); out.append(fork_from); out.push(0);
        out.append("--fork-session\0");
        if session_id.len > 0 { out.append("--session-id\0"); out.append(session_id); out.push(0); }
    } else if resume && session_id.len > 0 {
        out.append("--resume\0"); out.append(session_id); out.push(0);
    } else if session_id.len > 0 { out.append("--session-id\0"); out.append(session_id); out.push(0); }
    if model.len > 0 { out.append("--model\0"); out.append(model); out.push(0); }
    if mode.len > 0 { out.append("--permission-mode\0"); out.append(mode); out.push(0); }
    out.push(0);
}

fn append_codex_argv(binary: const u8[:], out: u8[>..]&) {
    out.clear(); out.append(binary); out.append("\0app-server\0\0");
}
