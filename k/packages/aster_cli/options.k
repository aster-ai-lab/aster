namespace cli;
import std;
import os;
import path;
import .permission_mode;

enum PromptSource { Text, Json, File }
enum Output { Plain, Json, Stream, Messages }
enum Command { Run, Mcp, Sessions, Usage, Export, Env, Models, Doctor, Inspect, Setup }
enum Topic { Root, Version, Usage, Export, Sessions, List, Search, Models, Doctor, Inspect, Setup }

root struct Options {
    directory: u8[>..] = [],
    model: u8[>..] = [],
    effort: u8[>..] = [],
    source: PromptSource = .Text,
    prompt: u8[>..] = [],
    resume: u8[>..] = [],
    continue_last: bool = false,
    plan: bool = false,
    yolo: bool = false,
    permission_mode: u8[..32] = "",
    no_alt_screen: bool = false,
    minimal: bool = false,
    fullscreen: bool = false,
    single: bool = false,
    version: bool = false,
    json_version: bool = false,
    build_id: bool = false,
    notices: bool = false,
    command: Command = .Run,
    start: i32 = 2,
    topic: Topic = .Root,
    help: bool = false,
    output: Output = .Plain,
}

fn usage(options: const Options&) {
    if options.topic != .Root { command_help(options.topic); return; }
    print("""
Aster terminal coding agent

Usage: aster [OPTIONS] [PROMPT] [COMMAND]

Options:
  -c, --continue
      --cwd <CWD>
      --fullscreen
  -h, --help
      --minimal
  -m, --model <MODEL>
      --no-alt-screen
      --no-auto-update
      --no-leader
      --no-plan
      --permission-mode <MODE>
          [possible values: default, auto, bypassPermissions, plan]
      --plan
      --output-format <FORMAT>
          [possible values: plain, json, streaming-json, streaming-messages-json]
      --prompt-file <PATH>
      --prompt-json <JSON>
      --reasoning-effort <EFFORT>
  -r, --resume [<SESSION_ID_OR_TITLE>]
  -p, --single <PROMPT>
  -v, --version
      --yolo

Commands:
  doctor       Check terminal, clipboard, color, and input support
  env          Show or edit environment variables in .aster/env.acl
  export       Export a session transcript as Markdown
  help         Print help for a command or subcommand
  inspect      Show the configuration Aster discovers for this directory
  mcp          Manage MCP server configurations
  models       List available models and exit
  sessions     List or search local sessions
  setup        Check for a managed configuration source (offline)
  usage        Print persisted token and cost usage for a session
  version      Print version information [alias: v]
""");
}

