// The main thread serializes JSON-RPC output and owns all mutable session state.
// Blocking model work and partial input frames must never block each other.
import std;
import aster_web.circuit;
import os;
import json;
import sync;
import channel;
import aster_core;
import aster_vec;
import aster_os;
import .protocol;
import .connections;
import .dispatch;
import .history;
import .discovery;
import .suggestions;
import .btw;
import .retention;
import .maintenance;
import .unattended;
import .repeats;
import .media;

const BUILD_ID = "unpaired-k-development";

thread_fn read_frames() {
    var line: u8[>..] = [];
    var chunk: u8[16384] = [0; 16384];
    loop {
        let n = duplex::stdin_chunk(chunk[..]);
        if n <= 0 {
            if n < 0 { line.clear(); }
            break;
        }
        var cursor = 0;
        while cursor < n {
            let status = frames::consume(line, chunk[..n], cursor);
            if status < 0 {
                agent::post(agent::Event { kind: agent::OVERSIZE, .. });
                return;
            }
            if status == 1 {
                agent::post(agent::Event { kind: agent::INPUT, data: line[..], .. });
                line.clear();
            }
        }
    }
    agent::post(agent::Event { kind: agent::CLOSED, data: line[..], .. });
}

fn serve(server: Server&, cat: config::Catalog&) {
    let started = clock_ns();
    qlimit<agent::Event>(128);
    // The runtime may return worker id 0. Reserve the first worker for the
    // lifetime of the server before using 0 as an empty slot in its tables.
    let reader = thread_spawn(read_frames);
    var memory_view = memory::View { keep_files: true, .. };
    defer memory::close_sources(memory_view);
    var collection = avec::Collection { .. };
    phases::finish(server.trace, "stdio_ready", started);
    while !server.reader_done || server.running > 0 || server.searching > 0 || server.catalog_thread != 0 || server.discovering > 0 || server.opening > 0 {
        let timeout = if !server.reader_done && server.repeats.len > 0 { repeat_deadline(server, cat) } else { 60000 };
        let event, available = qget<agent::Event>(timeout);
        if !available { continue; }
        if event.kind == agent::INPUT { dispatch_with(server, cat, event.data, memory_view, collection); refresh_model(server, cat); }
        else if event.kind == agent::MCP_RESULT { finish_peers(server, cat, event); refresh_model(server, cat); }
        else if event.kind == agent::MODEL_RESULT { discovered_model(server, cat, event); }
        else if event.kind == agent::HISTORY_RESULT { history_result(server, event); }
        else if event.kind == agent::BTW_RESULT { side_result(server, event); }
        else if event.kind == agent::SUGGESTION_RESULT { finish_suggestion(server, event); }
        else if event.kind == agent::TITLE_RESULT { finish_title(server, event, cat.sessions_dir); }
        else if event.kind == agent::EXTRACT_RESULT { finish_memory(server, event, cat.sessions_dir); }
        else if event.kind == agent::WORKTREE_RESULT { finish_worktree(server, event); }
        else if event.kind == agent::CATALOG_RESULT {
            thread_wait(server.catalog_thread);
            server.catalog_thread = 0;
            if event.owner == 1 { send_result(event.key, event.data); }
            else { failure(event.key, -32603, "Internal error", "session catalog could not be read"); }
        } else if event.kind == agent::STATUS_RESULT {
            thread_wait(server.status_threads[event.owner]);
            server.status_threads[event.owner] = 0;
            server.searching--;
            send_result(event.key, event.data);
        } else if event.kind == agent::SEARCH_RESULT {
            server.searching--;
            send_result(event.key, event.data);
        } else if event.kind == agent::CLOSED {
            if event.data.len > 0 { validate_eof(event.data); }
            server.reader_done = true;
            clear_side(server, -1);
            for job in server.suggestions { if job.thread != 0 { sync::cancel_token_cancel(job.cancel); } }
            for pending in server.groups { if pending.thread != 0 { sync::cancel_token_cancel(pending.cancel); } }
            for s, i in server.sessions {
                if s.active { cancel_active(server.sessions[i]); }
                for child in s.family.children { retention::cancel(child.gate, child.stop); }
            }
        } else if event.kind == agent::OVERSIZE {
            write_stderr("ACP frame exceeds 64 MiB\n");
            exit(2);
        } else { worker_event(server, cat, event); }
        // All prompt paths (including queued work) transfer ownership at
        // this event boundary before the next frame can be consumed.
        for start in server.starts {
            server.sessions[start.run.owner].thread = if start.media {
                thread_spawn(media_worker, copy(start.run), copy(start.job.text))
            } else { thread_spawn(agent::worker, copy(start.run), copy(start.job)) };
        }
        server.starts.clear();
    }
    thread_wait(reader);
    for s in server.sessions { breaker::dispose(s.circuit); }
    if server.search.id != 0 {
        channel::close(server.search);
        thread_wait(server.index_thread);
        channel::release(server.search);
    }
}

