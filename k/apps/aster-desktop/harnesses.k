// Local harness discovery shared by the K Desktop Host and its launchers.
namespace desktopharness;

import std;
import os;
import path;
import json;
import aster_core.store_files;
import aster_core.config;
import aster_core.value;

// Only locally validated model selections are replayed. Old settings records
// may contain arbitrary command-line arguments and must never be launched.
fn startup_model(state: const u8[:], model: u8[>..]&) -> bool {
    let file = config::join_path(state, "desktop-settings.jsonl");
    if stat_kind(file, false) == 0 { return true; }
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 1048576, raw) { return false; }
    for line in split(raw, '\n') {
        if line.len == 0 { continue; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let record, err = json::parse(line, nodes, decoded);
        if err.len > 0 { return false; }
        if !value::flag(record, "startupModelV1") { continue; }
        let patch = json::member(json::member(record, "params"), "patch");
        if !model_patch(patch, model) { return false; }
    }
    return true;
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

fn resolve_binary(id: const u8[:], out: u8[>..]&) -> bool {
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
        if configured("ASTER_CODEX_BIN", out) || configured("CODEX_BIN", out) { return true; }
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

fn append_agent(id: const u8[:], product: const u8[:], out: u8[>..]&) {
    var binary: u8[>..] = [];
    let installed = id == "aster" || resolve_binary(id, binary);
    let path_json: u8[>..] = if installed && id != "aster" { value::quoted(binary[..]) } else if id == "aster" {
        var aster: u8[>..] = [];
        if find_aster(aster) { value::quoted(aster[..]) } else { str("\"aster-acp\"") }
    } else { str("null") };
    let error_json: u8[>..] = if installed { str("null") } else {
        value::quoted(str("Command not found: ", if id == "qwen-code" { "qwen" } else { id })[..])
    };
    format(out, "{\"id\":", value::quoted(id)[..], ",\"name\":", value::quoted(if id == "aster" { product } else { name(id) })[..],
        ",\"kind\":", value::quoted(kind(id))[..], ",\"installed\":", installed,
        ",\"path\":", path_json[..], ",\"version\":null,\"auth\":{\"state\":\"",
        if installed { "ok" } else { "unknown" }, "\",\"methods\":[],\"account\":null},");
    append_capabilities(id, out);
    format(out, ",\"error\":", error_json[..], ",\"rateLimits\":[],\"rateLimitsUpdatedAt\":null}");
}

fn agents_json(product: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append("{\"agents\":[");
    var first = true;
    for id in ["aster", "claude", "codex", "gemini", "devin", "opencode", "cursor", "copilot", "goose", "cline", "kimi", "qwen-code", "droid", "amp", "auggie", "vibe", "kilo", "grok", "deepseek", "codebuddy", "pi"] {
        if !first { out.push(','); }
        first = false;
        append_agent(id, product, out);
    }
    out.append("]}");
}

fn append_argv(id: const u8[:], binary: const u8[:], cwd: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    out.append(binary);
    out.push(0);
    if id == "gemini" { out.append("--acp\0"); }
    else if id == "devin" { out.append("acp\0--process-model\0in-process\0"); }
    else if id == "opencode" || id == "cursor" || id == "goose" || id == "cline" || id == "kimi" || id == "codebuddy" { out.append("acp\0"); }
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
