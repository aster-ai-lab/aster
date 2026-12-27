namespace cli;
import std;
import os;
import path;
import uuid;
import json;
import aster_json;
import aster_schema;
import aster_core.catalog;
import aster_core.turn;
import aster_core.permission_rules;
import aster_acp_client;
import .permission_mode;
import .command_help;

enum PromptSource { Text, Json, File }
enum Output { Plain, Json, Stream, Messages }
enum Command { Run, Agent, Use, Tool, Exec, Activate, Trace, Leader, Du, Login, Logout, Plugin, Worktree, Memory, Share, Update, Completions, Mcp, Sessions, Usage, Export, Env, Models, Doctor, Inspect, Setup }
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
    force_login: bool = false,
    tool_options: acpclient::ToolOptions = acpclient::ToolOptions { .. },
    max_turns: i64 = 0,
    output_schema: u8[>..] = [],
    session_id: u8[>..] = [],
    yolo: bool = false,
    trust: bool = false,
    permission_mode: u8[..32] = "",
    no_alt_screen: bool = false,
    disable_web_search: bool = false,
    fork_session: bool = false,
    leader: bool = false,
    sandbox: u8[>..] = [],
    minimal: bool = false,
    fullscreen: bool = false,
    single: bool = false,
    version: bool = false,
    version_command: bool = false,
    json_version: bool = false,
    build_id: bool = false,
    notices: bool = false,
    command: Command = .Run,
    start: i32 = 2,
    topic: Topic = .Root,
    help: bool = false,
    verbose: bool = false,
    output: Output = .Plain,
}

