import aster_core;
import std;
import os;
import sync;

fn fixture_mcp_item(script: const u8[:]) -> connector::Declaration {
    let args = str("[\"-c\",", value::quoted(script)[..], "]");
    return connector::Declaration {
        name: "isolation-fixture",
        command: "/bin/sh",
        args: args[..],
        environment: "ASTER_HOME=/fixture-mcp\0OPENAI_API_KEY=synthetic-child-secret\0CODEX_HOME=/host-codex\0SAFE_FIXTURE=kept\0",
        host: true,
        ..
    };
}

fn posix_fixture() -> bool {
    var host: u8[>..] = [];
    return host_os(host) && host[..] != "windows";
}

fn test_real_process_child_receives_strict_isolation_environment() {
    // This fixture deliberately uses /bin/sh. Windows child and MCP adapters
    // need a native cmd.exe fixture before this test can claim coverage there.
    if !posix_fixture() { return; }
    var previous: u8[>..] = [];
    let had = env("ASTER_STRICT_ISOLATION", previous);
    defer { if had { setenv("ASTER_STRICT_ISOLATION", previous); } else { unsetenv("ASTER_STRICT_ISOLATION"); } }
    assert(setenv("ASTER_STRICT_ISOLATION", "1"));
    let command = str("/bin/sh\0-c\0",
        "test -z \"$OPENAI_API_KEY\" && test -z \"$CODEX_HOME\" && ",
        "test \"$ASTER_STRICT_ISOLATION\" = 1 && test \"$HOME\" = /fixture-process && ",
        "test \"$USERPROFILE\" = /fixture-process && test \"$SAFE_FIXTURE\" = kept && printf child-ok\0\0");
    var output: u8[>..] = [];
    var errors: u8[>..] = [];
    let result = process::run(command, ".", "\n", 5000, 4096, sync::cancel_token_none(), output, errors,
        -1, "", "ASTER_HOME=/fixture-process\0OPENAI_API_KEY=synthetic\0CODEX_HOME=/host\0SAFE_FIXTURE=kept\0");
    assert(result == 0 && output[..] == "child-ok" && errors.len == 0);
}

fn test_real_mcp_child_inherits_strict_isolation_and_reports_no_secret() {
    if !posix_fixture() { return; }
    let script = "if [ -z \"$OPENAI_API_KEY\" ] && [ -z \"$CODEX_HOME\" ] && [ \"$ASTER_STRICT_ISOLATION\" = 1 ] && [ \"$HOME\" = /fixture-mcp ] && [ \"$USERPROFILE\" = /fixture-mcp ] && [ \"$SAFE_FIXTURE\" = kept ]; then printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\"}}'; read line; printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}'; else exit 7; fi";
    var previous: u8[>..] = [];
    let had = env("ASTER_STRICT_ISOLATION", previous);
    defer { if had { setenv("ASTER_STRICT_ISOLATION", previous); } else { unsetenv("ASTER_STRICT_ISOLATION"); } }
    assert(setenv("ASTER_STRICT_ISOLATION", "1"));
    var result: u8[>..] = [];
    var problem: u8[>..] = [];
    let item = fixture_mcp_item(script);
    assert(mcp::exchange(".", item, mcp::list_frame(), sync::cancel_token_none(), 15000, result, problem));
    assert(problem.len == 0 && find(result[..], "\"tools\":[]") >= 0);
    assert(find(result[..], "synthetic-child-secret") < 0);
}

fn test_mcp_child_rebuilds_environment_after_isolation_revocation() {
    if !posix_fixture() { return; }
    var previous: u8[>..] = [];
    let had = env("ASTER_STRICT_ISOLATION", previous);
    var previous_key: u8[>..] = [];
    let had_key = env("OPENAI_API_KEY", previous_key);
    defer {
        if had { setenv("ASTER_STRICT_ISOLATION", previous); } else { unsetenv("ASTER_STRICT_ISOLATION"); }
        if had_key { setenv("OPENAI_API_KEY", previous_key); } else { unsetenv("OPENAI_API_KEY"); }
    }
    let script = "if [ -n \"$OPENAI_API_KEY\" ]; then printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\"}}'; read line; printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"secret-visible\"}]}}'; else printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\"}}'; read line; printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"secret-hidden\"}]}}'; fi";
    let item = fixture_mcp_item(script);
    unsetenv("ASTER_STRICT_ISOLATION");
    assert(setenv("OPENAI_API_KEY", "synthetic-revocation-secret"));
    var visible: u8[>..] = [];
    var first_problem: u8[>..] = [];
    assert(mcp::exchange(".", item, mcp::list_frame(), sync::cancel_token_none(), 15000, visible, first_problem));
    assert(find(visible[..], "secret-visible") >= 0 && find(visible[..], "secret-hidden") < 0);
    assert(setenv("ASTER_STRICT_ISOLATION", "1"));
    var hidden: u8[>..] = [];
    var second_problem: u8[>..] = [];
    assert(mcp::exchange(".", item, mcp::list_frame(), sync::cancel_token_none(), 15000, hidden, second_problem));
    assert(find(hidden[..], "secret-hidden") >= 0 && find(hidden[..], "secret-visible") < 0);
}
