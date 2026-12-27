// The isolated candidate builder stamps both executables with the same identity.
import std;
import aster_server;
import os;
import aster_cli;
import aster_cli.capture;
import aster_cli.command_help;
import aster_cli.completions;
import aster_cli.update_command;
import aster_cli.local_commands;
import aster_cli.agent_command;
import aster_cli.use_command;
import aster_cli.tool_command;
import aster_cli.env_runtime;
import aster_cli.trace_command;
import aster_cli.leader_command;
import aster_cli.disk_usage;
import aster_cli.auth_cache;
import aster_cli.login_flow;
import aster_cli.user_guide;
import aster_cli.folder_trust;
import aster_core.store_files;
import aster_cli.plugin_command;
import aster_cli.worktree_command;
import aster_cli.memory_command;
import aster_cli.sessions;
import aster_cli.resume;
import aster_cli.usage_command;
import aster_cli.export_command;
import aster_cli.env_command;
import aster_cli.mcp_command;
import aster_cli.models;
import aster_cli.doctor;
import aster_tui;

const BUILD_ID = "unpaired-k-development";
const VERSION = "unversioned-k-development";

fn main() {
    if arg_count() == 2 {
        var mode: u8[>..] = [];
        arg(1, mode);
        if mode[..] == "--internal-program-worker" { acprun::worker(); return; }
    }
    let capture = mic::helper();
    if capture >= 0 { exit(capture); }
    let help = clihelp::request();
    if help >= 0 { exit(help); }
    var options = cli::Options { .. };
    let code = cli::parse(options);
    if code != 0 { exit(code); }
    if options.build_id { print(BUILD_ID); return; }
    match options.command {
        Memory => { exit(memorycmd::run(options.start)); },
        Worktree => { exit(worktreecmd::run(options.start, BUILD_ID, VERSION)); },
        Plugin => { exit(plugincmd::run(options.start)); },
        Login => { exit(signin::run(options.start)); },
        Logout => { exit(account::logout(options.start)); },
        Du => { exit(diskusage::run(options.start)); },
        Leader => { exit(leadercmd::run(options.start)); },
        Trace => { exit(tracecmd::run(options.start, VERSION)); },
        Exec => { exit(envrun::execute(options.start, BUILD_ID)); },
        Activate => { exit(envrun::activate(options.start)); },
        Tool => { exit(toolcmd::run(options.start, BUILD_ID)); },
        Use => { exit(usecmd::run(options.start)); },
        Agent => { exit(agentcmd::run(options.start, BUILD_ID, VERSION)); },
        Share => { exit(localcmd::share(options.start)); },
        Update => { exit(pairupdate::run(options.start, BUILD_ID, VERSION)); },
        Completions => { exit(completion::run(options.start)); },
        Sessions => { exit(sessions::run(options.start, BUILD_ID)); },
        Usage => { exit(usagecommand::run(options.start)); },
        Export => { exit(transcript_export::run(options.start)); },
        Env => { exit(envcommand::run(options.start, options.help)); },
        Mcp => { exit(mcp_cli::run(options.start, options.help)); },
        Models => { exit(modelcommand::run(options.start, BUILD_ID, VERSION)); },
        Doctor => { exit(diagnostics::run(.Doctor, options.start, VERSION)); },
        Inspect => { exit(diagnostics::run(.Inspect, options.start, VERSION)); },
        Setup => { exit(diagnostics::run(.Setup, options.start, VERSION)); },
        Run => {},
    }
    if options.notices {
        print("clap_complete\n", completion::LICENSE, "\n");
        print("KTUI\n", embed_file("../../packages/ktui/LICENSE"));
        print(embed_file("../../packages/ktui/PALETTE-LICENSE.txt"));
        print(embed_file("../../packages/ktui/RATATUI-LICENSE.txt"));
        print(embed_file("../../packages/ktui/UNICODE-LICENSE.txt"));
        print("\nK runtime\n", embed_file("../../third_party/klang-LICENSE"));
        print(embed_file("../../third_party/klang-NOTICE"));
        print(embed_file("../../third_party/klang-LICENSE-APACHE"));
        return;
    }
    if options.help { exit(cli::command_help(options.topic, options.verbose)); }
    if options.version {
        if options.version_command { guide::extract(store::product_home()); }
        if options.json_version {
            print("{\"product\":\"Aster\",\"currentVersion\":\"", VERSION, "\",\"channel\":\"unknown\"}");
        } else { print("aster ", VERSION); }
        return;
    }
    if options.directory.len == 0 && !cwd(options.directory) {
        write_stderr("Error: Cannot determine working directory\n");
        exit(1);
    }
    if options.fork_session && options.resume.len == 0 && !options.continue_last {
        write_stderr("Error: --fork-session requires --resume or --continue.\n");
        exit(1);
    }
    if options.session_id.len > 0 && !options.fork_session && (options.resume.len > 0 || options.continue_last) {
        write_stderr("Error: --session-id with --resume or --continue requires --fork-session.\n");
        exit(1);
    }
    if options.force_login && (options.single || !is_tty(0) || !is_tty(1)) {
        write_stderr("Error: --force-login requires an interactive terminal. Use aster login for non-interactive startup.\n");
        exit(1);
    }
    if options.trust && !foldertrust::grant(options.directory) {
        write_stderr("Error: --trust: cannot persist trust for this folder\n");
        exit(1);
    }
    if !options.single && (!is_tty(0) || !is_tty(1)) {
        let selected = if options.model.len > 0 { options.model[..] } else { "selected at interactive startup" };
        print("Aster ", VERSION, "\nmodel: ", selected, "\nInteractive TUI requires terminal input and output.");
        return;
    }
    if !resume::resolve(options.resume, options.directory, !options.single) { exit(1); }
    if options.single { exit(cli::headless(options, BUILD_ID)); }
    if options.leader { leadercmd::forward(); }
    exit(tui::run(options.directory, options.model, options.effort, options.prompt, BUILD_ID,
        options.resume, options.continue_last, options.no_alt_screen, options.minimal, VERSION, cli::launch_mode(options), options.fullscreen,
        options.disable_web_search, options.fork_session, options.sandbox, options.session_id, options.force_login, options.tool_options));
}
