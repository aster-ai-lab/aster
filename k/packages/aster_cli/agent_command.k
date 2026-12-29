// Stdio runs the paired ACP executable on inherited streams. Serve keeps
// one embedded K agent alive across authenticated WebSocket connections.
namespace agentcmd;
import std;
import os;
import net;
import net.ip;
import uuid;
import aster_server;
import aster_server.agent_profile;
import .local_commands;
import .models;
import aster_os;
import aster_acp_client;
import aster_core.capability;
import .command_args;
import .permission_mode;
import .login_flow;
import .command_help;
import .command_output;

fn address(raw: const u8[:], host: u8[>..]&, port: i32&) -> bool {
    var start = 0;
    var colon = find(raw, ":");
    if starts_with(raw, "[") {
        start = 1;
        colon = find(raw, "]:");
    }
    if colon <= start || colon + 1 + start >= raw.len { return false; }
    let text = raw[colon+1+start..];
    for b in text { if !ascii::is_digit(b) { return false; } }
    let num, ok = parse_uint(text);
    if !ok || num > 65535 { return false; }
    var ip_addr = ip::IpAddr { .. };
    if !ip::parse(raw[start..colon], ip_addr) || ip_addr.is_v6 != (start == 1) { return false; }
    port = num as! i32;
    ip::format_ip(ip_addr, host);
    return true;
}

fn stdio(identity: const u8[:], model: const u8[:], effort: const u8[:], approve: bool) -> i32 {
    var binary: u8[>..] = [];
    let external = env("ASTER_ACP_AGENT_BIN", binary);
    if (!external && !acpclient::sibling(binary)) || !duplex::executable_file(binary) {
        return cmdout::fail("no agent backend available: install the matching Aster CLI and ACP pair, or set ASTER_ACP_AGENT_BIN to the agent executable");
    }
    var work: u8[>..] = [];
    if !cwd(work) { return cmdout::fail("resolve ACP workspace"); }
    if !external {
        var environment: u8[>..] = [];
        defer secure_zero(environment[..]);
        if !env_all(environment) { return cmdout::fail("Cannot read the ACP environment"); }
        environment.push(0);
        if !acpclient::matches(binary, work, environment, identity) {
            return cmdout::fail("Aster and its ACP companion have different build identities; rebuild or reinstall both together");
        }
    }
    var argv = str(binary[..], "\0");
    if !external {
        if approve { argv.append("--always-approve\0"); }
        else { argv.append("--no-always-approve\0"); }
    }
    if effort.len > 0 { format(argv, "--reasoning-effort\0", effort, "\0"); }
    format(argv, "--cwd\0", work[..], "\0");
    if model.len > 0 { format(argv, "--model\0", model, "\0"); }
    var acl: u8[>..] = [];
    if env("ASTER_CONFIG", acl) && acl.len > 0 { format(argv, "--config\0", acl[..], "\0"); }
    argv.push(0);
    let child = spawn(argv, "", "", 0);
    if child < 0 { return cmdout::fail(str("failed to spawn aster ACP agent at ", binary[..])); }
    defer child_close(child as! u64);
    let status = wait(child as! u64);
    if status != 0 { return cmdout::fail(str("Aster Code ACP exited: exit status: ", status)); }
    return 0;
}

fn run(start: i32, identity: const u8[:], version: const u8[:]) -> i32 {
    var args = cmdargs::Args { .. };
    defer secure_zero(args.bytes[..]);
    let code = cmdargs::parse(args, "agent", start);
    if code >= 0 { return code; }
    let action = grammar::COMMANDS[args.command].name;
    let model = cmdargs::get(args, "model");
    var effort = str(cmdargs::get(args, "reasoning_effort"));
    to_lower(effort[..]);
    if config::effort_budget(effort) == 0 || effort[..] == "ultracode" { effort.clear(); }
    let approve = posture::allowed(posture::resolve(), "yolo");
    if action != "serve" && action != "stdio" { return cmdout::fail(str("Unsupported agent mode: ", action)); }
    let bind = cmdargs::get(args, "bind", "127.0.0.1:2419");
    var host: u8[>..] = [];
    var port: i32 = 0;
    if action == "serve" && !address(bind, host, port) {
        write_stderr(str("error: invalid value '", bind, "' for '--bind <BIND>': invalid socket address syntax\n\nFor more information, try '--help'.\n"));
        return 2;
    }
    if cmdargs::has(args, "reauthenticate") {
        let status = signin::authenticate(false);
        if status != 0 { return status; }
    }
    if action == "stdio" { return stdio(identity, model, effort, approve); }
    write_stderr(str("Aster (pager) - v", version, "\n"));
    var secret: u8[>..] = [];
    defer secure_zero(secret[..]);
    var generated = false;
    if cmdargs::has(args, "secret") { secret.append(cmdargs::get(args, "secret")); }
    else if !env("GROK_AGENT_SECRET", secret) {
        var key: u8[>..] = [];
        uuid::format(uuid::v4(), key);
        for c in key { if c != '-' && secret.len < 12 { secret.push(c); } }
        secure_zero(key[..]);
        generated = true;
    }
    if secret.len == 0 { return cmdout::fail("Server authentication requires a non-empty secret"); }
    let shown = if generated { secret[..] } else { "<redacted>" };
    var banner = str("\n   Aster agent starting...\n\n   Address:  ", host[..], ":", port,
        "\n   Secret:   ", shown, "\n\n   WebSocket URL: ws://", bind, "/ws?server-key=", shown, "\n\n");
    write_stderr(banner);
    secure_zero(banner[..]);
    let socket = net::listen_tcp(host, port);
    if socket <= 0 { return cmdout::fail(str("Could not listen on ", bind)); }
    defer net::close(socket);
    var key: u8[>..] = [];
    defer secure_zero(key[..]);
    let api_key = (env("ASTER_API_KEY", key) || env("GROK_CODE_ASTER_API_KEY", key)) && key.len > 0;
    shellrpc::configure(api_key, modelcommand::signed_in(), localcmd::agent_id());
    return acprun::start(socket, secret, model, effort, approve);
}