fn parse(options: Options&) -> i32 {
    var i = 1;
    var has_prompt = false;
    var has_format = false;
    var global = Global { .. };
    var no_update = false;
    var no_leader = false;
    var oauth = false;
    var no_plan = false;
    var sandbox_given = false;

    var selected: const u8[:] = "";
    while i < arg_count() {
        var token: u8[>..] = [];
        arg(i, token);
        i++;
        if i == 2 && token[..] == "--build-id" { options.build_id = true; return 0; }
        if i == 2 && token[..] == "--third-party-notices" { options.notices = true; return 0; }
        if !options.version_command && !has_prompt && (i == 2 || global.labels.len != 0 || no_update || no_leader) {
            let index = grammar::child_index(grammar::COMMANDS[0], token);
            let name = if index >= 0 { grammar::COMMANDS[index].name } else { token[..] };
            if name == "memory" { options.command = .Memory; }
            if name == "worktree" { options.command = .Worktree; }
            if name == "plugin" { options.command = .Plugin; }
            if name == "login" { options.command = .Login; }
            if name == "logout" { options.command = .Logout; }
            if name == "du" { options.command = .Du; }
            if name == "leader" { options.command = .Leader; }
            if name == "trace" { options.command = .Trace; }
            if name == "exec" { options.command = .Exec; }
            if name == "activate" { options.command = .Activate; }
            if name == "tool" { options.command = .Tool; }
            if name == "use" { options.command = .Use; }
            if name == "agent" { options.command = .Agent; }
            if name == "share" { options.command = .Share; }
            if name == "update" { options.command = .Update; }
            if name == "completions" { options.command = .Completions; }
            if name == "sessions" { options.command = .Sessions; }
            if name == "usage" { options.command = .Usage; }
            if name == "export" { options.command = .Export; }
            if name == "env" { options.command = .Env; }
            if name == "mcp" { options.command = .Mcp; }
            if name == "models" { options.command = .Models; }
            if name == "doctor" { options.command = .Doctor; }
            if name == "inspect" { options.command = .Inspect; }
            if name == "setup" { options.command = .Setup; }
            if options.command != .Run {
                if (global.debug || global.file) && options.command != .Usage && options.command != .Mcp &&
                   options.command != .Completions && options.command != .Update && options.command != .Share {
                    return invalid(if global.file { "--debug-file" } else { "--debug" });
                }
                if global.socket && options.command == .Env { return invalid("--leader-socket"); }
                options.start = i as! i32;
                return 0;
            }
        }
        let status = global_option(global, token, i, if options.version_command { VERSION_USAGE } else { ROOT_USAGE }, true);
        if status >= 0 {
            if status != 0 { return status; }
            continue;
        }
        if token[..] == "--" {
            if global.labels.len != 0 && !options.version { return invalid("global options for this command"); }
            if i == arg_count() {
                // An empty end-of-options query prints the version without initializing the user guide.
                options.version_command = false;
                return 0;
            }
            if options.version_command {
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
            options.verbose = token[..] == "--help";
            if options.version_command { options.topic = .Version; }
            return 0;
        }
        if options.version_command {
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
            options.version_command = true;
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
        if token[..] == "--no-leader" || token[..] == "--leader" {
            if no_leader || options.leader { return conflict(if no_leader { "--no-leader" } else { "--leader" }, token); }
            no_leader = token[..] == "--no-leader";
            options.leader = !no_leader;
            continue;
        }
        if token[..] == "--yolo" {
            if options.yolo { return conflict("--yolo", "--yolo"); }
            options.yolo = true;
            continue;
        }
        if token[..] == "--force-login" {
            if options.force_login { return conflict(token, token); }
            options.force_login = true;
            continue;
        }
        // Browser OAuth is the welcome screen's default login method.
        if token[..] == "--oauth" {
            if oauth { return conflict(token, token); }
            oauth = true;
            continue;
        }
        if token[..] == "--trust" || token[..] == "--trust-folder" {
            if options.trust { return conflict("--trust", "--trust"); }
            options.trust = true;
            continue;
        }
        if token[..] == "--no-plan" || token[..] == "--plan" {
            if no_plan || options.plan { return conflict(if options.plan { "--plan" } else { "--no-plan" }, token); }
            no_plan = token[..] == "--no-plan";
            options.plan = !no_plan;
            continue;
        }
        if token[..] == "--fork-session" {
            if options.fork_session { return conflict(token, token); }
            options.fork_session = true;
            continue;
        }
        if token[..] == "--no-subagents" {
            if options.tool_options.no_agents { return conflict(token, token); }
            options.tool_options.no_agents = true;
            continue;
        }
        if token[..] == "--no-ask-user" {
            if options.tool_options.no_questions { return conflict(token, token); }
            options.tool_options.no_questions = true;
            continue;
        }
        if token[..] == "--disable-web-search" {
            if options.disable_web_search { return conflict(token, token); }
            options.disable_web_search = true;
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
        let named = flag == "--session-id" || flag == "-s";
        let selector = flag == "--tools" || flag == "--disallowed-tools";
        let rule = flag == "--allow" || flag == "--deny";
        if prompt || named || selector || rule || flag == "--json-schema" || flag == "--max-turns" || flag == "--sandbox" || flag == "--permission-mode" || flag == "--cwd" || flag == "-m" || flag == "--model" ||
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
            } else if flag == "--sandbox" {
                if sandbox_given { return conflict(label(flag), label(flag)); }
                sandbox_given = true;
                options.sandbox.append(input[..]);
            } else if flag == "--json-schema" {
                if options.output_schema.len > 0 { return conflict(label(flag), label(flag)); }
                if input.len > schema::MAX_SCHEMA { return invalid(flag); }
                var nodes: json::Node[>..] = [];
                var decoded: u8[>..] = [];
                let doc, problem = json::parse(input, nodes, decoded);
                if problem.len != 0 || !value::is_object(doc) || !schema::valid_schema(doc) {
                    write_stderr(str("error: invalid or unsupported JSON Schema for '--json-schema'", MORE));
                    return 2;
                }
                value::write(options.output_schema, doc);
            } else if rule {
                let text = trim(input[..]);
                if !permissions::valid_rule(text) { return invalid(flag); }
                if flag == "--allow" {
                    if !append_permission(options.tool_options.allow, text) { return invalid(flag); }
                } else if !append_permission(options.tool_options.deny, text) { return invalid(flag); }
            } else if flag == "--max-turns" {
                if options.max_turns != 0 { return conflict(label(flag), label(flag)); }
                options.max_turns = agent::turn_limit(input);
                if options.max_turns == 0 {
                    write_stderr(str("error: expected a positive turn count for '--max-turns'", MORE));
                    return 2;
                }
            } else if selector {
                let deny = flag == "--disallowed-tools";
                var checked = tools::ToolFilter { .. };
                if !tools::select_tools(checked, input, deny) { return invalid(flag); }
                if deny {
                    if options.tool_options.excluded.len > 0 { return conflict(label(flag), label(flag)); }
                    options.tool_options.excluded.append(input[..]);
                } else {
                    if options.tool_options.only.len > 0 { return conflict(label(flag), label(flag)); }
                    options.tool_options.only.append(input[..]);
                }
            } else if named {
                if options.session_id.len != 0 { return conflict(label(flag), label(flag)); }
                let id, valid = uuid::parse(input);
                if !valid {
                    write_stderr(str("error: expected a UUID for '", label(flag), "'", MORE));
                    return 2;
                }
                uuid::format(id, options.session_id);
            } else if flag == "--permission-mode" {
                if options.permission_mode.len != 0 { return conflict(label(flag), label(flag)); }
                for name in ["default", "acceptEdits", "auto", "dontAsk", "bypassPermissions", "plan"] {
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
    if !sandbox_given { env("GROK_SANDBOX", options.sandbox); }
    if options.output_schema.len > 0 {
        if !options.single { return invalid("--json-schema requires a headless prompt"); }
        if options.output == .Plain { options.output = .Json; }
    }
    if !options.single {
        if options.max_turns != 0 {
            write_stderr("Warning: --max-turns only applies to headless mode and will be ignored.\n");
            options.max_turns = 0;
        }
        if options.tool_options.only.len > 0 {
            write_stderr("Warning: --tools only applies to headless mode and will be ignored.\n");
            options.tool_options.only.clear();
        }
        if options.tool_options.excluded.len > 0 {
            write_stderr("Warning: --disallowed-tools only applies to headless mode and will be ignored.\n");
            options.tool_options.excluded.clear();
        }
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
    if mode == "auto" || mode == "plan" || mode == "acceptEdits" || mode == "dontAsk" { return mode; }
    if mode.len > 0 { return "default"; }
    if options.plan && options.resume.len == 0 && !options.continue_last { return "plan"; }
    return if options.yolo { "yolo" } else { "default" };
}

const MODES = "\n  [possible values: default, acceptEdits, auto, dontAsk, bypassPermissions, plan]";
const FORMATS = "\n  [possible values: plain, json, streaming-json, streaming-messages-json]";
const MORE = "\n\nFor more information, try '--help'.\n";

fn append_permission(rules: u8[..4096]&, rule: const u8[:]) -> bool {
    if rules.len + rule.len + 1 > rules.cap { return false; }
    rules.append(rule);
    rules.push('\n');
    return true;
}

fn label(flag: const u8[:]) -> const u8[:] {
    if flag == "--sandbox" { return "--sandbox <PROFILE>"; }
    if flag == "--model" || flag == "-m" { return "--model <MODEL>"; }
    if flag == "--session-id" || flag == "-s" { return "--session-id <SESSION_ID>"; }
    if flag == "--allow" { return "--allow <RULE>"; }
    if flag == "--deny" { return "--deny <RULE>"; }
    if flag == "--json-schema" { return "--json-schema <SCHEMA>"; }
    if flag == "--max-turns" { return "--max-turns <N>"; }
    if flag == "--tools" { return "--tools <TOOLS>"; }
    if flag == "--disallowed-tools" { return "--disallowed-tools <TOOLS>"; }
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
    return grammar::child_index(grammar::COMMANDS[0], token) >= 0;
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

fn command_help(topic: Topic, verbose: bool = true) -> i32 {
    match topic {
        Root => { return clihelp::show(0, verbose); },
        Version => { return clihelp::path("version", verbose); },
        Usage => { return clihelp::path("usage", verbose); },
        Export => { return clihelp::path("export", verbose); },
        Sessions => { return clihelp::path("sessions", verbose); },
        List => { return clihelp::path("sessions list", verbose); },
        Search => { return clihelp::path("sessions search", verbose); },
        Models => { return clihelp::path("models", verbose); },
        Doctor => { return clihelp::path("doctor", verbose); },
        Inspect => { return clihelp::path("inspect", verbose); },
        Setup => { return clihelp::path("setup", verbose); },
    }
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