fn usage() {
    write_stderr(str("Usage: aster-acp [--configured-models-only] [--desktop-catalog] [--unavailable-provider ID] ",
        "[--provider-file JSON] [--list-provider-settings] [--cwd DIR] [--config FILE] [--config-overlay FILE]... ",
        "[--model provider/model] [--reasoning-effort LEVEL] [--deny-account-imports | --import-accounts grok,cursor,codex,quark] [--plugin-store DIR]\n",
        "       aster-acp --list-workspace-mcp | --trust-workspace-mcp <ID|all> [--cwd DIR]\n",
        "       aster-acp --unattended [--max-execution-ms MS] [--reasoning-effort LEVEL] ",
        "[--engineering-policy engineering-v1|engineering-v2|engineering-v3|engineering-v4|none] ",
        "[--goal-continuation|--no-goal-continuation] [--result-file FILE] [--cwd DIR] [--config FILE] [--model provider/model]\n",
        "New interactive sessions use engineering-v4. Unattended defaults to engineering-v1. Explicit goals use bounded continuation.\n",
        "Speaks Agent Client Protocol on stdio over aster-core ", VERSION, ".\n"));
}

fn option_error(detail: const u8[:]) {
    write_stderr(str("Error: ", detail, "\n"));
    exit(1);
}

fn required_option(flag: const u8[:]) -> const u8[:] {
    if flag == "--unavailable-provider" { return "missing unavailable provider"; }
    if flag == "--provider-file" { return "missing provider file action"; }
    if flag == "--trust-workspace-mcp" { return "--trust-workspace-mcp requires an id prefix or `all`"; }
    if flag == "--max-execution-ms" { return "--max-execution-ms requires a value"; }
    if flag == "--reasoning-effort" { return "--reasoning-effort requires a level"; }
    if flag == "--engineering-policy" { return "--engineering-policy requires a policy name"; }
    if flag == "--result-file" { return "--result-file requires a path"; }
    if flag == "--plugin-store" { return "--plugin-store requires a path"; }
    if flag == "--cwd" { return "--cwd requires a path"; }
    if flag == "--config" { return "--config requires a path"; }
    if flag == "--config-overlay" { return "--config-overlay requires a path"; }
    if flag == "--import-accounts" { return "--import-accounts requires a list such as cursor,grok"; }
    if flag == "--model" || flag == "-m" { return "--model requires a value"; }
    return "";
}

