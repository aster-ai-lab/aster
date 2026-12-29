// Run beside the paired K agent with smoke.py's loopback models.
import std;
import os;
import json;
import aster_json;
import aster_acp_client;

fn main() {
    assert(arg_count() == 5);
    var work: u8[>..] = [];
    var identity: u8[>..] = [];
    var question: u8[>..] = [];
    var expected: u8[>..] = [];
    var mode: u8[>..] = [];
    arg(1, identity);
    arg(2, question);
    arg(3, expected);
    arg(4, mode);
    assert(cwd(work));
    var client = acpclient::Client { .. };
    defer acpclient::close(client);
    assert(!acpclient::open(client, "wrong identity", work));
    assert(client.error.len > 0 && client.session.len == 0);
    if mode[..] == "resume" {
        assert(!acpclient::open(client, identity, work, "", "", true, "", true));
        assert(!acpclient::open(client, identity, work, "", "", false, "missing"));
        assert(client.session.len == 0 && client.error_code != 0);
    }
    let interactive = mode[..] != "headless";
    let posture = if mode[..] == "text" || mode[..] == "resume" { "yolo" } else { "default" };
    if !acpclient::open(client, identity, work, "", "", interactive, "", false, posture) {
        write_stderr(str(client.error[..], "\n"));
        exit(1);
    }
    assert(client.session.len > 0 && client.error.len == 0);
    assert(client.current_model[..] == "mock/gpt");
    assert(client.available_commands.len > 0);
    assert(acpclient::prompt(client, question));
    assert(!acpclient::prompt(client, "duplicate while busy"));
    var received: u8[>..] = [];
    var line: u8[>..] = [];
    var approvals = 0;
    var commands = false;
    let deadline = clock_ns() + 30000000000;
    loop {
        assert(clock_ns() < deadline);
        let status = acpclient::receive(client, line, 100);
        if status == 0 { continue; }
        if status < 0 { write_stderr(str(client.error[..], "\n")); exit(1); }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(line, nodes, decoded);
        assert(err.len == 0);
        if status == 2 {
            let reason = value::text(json::member(root, "result"), "stopReason");
            assert(reason == (if mode[..] == "interrupt" { "cancelled" } else { "end_turn" }));
            break;
        }
        if value::text(root, "method") == "session/request_permission" {
            approvals++;
            let tool = json::member(json::member(root, "params"), "toolCall");
            let input = json::member(tool, "rawInput");
            assert(value::text(tool, "title") == "write");
            assert(value::text(input, "file_path") == "sample/file.txt" && value::text(input, "content") == "test");
            if !interactive {
                assert(status == 1 && client.permission_id.len == 0);
                continue;
            }
            assert(status == 3 && client.permission_title[..] == "write");
            let key = str(client.permission_id[..]);
            assert(!acpclient::select_option(client, "expired", 0));
            assert(!acpclient::select_option(client, key, client.options.len));
            if mode[..] == "dismiss" { assert(acpclient::dismiss(client, key)); }
            else if mode[..] == "interrupt" { assert(acpclient::cancel(client)); }
            else {
                var at = -1;
                for option, i in client.options {
                    if option.id[..] == mode[..] { at = i; }
                }
                assert(at >= 0 && acpclient::select_option(client, key, at));
            }
            assert(!acpclient::dismiss(client, key) && client.options.len == 0);
        }
        if value::text(root, "method") == "session/update" {
            let params = json::member(root, "params");
            assert(value::text(params, "sessionId") == client.session[..]);
            let update = json::member(params, "update");
            if value::text(update, "sessionUpdate") == "agent_message_chunk" {
                received.append(value::text(json::member(update, "content"), "text"));
            }
            if value::text(update, "sessionUpdate") == "available_commands_update" {
                commands = client.available_commands[..] == value::encode(json::member(update, "availableCommands"))[..];
            }
        }
    }
    assert(received[..] == expected[..]);
    assert(commands && approvals == (if mode[..] == "text" || mode[..] == "resume" { 0 } else { 1 }));
    assert(!acpclient::cancel(client));
    if mode[..] == "resume" {
        let session = str(client.session[..]);
        assert(acpclient::open(client, identity, work, "", "", true, session));
        assert(client.session[..] == session[..] && client.current_model[..] == "mock/gpt");
        var user: u8[>..] = [];
        var answer: u8[>..] = [];
        while client.replay.len > 0 {
            assert(acpclient::receive(client, line, 0) == 1);
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let event, err = json::parse(line, nodes, decoded);
            assert(err.len == 0);
            let params = json::member(event, "params");
            assert(value::text(params, "sessionId") == session[..]);
            let update = json::member(params, "update");
            let kind = value::text(update, "sessionUpdate");
            let text = value::text(json::member(update, "content"), "text");
            if kind == "user_message_chunk" { user.append(text); }
            if kind == "agent_message_chunk" { answer.append(text); }
        }
        assert(user[..] == question[..] && answer[..] == expected[..]);
        assert(acpclient::open(client, identity, work, "", "", true, "", true));
        assert(client.session[..] == session[..] && client.replay.len > 0);
        assert(acpclient::open(client, identity, work, "", "", true));
        let empty = str(client.session[..]);
        assert(empty.len > 0 && empty[..] != session[..]);
        // Interactive continuation includes empty sessions. Headless skips them.
        assert(acpclient::open(client, identity, work, "", "", true, "", true));
        assert(client.session[..] == empty[..]);
        assert(acpclient::open(client, identity, work, "", "", false, "", true));
        assert(client.session[..] == session[..] && client.replay.len == 0);
        assert(acpclient::prompt(client, "continue the same conversation"));
        received.clear();
        loop {
            assert(clock_ns() < deadline);
            let status = acpclient::receive(client, line, 100);
            assert(status >= 0);
            if status == 0 { continue; }
            if status == 2 { break; }
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let event, err = json::parse(line, nodes, decoded);
            assert(err.len == 0);
            let update = json::member(json::member(event, "params"), "update");
            if value::text(update, "sessionUpdate") == "agent_message_chunk" {
                received.append(value::text(json::member(update, "content"), "text"));
            }
        }
        assert(received[..] == expected[..]);
    }
    acpclient::close(client);
    assert(!acpclient::prompt(client, question));
    print("ACP client smoke passed");
}