fn parse(options: Options&) -> i32 {
    var i = 1;
    var has_prompt = false;
    var has_format = false;
    var version_command = false;
    var global = Global { .. };
    var no_update = false;
    var no_leader = false;
    var no_plan = false;

    var selected: const u8[:] = "";
    while i < arg_count() {
        var token: u8[>..] = [];
        arg(i, token);
        i++;
        if i == 2 && token[..] == "--build-id" { options.build_id = true; return 0; }
        if i == 2 && token[..] == "--third-party-notices" { options.notices = true; return 0; }
        if !version_command && !has_prompt && (i == 2 || global.labels.len != 0) {
            if token[..] == "sessions" { options.command = .Sessions; }
            if token[..] == "usage" { options.command = .Usage; }
            if token[..] == "export" { options.command = .Export; }
            if token[..] == "env" { options.command = .Env; }
            if token[..] == "mcp" { options.command = .Mcp; }
            if token[..] == "models" { options.command = .Models; }
            if token[..] == "doctor" { options.command = .Doctor; }
            if token[..] == "inspect" { options.command = .Inspect; }
            if token[..] == "setup" { options.command = .Setup; }
            if options.command != .Run {
                if (global.debug || global.file) && options.command != .Usage && options.command != .Mcp {
                    return invalid(if global.file { "--debug-file" } else { "--debug" });
                }
                if global.socket && options.command == .Env { return invalid("--leader-socket"); }
                options.start = i as! i32;
                return 0;
            }
        }
        if i == 2 && token[..] == "help" { return help_command(options); }
        let status = global_option(global, token, i, if version_command { VERSION_USAGE } else { ROOT_USAGE }, true);
        if status >= 0 {
            if status != 0 { return status; }
            continue;
        }
        if token[..] == "--" {
            if global.labels.len != 0 && !options.version { return invalid("global options for this command"); }
            if i == arg_count() { return 0; }
            if version_command {
                var extra: u8[>..] = [];
                arg(i, extra);
                return argument_error(str("unexpected argument '", extra[..], "' found"), VERSION_USAGE);
            }
            if has_prompt || i + 1 != arg_count() { return invalid(token); }
            arg(i, options.prompt);
            return 0;
        }
        if token[..] == "-h" || token[..] == "--help" {
            options.help = true;
            if version_command { options.topic = .Version; }
            return 0;
        }
        if version_command {
            if starts_with(token, "--json=") {
                return argument_error(str("unexpected value '", token[7..], "' for '--json' found; no more were expected"), "aster version --json");
            }
            if token[..] != "--json" { return argument_error(str("unexpected argument '", token[..], "' found"), VERSION_USAGE); }
            if options.json_version { return argument_error("the argument '--json' cannot be used multiple times", VERSION_USAGE); }
            options.json_version = true;
            continue;
        }
        if token[..] == "version" || token[..] == "v" {
            options.version = true;
            version_command = true;
            continue;
        }
        if token[..] == "--version" || token[..] == "-v" || token[..] == "-V" {
            if options.version { return conflict("--version", "--version"); }
            options.version = true;
            continue;
        }
        // Local candidates never start the upstream updater or a leader.
        if token[..] == "--no-auto-update" {
            if no_update { return conflict(token, token); }
            no_update = true;
            continue;
        }
        if token[..] == "--no-leader" {
            if no_leader { return conflict(token, token); }
            no_leader = true;
            continue;
        }
        if token[..] == "--yolo" {
            if options.yolo { return conflict("--yolo", "--yolo"); }
            options.yolo = true;
            continue;
        }
        if token[..] == "--no-plan" || token[..] == "--plan" {
            if no_plan || options.plan { return conflict(if options.plan { "--plan" } else { "--no-plan" }, token); }
            no_plan = token[..] == "--no-plan";
            options.plan = !no_plan;
            continue;
        }
        if token[..] == "--no-alt-screen" {
            if options.no_alt_screen { return conflict(token, token); }
            options.no_alt_screen = true;
            continue;
        }
        if token[..] == "--minimal" || token[..] == "--fullscreen" {
            if options.minimal || options.fullscreen {
                return conflict(if options.minimal { "--minimal" } else { "--fullscreen" }, token);
            }
            options.minimal = token[..] == "--minimal";
            options.fullscreen = !options.minimal;
            continue;
        }
        if token[..] == "-c" || token[..] == "--continue" {
            if selected.len > 0 { return conflict(selected, "--continue"); }
            selected = "--continue";
            options.continue_last = true;
            continue;
        }
        let split = find(token, "=");
        let flag = if split > 0 { token[..split] } else { token[..] };
        if flag == "--resume" || flag == "-r" || flag == "--load" {
            let which = if flag == "--load" { "--load <SESSION_ID>" } else { "--resume [<SESSION_ID_OR_TITLE>]" };
            if selected.len > 0 { return conflict(selected, which); }
            selected = which;
            if split > 0 { options.resume.append(token[split+1..]); }
            else if i < arg_count() {
                var next: u8[>..] = [];
                arg(i, next);
                if !starts_with(next, "-") { options.resume.append(next[..]); i++; }
            }
            if options.resume.len == 0 {
                if flag == "--load" { return missing(which); }
                options.continue_last = true;
            }
            continue;
        }
        let prompt = flag == "-p" || flag == "--single" || flag == "--print" ||
            flag == "--prompt-json" || flag == "--prompt-file";
        if prompt || flag == "--permission-mode" || flag == "--cwd" || flag == "-m" || flag == "--model" ||
           flag == "--output-format" || flag == "--reasoning-effort" || flag == "--effort" {
            var input: u8[>..] = [];
            if split >= 0 { input.append(token[split+1..]); }
            else if i < arg_count() { arg(i, input); i++; }
            else { return missing(label(flag)); }
            if split < 0 && input.len > 1 && starts_with(input, "-") { return missing(label(flag)); }
            if prompt {
                if options.single {
                    let first = match options.source {
                        Text => "--single <PROMPT>",
                        File => "--prompt-file <PATH>",
                        Json => "--prompt-json <JSON>",
                    };
                    return conflict(first, label(flag));
                }
                if has_prompt { return invalid(flag); }
                if flag == "--prompt-json" { options.source = .Json; }
                if flag == "--prompt-file" { options.source = .File; }
                options.single = true;
                options.prompt.append(input[..]);
                has_prompt = true;
            } else if flag == "--permission-mode" {
                if options.permission_mode.len != 0 { return conflict(label(flag), label(flag)); }
                for name in ["default", "auto", "bypassPermissions", "plan"] {
                    if input[..] == name { options.permission_mode = name; }
                }
                if options.permission_mode.len == 0 {
                    write_stderr(str("error: invalid value '", input[..], "' for '", label(flag), "'", MODES, MORE));
                    return 2;
                }
            } else if flag == "--output-format" {
                if has_format { return conflict(label(flag), label(flag)); }
                has_format = true;
                if input[..] == "json" { options.output = .Json; }
                else if input[..] == "streaming-json" { options.output = .Stream; }
                else if input[..] == "streaming-messages-json" { options.output = .Messages; }
                else if input[..] != "plain" {
                    write_stderr(str("error: invalid value '", input[..], "' for '", label(flag), "'", FORMATS, MORE));
                    return 2;
                }
            } else if flag == "--cwd" {
                if options.directory.len > 0 { return conflict(label(flag), label(flag)); }
                if input.len == 0 { return invalid(flag); }
                options.directory.append(input[..]);
            } else if flag == "--model" || flag == "-m" {
                if options.model.len > 0 { return conflict(label(flag), label(flag)); }
                if input.len == 0 { return invalid(flag); }
                options.model.append(input[..]);
            } else {
                if options.effort.len > 0 { return conflict(label(flag), label(flag)); }
                if input.len == 0 { return invalid(flag); }
                options.effort.append(input[..]);
            }
            continue;
        }
        if has_prompt || token.len == 0 || token[0] == '-' || reserved(token) { return invalid(token); }
        options.prompt.append(token[..]);
        has_prompt = true;
    }
    if global.labels.len != 0 && !options.version { return invalid("global options for this command"); }
    return 0;
}