fn main() {
    if arg_count() == 2 {
        var mode: u8[>..] = [];
        arg(1, mode);
        if mode[..] == "--internal-program-worker" { programs::worker(); return; }
    }
    var server = Server { .. };
    var cat = config::Catalog { .. };
    var directory: u8[>..] = [];
    var native_store: u8[>..] = [];
    var config_path: u8[>..] = [];
    var selected: u8[>..] = [];
    var list_mcp = false;
    var settings = false;
    var has_cli_imports = false;
    var provider_action: u8[>..] = [];
    var trust_id: u8[>..] = [];
    var overlays: u8[][>..] = [];
    var unavailable: u8[][>..] = [];
    var i = 1;
    while i < arg_count() {
        var flag: u8[>..] = [];
        arg(i, flag);
        i++;
        if flag[..] == "--version" || flag[..] == "-V" { print(VERSION); return; }
        if flag[..] == "--help" || flag[..] == "-h" { usage(); return; }
        if flag[..] == "--build-id" && i == 2 { print(BUILD_ID); return; }
        if flag[..] == "--third-party-notices" {
            print(embed_file("../../third_party/quickjs-ng-LICENSE"));
            print("\nK runtime\n", embed_file("../../third_party/klang-LICENSE"));
            print(embed_file("../../third_party/klang-NOTICE"));
            print(embed_file("../../third_party/klang-LICENSE-APACHE"));
            print("\nOpenSSL (statically linked in musl builds)\n", embed_file("../../third_party/openssl-LICENSE"));
            return;
        }
        if flag[..] == "--list-workspace-mcp" { list_mcp = true; continue; }
        if flag[..] == "--list-provider-settings" { settings = true; continue; }
        if flag[..] == "--configured-models-only" { cat.configured_only = true; continue; }
        if flag[..] == "--deny-account-imports" { cat.deny_imports = true; continue; }
        if flag[..] == "--desktop-catalog" { cat.desktop = true; continue; }
        if flag[..] == "--studio-documents" { server.documents = true; continue; }
        if flag[..] == "--unattended" { server.unattended = true; continue; }
        if flag[..] == "--goal-continuation" || flag[..] == "--no-goal-continuation" {
            server.requires_unattended = true;
            server.continuation = flag[..] == "--goal-continuation";
            continue;
        }
        let missing = required_option(flag);
        if missing.len == 0 {
            // Do not echo positional data, option values or control characters.
            var safe = starts_with(flag, "-") && flag.len <= 128;
            for ch in flag {
                if (ch < 'A' || ch > 'Z') && (ch < 'a' || ch > 'z') && (ch < '0' || ch > '9') && ch != '-' && ch != '_' { safe = false; }
            }
            if safe { option_error(str("unknown argument: ", flag[..])); }
            option_error("unknown argument");
        }
        if flag[..] == "--provider-file" && provider_action.len != 0 { option_error("duplicate provider file command"); }
        if i >= arg_count() { option_error(missing); }
        var val: u8[>..] = [];
        arg(i, val);
        i++;
        if flag[..] == "--provider-file" {
            if val.len == 0 || provider_action.len > 0 { exit(2); }
            provider_action.append(val[..]);
        }
        else if flag[..] == "--trust-workspace-mcp" {
            if val.len == 0 || trust_id.len != 0 { exit(2); }
            trust_id.append(val[..]);
        }
        else if flag[..] == "--plugin-store" {
            if native_store.len != 0 || val.len == 0 { write_stderr("Invalid plugin store\n"); exit(2); }
            native_store.append(val[..]);
        }
        else if flag[..] == "--cwd" { directory.clear(); directory.append(val[..]); }
        else if flag[..] == "--config" { config_path.clear(); config_path.append(val[..]); }
        else if flag[..] == "--config-overlay" { overlays.push(val[..]); }
        else if flag[..] == "--import-accounts" {
            has_cli_imports = true;
            if !config::cli_accounts(cat.imports, val) { write_stderr("Invalid account source\n"); exit(2); }
        }
        else if flag[..] == "--unavailable-provider" { unavailable.push(val[..]); }
        else if flag[..] == "--model" || flag[..] == "-m" { selected.clear(); selected.append(val[..]); }
        else if !launch_option(server, flag, val) { write_stderr("Invalid ACP option\n"); exit(2); }
    }
    if cat.deny_imports && has_cli_imports {
        option_error("--deny-account-imports conflicts with --import-accounts");
    }
    if provider_action.len > 0 {
        if settings || list_mcp || trust_id.len != 0 || server.unattended || server.requires_unattended { exit(2); }
        let report = provider_file::operation(config_path, provider_action);
        if report.len == 0 { write_stderr("Cannot inspect or edit provider file. Check the revision and configuration.\n"); exit(2); }
        print(report);
        return;
    }
    if server.unattended && cat.desktop { exit(2); }
    if directory.len == 0 { cwd(directory); }
    var resolved: u8[>..] = [];
    if !realpath(directory, resolved) || !is_dir(resolved) || resolved.len > 3800 { write_stderr("Invalid ACP working directory\n"); exit(2); }
    server.workspace.append(resolved[..]);
    if server.requires_unattended && !server.unattended {
        option_error("--max-execution-ms, --engineering-policy, --goal-continuation, --no-goal-continuation and --result-file require --unattended");
    }
    if server.unattended && (server.documents || native_store.len > 0) {
        option_error("--unattended does not combine with Studio host flags");
    }
    if server.unattended {
        if !private_run(server) { write_stderr("Cannot create a private state directory\n"); exit(2); }
        if server.effort.len == 0 { server.effort.append("max"); }
    } else { server.state.append(config::join_path(resolved, ".aster")); }
    var timeout: u8[>..] = [];
    if env("ASTER_PERMISSION_ASK_TIMEOUT_SECS", timeout) {
        let seconds, ok = parse_int(timeout);
        if ok && seconds >= 0 { server.timeout_sec = seconds; }
    }
    phases::prepare(server.trace);
    if settings {
        let source = provider_file::configured_path(config_path);
        if stat_kind(source, false) == 0 && overlays.len == 0 { return; }
    }
    let config_start = clock_ns();
    config::load(cat, server.workspace, config_path, overlays);
    phases::finish(server.trace, "config_load", config_start, "", "", str("success=", cat.error.len == 0));
    if list_mcp || trust_id.len > 0 {
        if (list_mcp && trust_id.len > 0) || cat.error.len > 0 || !mcp::cli(server.workspace, cat, trust_id) {
            write_stderr("Could not resolve workspace MCP declaration.\n");
            exit(2);
        }
        return;
    }
    accounts::load(cat);
    if settings {
        if cat.error.len > 0 { write_stderr("Cannot load provider settings\n"); exit(2); }
        for i in cat.providers.len {
            let entry = provider_file::settings(cat, i);
            if entry.len > 0 { print(entry); }
        }
        return;
    }
    for name in unavailable {
        for provider, n in cat.providers {
            if name == provider.id[..] { cat.providers[n].unavailable = true; }
        }
    }
    config::select_default(cat);
    if cat.error.len == 0 && cat.current < 0 && cat.preferred.len > 0 && cat.models.len == 0 && !cat.configured_only {
        format(cat.error, "Cannot load trusted ACL configuration. Default model ", cat.preferred[..], " is not declared. Check ~/.aster/config.acl or ASTER_CONFIG.");
    }
    if selected.len > 0 {
        cat.current = config::lookup(cat, selected);
        if cat.current < 0 && cat.error.len == 0 { cat.error.append("Unknown launch model"); }
    }
    defer { for handle in server.plugin_leases { filelock::release(handle); } }
    if native_store.len > 0 {
        if !plugin::attach(native_store, directory, resolved, server.plugins, server.plugin_leases, server.surfaces) {
            write_stderr("Native plugin selection unavailable\n");
            exit(2);
        }
        for surface in server.surfaces {
            if surface.kind == "tool" && tools::action(surface.name) != -1 {
                write_stderr("Plugin conflicts with a reserved tool\n");
                exit(2);
            }
            if surface.kind == "mcp" && !plugin::project_mcp(server.plugins, surface, cat.connectors) {
                write_stderr("Native plugin MCP declaration is invalid\n");
                exit(2);
            }
        }
    }
    if server.effort.len == 0 { server.effort = cat.effort; }
    serve(server, cat);
}
