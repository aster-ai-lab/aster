// The main thread serializes JSON-RPC output and owns all mutable session state.
// Blocking model work and partial input frames must never block each other.
import std;
import .aster_server;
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

fn usage() {
    write_stderr(str("Usage: aster-acp [--configured-models-only] [--desktop-catalog] [--unavailable-provider ID] ",
        "[--provider-file JSON] [--list-provider-settings] [--cwd DIR] [--config FILE] [--config-overlay FILE]... ",
        "[--model provider/model] [--reasoning-effort LEVEL] [--deny-account-imports | --strict-isolation | --import-accounts grok,cursor,codex,quark] [--plugin-store DIR]\n",
        "       aster-acp --list-workspace-mcp | --trust-workspace-mcp <ID|all> [--cwd DIR]\n",
        "       aster-acp --unattended [--max-execution-ms MS] [--reasoning-effort LEVEL] ",
        "[--engineering-policy engineering-v1|engineering-v2|engineering-v3|engineering-v4|none] ",
        "[--goal-continuation|--no-goal-continuation] [--result-file FILE] [--cwd DIR] [--config FILE] [--model provider/model]\n",
        "New interactive sessions use engineering-v4. Unattended defaults to engineering-v1. Explicit goals use bounded continuation.\n",
        "Speaks Agent Client Protocol on stdio over aster-core ", ACP_VERSION, ".\n"));
}

fn option_error(detail: const u8[:]) {
    write_stderr(str("Error: ", detail, "\n"));
    exit(1);
}

fn required_option(flag: const u8[:]) -> const u8[:] {
    if flag == "--unavailable-provider" { return "missing unavailable provider"; }
    if flag == "--provider-file" { return "missing provider file action"; }
    if flag == "--trust-workspace-mcp" { return "--trust-workspace-mcp requires an id prefix or `all`"; }
    if flag == "--max-turns" { return "--max-turns requires a positive count"; }
    if flag == "--max-execution-ms" { return "--max-execution-ms requires a value"; }
    if flag == "--reasoning-effort" { return "--reasoning-effort requires a level"; }
    if flag == "--engineering-policy" { return "--engineering-policy requires a policy name"; }
    if flag == "--result-file" { return "--result-file requires a path"; }
    if flag == "--tools" || flag == "--disallowed-tools" { return "missing tool list"; }
    if flag == "--plugin-store" { return "--plugin-store requires a path"; }
    if flag == "--cwd" { return "--cwd requires a path"; }
    if flag == "--config" { return "--config requires a path"; }
    if flag == "--config-overlay" { return "--config-overlay requires a path"; }
    if flag == "--import-accounts" { return "--import-accounts requires a list such as cursor,grok"; }
    if flag == "--model" || flag == "-m" { return "--model requires a value"; }
    return "";
}

fn main() {
    var values: u8[][>..] = [];
    if !product::arguments(values) { option_error("invalid command line"); }
    var argv: u8[:][>..] = [];
    for value in values { argv.push(value); }
    if argv.len == 2 {
        let mode = argv[1];
        if mode[..] == "--internal-program-worker" { programs::worker(); return; }
    }
    var server = Server { .. };
    var cat = config::Catalog { .. };
    if config::env_flag("ASTER_STRICT_ISOLATION") { config::enable_strict_isolation(cat); }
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
    while i < argv.len {
        let flag = argv[i];
        i++;
        if flag[..] == "--version" || flag[..] == "-V" { print(ACP_VERSION); return; }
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
        if flag[..] == "--always-approve" { server.default_yolo = true; continue; }
        if flag[..] == "--no-always-approve" { server.default_yolo = false; continue; }
        if flag[..] == "--configured-models-only" { cat.configured_only = true; continue; }
        if flag[..] == "--deny-account-imports" { cat.deny_imports = true; continue; }
        if flag[..] == "--strict-isolation" {
            config::enable_strict_isolation(cat);
            if !setenv("ASTER_STRICT_ISOLATION", "1") { option_error("Cannot enable strict isolation"); }
            continue;
        }
        if flag[..] == "--desktop-catalog" { cat.desktop = true; continue; }
        if flag[..] == "--disable-web-search" { server.disable_web_search = true; continue; }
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
        if i >= argv.len { option_error(missing); }
        let val = argv[i];
        i++;
        if flag[..] == "--max-turns" {
            if server.max_turns != 0 { option_error("duplicate turn limit"); }
            server.max_turns = agent::turn_limit(val);
            if server.max_turns == 0 { option_error("invalid turn limit"); }
        }
        else if flag[..] == "--tools" || flag[..] == "--disallowed-tools" {
            let deny = flag[..] == "--disallowed-tools";
            if (!deny && server.tool_filter.allowed.len > 0) || !tools::select_tools(server.tool_filter, val, deny) {
                option_error("invalid tool list");
            }
        }
        else if flag[..] == "--provider-file" {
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
        option_error(if cat.strict_isolation { "--strict-isolation conflicts with --import-accounts" } else { "--deny-account-imports conflicts with --import-accounts" });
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
    if cat.strict_isolation {
        var isolated_home: u8[>..] = [];
        if (!env("ASTER_HOME", isolated_home) || isolated_home.len == 0) && server.state.len > 0 {
            if !setenv("ASTER_HOME", server.state[..]) { option_error("Cannot create strict isolation state"); }
        }
    }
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
    // These slots are only for initial ACL resolution. A tool must never inherit them.
    if cat.desktop {
        for n in 32 { unsetenv(str("ASTER_DESKTOP_KEY_", n)[..]); }
    }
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
    acprun::serve(server, cat);
}