fn launch_mode(options: const Options&) -> const u8[:] {
    let requested = requested_mode(options);
    if requested == "default" || requested == "plan" { return requested; }
    if posture::allowed(posture::resolve(), requested) { return requested; }
    write_stderr("Permission mode disabled by policy. Using normal mode.\n");
    return "default";
}

fn requested_mode(options: const Options&) -> const u8[:] {
    let mode = options.permission_mode[..];
    if mode == "bypassPermissions" { return "yolo"; }
    if mode == "auto" || mode == "plan" { return mode; }
    if mode.len > 0 { return "default"; }
    if options.plan && options.resume.len == 0 && !options.continue_last { return "plan"; }
    return if options.yolo { "yolo" } else { "default" };
}

const MODES = "\n  [possible values: default, auto, bypassPermissions, plan]";
const FORMATS = "\n  [possible values: plain, json, streaming-json, streaming-messages-json]";
const MORE = "\n\nFor more information, try '--help'.\n";

fn label(flag: const u8[:]) -> const u8[:] {
    if flag == "--model" || flag == "-m" { return "--model <MODEL>"; }
    if flag == "--permission-mode" { return "--permission-mode <MODE>"; }
    if flag == "--cwd" { return "--cwd <CWD>"; }
    if flag == "--output-format" { return "--output-format <OUTPUT_FORMAT>"; }
    if flag == "--reasoning-effort" || flag == "--effort" { return "--reasoning-effort <EFFORT>"; }
    if flag == "--prompt-file" { return "--prompt-file <PATH>"; }
    if flag == "--prompt-json" { return "--prompt-json <JSON>"; }
    return "--single <PROMPT>";
}

fn missing(name: const u8[:]) -> i32 {
    let choices = if name == "--output-format <OUTPUT_FORMAT>" { FORMATS } else if name == "--permission-mode <MODE>" { MODES } else { "" };
    write_stderr(str("error: a value is required for '", name, "' but none was supplied", choices, MORE));
    return 2;
}

