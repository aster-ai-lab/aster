namespace memorycmd;
import std;
import .memory_key;
import path;
import os;
import sync;
import toml;
import .plugin_config;
import aster_core.config_paths;
import aster_core.git_tool;
import aster_core.store_files;
import .options;
import .command_help;

const USAGE = "aster memory clear [OPTIONS]";

fn version_two(home: const u8[:]) -> bool, bool {
    let file = config::join_path(home, "config.toml");
    if stat_kind(file, false) == 0 { return false, true; }
    var raw: u8[>..] = [];
    var doc = toml::Doc { .. };
    if !store::read_bounded(file, 1048576, raw) || pluginprefs::parse(raw, doc) < 0 { return false, false; }
    let enabled, present = toml::get_bool(doc, "memory_v2.enabled");
    if toml::has(doc, "memory_v2.enabled") && !present { return false, false; }
    if enabled && toml::has(doc, "memory_v2.file_writes_enabled") {
        let allowed, valid = toml::get_bool(doc, "memory_v2.file_writes_enabled");
        if !valid || !allowed { return true, false; }
    }
    return present && enabled, true;
}

fn clear(workspace: bool, global: bool, yes: bool) -> i32 {
    let home = store::product_home();
    if !path::is_abs(home) || (stat_kind(home, false) != 0 && stat_kind(home, false) != 2) {
        write_stderr("Error: Invalid Aster home directory\n");
        return 1;
    }
    let v2, ok = version_two(home);
    if !ok { write_stderr("Error: Cannot load memory configuration or writes are disabled\n"); return 1; }
    let root = config::join_path(home, if v2 { "memory-v2" } else { "memory" });
    var work: u8[>..] = [];
    if workspace {
        var cwd_path: u8[>..] = [];
        var dir: u8[>..] = [];
        if !cwd(cwd_path) || !realpath(cwd_path, dir) {
            write_stderr("Error: Cannot determine working directory\n");
            return 1;
        }
        var remote: u8[>..] = [];
        if !gitops::invoke(dir, "config\0--local\0--get\0remote.origin.url", sync::cancel_token_none(), remote) {
            remote.clear();
        }
        let key = workspace_key(dir, trim(remote));
        if v2 { work = config::join_path(config::join_path(root, "workspaces"), key); }
        else { work = config::join_path(root, key); }
    }
    let shared = config::join_path(root, if v2 { "global" } else { "MEMORY.md" });
    let parent = if v2 { config::join_path(root, "workspaces") } else { str(root) };
    let work_kind = if workspace { stat_kind(work, false) } else { 0 };
    let global_kind = if global { stat_kind(shared, false) } else { 0 };
    if (stat_kind(root, false) != 0 && stat_kind(root, false) != 2) ||
       (workspace && stat_kind(parent, false) != 0 && stat_kind(parent, false) != 2) ||
       (work_kind != 0 && work_kind != 2) || (global_kind != 0 && global_kind != (if v2 { 2 } else { 1 })) {
        write_stderr("Error: Refusing to clear unexpected memory files or links\n");
        return 1;
    }
    let has_work = work_kind == 2;
    let has_global = global_kind != 0;
    let label = if v2 { "global memory" } else { "global MEMORY.md" };
    if !has_work && !has_global { print("Nothing to clear: no memory files found."); return 0; }
    print("The following will be deleted:");
    if has_work { print("  workspace memory: ", work[..]); }
    if has_global { print("  ", label, ": ", shared[..]); }
    if !yes {
        write_stdout("\nAre you sure? [y/N] ");
        flush_stdout();
        var answer: u8[>..] = [];
        read_line(answer);
        to_lower(answer[..]);
        if trim(answer) != "yes" && trim(answer) != "y" { print("Cancelled."); return 0; }
    }
    var cleared = false;
    var errors: u8[>..] = [];
    if has_work {
        if stat_kind(work, false) == 2 && os::remove_dir_all(work) {
            print("  Cleared: workspace memory");
            cleared = true;
        } else { errors.append("  workspace memory: failed to remove directory\n"); }
    }
    if has_global {
        let removed = if v2 { stat_kind(shared, false) == 2 && os::remove_dir_all(shared) }
                      else { os::delete_file(shared) };
        if removed {
            print("  Cleared: ", label);
            cleared = true;
        } else { format(errors, "  ", label, ": failed to remove memory\n"); }
    }
    if errors.len == 0 { print("Memory cleared."); return 0; }
    if cleared { print("Memory partially cleared. Errors:"); }
    else { write_stderr("Failed to clear memory:\n"); }
    write_stderr(errors);
    if !cleared { write_stderr("Error: clear failed\n"); }
    return 1;
}

fn run(start: i32) -> i32 {
    var index = start as i64;
    var global = cli::Global { .. };
    var selected: u8[..16] = "";
    var yes = false;
    var action = false;
    while index < arg_count() {
        var token: u8[>..] = [];
        arg(index, token);
        index++;
        let syntax = if action { USAGE } else { "aster memory [OPTIONS] <COMMAND>" };
        let code = cli::global_option(global, token, index, syntax, true);
        if code > 0 { return code; }
        if code == 0 { continue; }
        if token[..] == "--help" || token[..] == "-h" { return clihelp::path(if action { "memory clear" } else { "memory" }); }
        if !action {
            if token[..] != "clear" { return cli::argument_error(str("unrecognized subcommand '", token[..], "'"), syntax); }
            action = true;
        } else if token[..] == "-y" || token[..] == "--yes" {
            if yes { return cli::argument_error("the argument '--yes' cannot be used multiple times", syntax); }
            yes = true;
        } else if token[..] == "--workspace" || token[..] == "--global" || token[..] == "--all" {
            if selected.len > 0 {
                return cli::argument_error(str("the argument '", selected[..], "' cannot be used with '", token[..], "'"),
                    str("aster memory clear ", selected[..]));
            }
            selected.append(token[..]);
        } else { return cli::argument_error(str("unexpected argument '", token[..], "' found"), syntax); }
    }
    if !action { return clihelp::path("memory", false, true); }
    return clear(selected[..] != "--global", selected[..] == "--global" || selected[..] == "--all", yes);
}
