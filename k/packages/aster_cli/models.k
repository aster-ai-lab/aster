namespace modelcommand;
import std;
import os;
import aster_acp_client;
import .options;

fn run(start: i32, identity: const u8[:], version: const u8[:]) -> i32 {
    var index = start as i64;
    var global = cli::Global { .. };
    while index < arg_count() {
        var token: u8[>..] = [];
        arg(index, token);
        index++;
        if token[..] == "--help" || token[..] == "-h" { return cli::command_help(.Models); }
        let status = cli::global_option(global, token, index, cli::MODELS_USAGE);
        if status < 0 {
            return cli::argument_error(str("unexpected argument '", token[..], "' found"), cli::MODELS_USAGE);
        }
        if status > 0 { return status; }
    }
    var dir: u8[>..] = [];
    if !cwd(dir) { write_stderr("Error: Cannot determine working directory\n"); return 1; }
    var key: u8[>..] = [];
    if env("ASTER_API_KEY", key) || env("GROK_CODE_ASTER_API_KEY", key) {
        print("You are using ASTER_API_KEY.\n");
    } else if env("GROK_DEPLOYMENT_KEY", key) {
        print("You are authenticated via deployment key.\n");
    } else { print("You are not authenticated.\n"); }
    var client = acpclient::Client { .. };
    defer acpclient::close(client);
    let split_at = find(version, " ");
    let release = if split_at > 0 { version[..split_at] } else { version };
    if !acpclient::models(client, identity, dir, release) {
        write_stderr(str("Error: ", client.error[..], "\n"));
        return 1;
    }
    print("Default model: ", client.current_model[..], "\n\nAvailable models:");
    for id in split(client.model_ids, '\n') {
        if id.len == 0 { continue; }
        if id == client.current_model[..] { print("  * ", id, " (default)"); }
        else { print("  - ", id); }
    }
    return 0;
}