fn conflict(first: const u8[:], second: const u8[:]) -> i32 {
    var message = str("error: the argument '", first, "' cannot be used ");
    if first == second { message.append("multiple times\n\nUsage: aster [OPTIONS] [PROMPT] [COMMAND]"); }
    else { format(message, "with '", second, "'\n\nUsage: aster ", first, " [PROMPT]"); }
    message.append(MORE);
    write_stderr(message);
    return 2;
}

// Never dispatch an unported command name to a model as a positional prompt.
fn reserved(token: const u8[:]) -> bool {
    for name in ["agent", "inspect", "doctor", "leader", "logout", "login", "mcp", "plugin",
                 "tool", "env", "exec", "activate", "use", "memory", "models", "sessions",
                 "usage", "setup", "share", "wrap", "export", "trace", "update", "completions",
                 "worktree", "du", "disk-usage", "workspace", "dashboard", "help"] {
        if token == name { return true; }
    }
    return false;
}

fn invalid(flag: const u8[:]) -> i32 {
    write_stderr(str("error: invalid or unsupported argument '", flag, "'\n"));
    return 2;
}

const ROOT_USAGE = "aster [OPTIONS] [PROMPT] [COMMAND]";
const VERSION_USAGE = "aster version [OPTIONS]";
const MODELS_USAGE = "aster models [OPTIONS]";
const DOCTOR_USAGE = "aster doctor [OPTIONS]";
const INSPECT_USAGE = "aster inspect [OPTIONS]";
const SETUP_USAGE = "aster setup [OPTIONS]";
const LIST_USAGE = "aster sessions list [OPTIONS]";
const SEARCH_USAGE = "aster sessions search [OPTIONS] <QUERY>";
const SESSIONS_USAGE = "aster sessions [OPTIONS] <COMMAND>";
const USAGE_USAGE = "aster usage [OPTIONS] <SESSION_ID> [TURN]";
const EXPORT_USAGE = "aster export [OPTIONS] <SESSION_ID> [OUTPUT]";

fn help_command(options: Options&) -> i32 {
    options.help = true;
    if arg_count() == 2 { return 0; }
    var name: u8[>..] = [];
    arg(2, name);
    if name[..] == "version" || name[..] == "v" { options.topic = .Version; }
    else if name[..] == "env" { options.command = .Env; options.start = 3; return 0; }
    else if name[..] == "mcp" { options.command = .Mcp; options.start = 3; return 0; }
    else if name[..] == "models" { options.topic = .Models; }
    else if name[..] == "doctor" { options.topic = .Doctor; }
    else if name[..] == "inspect" { options.topic = .Inspect; }
    else if name[..] == "setup" { options.topic = .Setup; }
    else if name[..] == "usage" { options.topic = .Usage; }
    else if name[..] == "export" { options.topic = .Export; }
    else if name[..] == "sessions" {
        options.topic = .Sessions;
        if arg_count() == 4 {
            var action: u8[>..] = [];
            arg(3, action);
            if action[..] == "list" { options.topic = .List; }
            else if action[..] == "search" { options.topic = .Search; }
            else { return invalid(action); }
            return 0;
        }
    } else { return invalid(name); }
    if arg_count() != 3 { return invalid(name); }
    return 0;
}

