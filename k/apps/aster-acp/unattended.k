import std;
import .transport;
import os;
import path;
import json;
import sync;
import aster_core;
import .protocol;

fn under_root(pathname: const u8[:], root: const u8[:]) -> bool {
    return root.len > 0 && starts_with(pathname, root) && (root.len == pathname.len || path::is_sep(root[root.len - 1]) || path::is_sep(pathname[root.len]));
}

// The result file belongs to the launcher. Tool effects and logs have a
// separate lifetime from workspace files and from temporary build artifacts.
fn private_run(server: Server&) -> bool {
    var system: u8[>..] = [];
    host_os(system);
    var bases: u8[][>..] = [];
    var tmp: u8[>..] = [];
    var resolved_tmp: u8[>..] = [];
    if !env("TMPDIR", tmp) && !env("TEMP", tmp) { tmp.append("/tmp"); }
    realpath(tmp, resolved_tmp);
    let home = config::home();
    var data: u8[>..] = [];
    if system[..] == "windows" {
        if env("LOCALAPPDATA", data) { bases.push(config::join_path(data, "Aster/State/unattended-runs")[..]); }
    } else if system[..] == "macos" || system[..] == "darwin" {
        if home.len > 0 { bases.push(config::join_path(home, "Library/Application Support/Aster/State/unattended-runs")[..]); }
    } else {
        if env("XDG_RUNTIME_DIR", data) { bases.push(config::join_path(data, "aster-host-state")[..]); }
        data.clear();
        if env("XDG_STATE_HOME", data) { bases.push(config::join_path(data, "aster/unattended-runs")[..]); }
        if home.len > 0 { bases.push(config::join_path(home, ".local/state/aster/unattended-runs")[..]); }
    }
    let fallback = config::join_path(resolved_tmp, ".aster-host-state");
    if resolved_tmp.len > 0 { bases.push(fallback[..]); }
    for base in bases {
        if base.len > 3650 || !path::is_abs(base) || under_root(base, server.workspace) || under_root(server.workspace, base) { continue; }
        if !make_dir_all(base) || stat_kind(base, false) != 2 { continue; }
        var resolved: u8[>..] = [];
        if !realpath(base, resolved) || resolved.len > 3650 || under_root(resolved, server.workspace) || under_root(server.workspace, resolved) { continue; }
        if base != fallback[..] && under_root(resolved, resolved_tmp) { continue; }
        let root = config::join_path(resolved, str("run-", store::unique()[..]));
        if !os_detail::make_dir_exclusive(root) || !chmod(root, 448) { continue; }
        server.state.append(root[..]);
        return true;
    }
    return false;
}

fn launch_option(server: Server&, name: const u8[:], argval: const u8[:]) -> bool {
    if argval.len == 0 || !config::clean(argval) { return false; }
    if name == "--reasoning-effort" {
        for level in ["none", "minimal", "low", "medium", "high", "xhigh", "max"] {
            if level == argval { server.effort.clear(); server.effort.append(level); return true; }
        }
        return false;
    }
    server.requires_unattended = true;
    if name == "--result-file" {
        if argval.len > server.result_file.cap { return false; }
        server.result_file.clear();
        server.result_file.append(argval);
        return true;
    }
    if name == "--max-execution-ms" {
        let n, ok = parse_int(argval);
        if !ok || n <= 0 || n > 9223372036854 { return false; }
        server.budget_ms = n;
        return true;
    }
    if name == "--engineering-policy" {
        for policy_name, i in ["none", "engineering-v1", "engineering-v2", "engineering-v3", "engineering-v4"] {
            if argval == policy_name { server.engineering = i; return true; }
        }
    }
    return false;
}

thread_fn deadline(token: sync::CancelToken, done: sync::CancelToken, expired: sync::CancelToken, ms: i64) {
    if !sync::cancel_token_wait_done(done, ms) {
        sync::cancel_token_cancel(expired);
        sync::cancel_token_cancel(token);
    }
}

fn write_terminal(server: const Server&, session: const Session&, event: const agent::Event&, expired: bool, provider: const u8[:]) -> bool {
    if !server.unattended || server.result_file.len == 0 { return true; }
    let usage = event.usage;
    let status = usage.last_status;
    let lost = event.kind == agent::ERROR && event.data == effects::UNAVAILABLE;
    let success = !expired && event.kind == agent::FINISHED && event.key == "end_turn";
    var reason = str("");
    var detail = str("");
    if lost { reason.append("fact_store_unavailable"); detail.append("Durable fact store unavailable"); }
    else if expired { reason.append("deadline_exceeded"); detail.append("Aster Code execution deadline exceeded"); }
    else if success { reason.append("agent_end"); }
    else if event.kind == agent::FINISHED && event.key == "unresolved" {
        reason.append("background_observation_incomplete");
        detail.append(event.data);
    }
    else {
        if status == 429 || status >= 500 { reason.append("retryable_external"); }
        else if status >= 400 { reason.append("provider_rejected"); }
        else if event.kind == agent::ERROR && starts_with(event.key, "{\"kind\":\"tool_effect_unresolved\"") { reason.append("tool_effect_unresolved"); }
        else { reason.append("execution_failed"); }
        if event.kind == agent::ERROR { detail.append(event.data); } else { detail.append(event.key); }
    }
    let outcome = if success { "succeeded" } else if expired && !lost { "timed_out" } else { "failed" };
    var record = str("{\"schema\":\"aster.code.terminal-bench-result.v1\",\"outcome\":\"", outcome, "\",\"reason\":\"", reason[..],
        "\",\"terminalEvent\":true,\"exitCode\":", if success { 0 } else { 1 }, ",\"durationMs\":", (clock_ns() - session.started) / 1000000,
        ",\"turns\":", usage.calls, ",\"toolCalls\":", usage.tools, ",\"successfulToolCalls\":", usage.successes,
        ",\"artifactEvidenceCount\":", usage.evidence, ",\"errorCount\":", usage.errors + (if success { 0 } else { 1 }),
        ",\"gateContinuationCount\":", usage.continuations, ",\"hostGateBindCount\":", usage.binds,
        ",\"inputTokens\":", usage.input, ",\"outputTokens\":", usage.output,
        ",\"cachedReadTokens\":", usage.cached, ",\"totalTokens\":", usage.input + usage.output);
    if status >= 400 { format(record, ",\"provider\":", value::quoted(provider)[..], ",\"providerStatus\":", status); }
    if detail.len > 0 { format(record, ",\"lastError\":", value::quoted(detail)[..]); }
    record.append("}\n");
    let parent = path::dir(server.result_file);
    if !make_dir_all(parent) || stat_kind(parent, false) != 2 { return false; }
    return store::write_private(server.result_file, record);
}

fn lost_store(s: const Session&) {
    notify_for(s.connection, "_aster/turn/outcome", str("{\"sessionId\":\"", s.id[..], "\",\"outcome\":{\"terminal\":\"fact_store_unavailable\",\"status\":\"failed\"}}"));
    wire::emit(str("{\"jsonrpc\":\"2.0\",\"id\":", s.request_id[..], ",\"error\":{\"code\":-32042,\"message\":\"Durable fact store unavailable\",\"data\":{\"code\":\"fact_store_unavailable\",\"retryable\":false,\"message\":\"Durable fact store unavailable\"}}}"), s.request_id);
}
