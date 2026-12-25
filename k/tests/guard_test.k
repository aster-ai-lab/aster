import aster_core;
import aster_os;
import std;
import os;
import json;
import sync;

fn test_approval_scopes() {
    assert(approvals::rule("make check -j2")[..] == "make check");
    assert(approvals::rule("make check -k")[..] == "make check");
    assert(approvals::rule("cargo check --locked")[..] == "cargo check");
    for command in ["make check; echo extra", "make check && touch outside", "make check -f other", "make check deploy", "make check\nls", "git diff --output=file", "cargo build --config path", "rg --pre other", "./make check", "ls ../", "ls *", "make check > log"] {
        assert(approvals::rule(command).len == 0);
    }
    assert(approvals::eligible("""{"command":"make check","sandbox_permissions":"require_escalated"}""").len == 0);
    assert(approvals::eligible("""{"command":"make check","cwd":"/"}""").len == 0);
    assert(!policy::remember(true, true, true, false, false, true));
}

fn test_trust_never_transfers_between_workspaces() {
    var raw: u8[>..] = [];
    assert(approvals::project("", "/first", "make check", raw) == 0);
    var other: u8[>..] = [];
    assert(approvals::project(raw, "/second", "make check", other) == 0);
    var checked: u8[>..] = [];
    assert(approvals::project(raw, "/first", "make check", checked) == 1);
    assert(checked[..] == raw[..]);
    var bad: u8[>..] = [];
    assert(approvals::project(str(raw[..], raw[..]), "/first", "make check", bad) == -1);
}

fn test_recovery_after_header_failure_only() {
    assert(policy::resume_slice(true, 503, true, true, false));
    assert(!policy::resume_slice(true, 503, false, true, false));
    assert(!policy::resume_slice(true, 503, true, false, false));
    assert(!policy::resume_slice(true, 401, true, true, false));
    assert(!policy::resume_slice(false, 503, true, true, false));
    assert(!policy::resume_slice(true, 503, true, true, true));
}

fn test_anthropic_fragment_binding() {
    var reply = model::Completion { .. };
    assert(model::delta(reply, -1, """{"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"r","name":"read","input":{}}}"""));
    assert(model::delta(reply, -1, """{"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"{\"file_path\":"}}"""));
    assert(model::delta(reply, -1, """{"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"\"x\"}"}}"""));
    assert(model::delta(reply, -1, """{"type":"message_stop"}"""));
    assert(model::complete(reply));
    assert(model::arguments(reply, 0)[..] == """{"file_path":"x"}""");
}

fn test_process_timeout_cleans_child_group() {
    var platform: u8[>..] = [];
    host_os(platform);
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-timeout-", dir));
    defer { os::remove_dir_all(dir); }
    var output: u8[>..] = [];
    var errors: u8[>..] = [];
    let cancel = sync::cancel_token_new();
    defer { sync::cancel_token_release(cancel); }
    let windows = platform[..] == "windows";
    let command = if windows {
        process::command_line("echo started& cmd.exe /d /c \"ping.exe -n 3 127.0.0.1 >nul && echo orphan>orphan\"")
    } else { str("/bin/sh\0-c\0echo started; (sleep 1; echo orphan > orphan) & wait\0\0") };
    assert(process::run(command, dir, "\n", if windows { 750 } else { 250 }, 4096, cancel, output, errors) == process::TIMED_OUT);
    assert(trim(output[..]) == "started");
    sleep_ms(if windows { 2400 } else { 1100 });
    assert(!file_exists(config::join_path(dir, "orphan")));
}

fn test_windows_shell_and_native_quoting_are_distinct() {
    let shell = str(winargv::SHELL, "echo \"one two\" & echo 三\0\0");
    assert(winargv::line(shell, true)[..] == "cmd.exe /d /s /c \"echo \"one two\" & echo 三\"");
    assert(winargv::line("C:\\Test Folder\\git.exe\0-C\0d:\\123\\\0a\"b\0\0", false)[..] ==
        "\"C:\\Test Folder\\git.exe\" \"-C\" \"d:\\123\\\\\" \"a\\\"b\"");
    for raw in ["", "test", "\0\0", "git\0\0--help\0\0", "git\0"] {
        assert(winargv::line(raw, false).len == 0 && winargv::line(raw, true).len == 0);
    }
    assert(winargv::line("cmd.exe\0/d\0/s\0/c\0first\0second\0\0", true).len == 0);
}

fn test_owned_process_reads_stdin_separates_stderr_and_reaps() {
    var platform: u8[>..] = [];
    host_os(platform);
    var dir: u8[>..] = [];
    assert(os::create_temp_dir("aster-k-pipes-", dir));
    defer { os::remove_dir_all(dir); }
    let command = process::command_line(if platform[..] == "windows" {
        "set /p payload=& set payload& echo notice 1>&2& exit /b 17"
    } else { "read payload; echo \"$payload\"; echo notice >&2; exit 17" });
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    assert(process::run(command, dir, "payload-value\n", 5000, 8192, sync::cancel_token_none(), stdout, stderr) == 17);
    assert(trim(stdout[..]) == (if platform[..] == "windows" { "payload=payload-value" } else { "payload-value" }));
    assert(trim(stderr[..]) == "notice");
}

fn test_cancelled_process_never_starts() {
    var out: u8[>..] = [];
    var errors: u8[>..] = [];
    let token = sync::cancel_token_new();
    defer { sync::cancel_token_release(token); }
    sync::cancel_token_cancel(token);
    assert(process::run("not-a-command\0\0", ".", "\n", 500, 512, token, out, errors) == process::CANCELLED);
}

fn test_command_catalog_matches_mode() {
    let normal = commands::tools_list(0);
    let plan = commands::tools_list(1);
    assert(find(normal[..], "\"write\"") >= 0);
    assert(find(plan[..], "\"write\"") < 0);
    assert(find(plan[..], "\"bash\"") < 0);
    assert(find(plan[..], "\"read\"") >= 0);
}