fn command_help(topic: Topic) -> i32 {
    match topic {
        Version => { print("Print version information\n\nUsage: ", VERSION_USAGE); },
        Models => { print("List available models and exit\n\nUsage: ", MODELS_USAGE); },
        Doctor => { print("Check terminal, clipboard, color, and input support without starting Aster\n\nUsage: ", DOCTOR_USAGE); },
        Inspect => { print("Show the configuration Aster discovers for this directory\n\nUsage: ", INSPECT_USAGE); },
        Setup => { print("Check for a managed configuration source (offline)\n\nUsage: ", SETUP_USAGE); },
        Sessions => {
            print("List or search local sessions\n\nUsage: ", SESSIONS_USAGE,
                "\n\nCommands:\n  list    List recent sessions (same as search with no query)\n  search  Search sessions by keyword",
                "\n  help    Print this message or the help of the given subcommand(s)");
        },
        List => { print("List recent sessions (same as search with no query)\n\nUsage: ", LIST_USAGE); },
        Search => {
            print("Search sessions by keyword\n\nUsage: ", SEARCH_USAGE,
                "\n\nArguments:\n  <QUERY>  Search query (searches summaries and first prompts)");
        },
        Usage => {
            print("Print persisted token and cost usage for a session\n\nUsage: ", USAGE_USAGE,
                "\n\nArguments:\n  <SESSION_ID>  Session ID\n  [TURN]        Turn number. Omit for session totals and every recorded turn");
        },
        Export => {
            print("Export a session transcript as Markdown\n\nUsage: ", EXPORT_USAGE,
                "\n\nArguments:\n  <SESSION_ID>  Session ID to export\n  [OUTPUT]      Output file path (default: stdout)");
        },
        Root => { return 2; },
    }
    print("\nOptions:");
    if topic == .Search || topic == .List {
        print("  -n, --limit <LIMIT>         Maximum number of sessions to show [default: 20]");
    }
    if topic == .Doctor { print("      --json                  Print the diagnostic report as JSON"); }
    if topic == .Version || topic == .Inspect || topic == .Setup {
        print("      --json                  Emit machine-readable JSON output");
    }
    if topic == .Version || topic == .Usage {
        print("      --debug                 Enable debug logging");
        print("      --debug-file <FILE>     Write debug logs to FILE");
    }
    print("  -h, --help                  Print help");
    print("      --leader-socket <PATH>  Use a custom leader socket path instead of the default `~/.aster/leader.sock`. ",
        "A local/branch build can thus run an isolated leader without colliding with the default one already running on the machine ",
        "Name it `~/.aster/leader-*.sock` to keep `aster leader list/kill` able to find it; any other location works but won't be auto-discovered");
    return 0;
}

fn argument_error(reason: const u8[:], synopsis: const u8[:]) -> i32 {
    write_stderr(str("error: ", reason, "\n\nUsage: ", synopsis, MORE));
    return 2;
}

struct Global {
    labels: u8[..96] = "",
    debug: bool = false,
    file: bool = false,
    socket: bool = false,
}

// Match the process environment configured by the launcher. Version returns
// before the logging backend opens a file, including with --debug-file.
fn global_option(state: Global&, token: const u8[:], index: i64&, synopsis: const u8[:], logging: bool = false) -> i32 {
    let split = find(token, "=");
    let flag = if split > 0 { token[..split] } else { token };
    let socket = flag == "--leader-socket";
    let file = flag == "--debug-file";
    if !socket && (!logging || (!file && token != "--debug")) { return -1; }
    let name = if socket { "--leader-socket <PATH>" } else if file { "--debug-file <FILE>" } else { "--debug" };
    if (socket && state.socket) || (file && state.file) || (!socket && !file && state.debug) {
        return argument_error(str("the argument '", name, "' cannot be used multiple times"), synopsis);
    }
    var ok = true;
    if file || socket {
        var input: u8[>..] = [];
        if split > 0 { input.append(token[split+1..]); }
        else if index < arg_count() { arg(index, input); index++; }
        if input.len == 0 || (split < 0 && input.len > 1 && input[0] == '-') { return missing(name); }
        var absolute: u8[>..] = [];
        if path::is_abs(input) { absolute.append(input[..]); }
        else {
            var work: u8[>..] = [];
            if !cwd(work) { return 1; }
            path::join(work, input, absolute);
        }
        if socket { state.socket = true; ok = setenv("GROK_LEADER_SOCKET", absolute); }
        else { state.file = true; ok = setenv("GROK_DEBUG_LOG", absolute) && unsetenv("GROK_LOG_FILE"); }
    } else { state.debug = true; }
    if !socket {
        var previous: u8[>..] = [];
        if !env("GROK_DEBUG_LOG", previous) { ok = ok && setenv("GROK_DEBUG_LOG", "1"); }
        if !env("GROK_HOOKS_LOG", previous) { ok = ok && setenv("GROK_HOOKS_LOG", "1"); }
    }
    if !ok { write_stderr("Error: Cannot configure command environment\n"); return 1; }
    state.labels.append(" ");
    state.labels.append(name);
    return 0;
}
