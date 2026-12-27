import std;
import os;
import json;
import aster_core;
import aster_vec;
import .protocol;

fn memory_rpc(server: const Server&, cat: const config::Catalog&, id: const u8[:], params: json::Node?, method: const u8[:], size: i64, view: memory::View&, collection: avec::Collection&) {
    let binding = json::member(params, "session_id");
    let bound = !memory::nullish(binding);
    let sid = value::text(params, "session_id");
    let index = find_session(server, sid);
    if method == "_aster/memory/flush" || method == "_aster/memory/dream" {
        if size > 12288 || sid.len == 0 || index < 0 { invalid(id, "Invalid memory session"); return; }
        if method == "_aster/memory/flush" { send_result(id, """{"flushed":true,"disposition":"flushed"}"""); }
        else { send_result(id, """{"disposition":"no_work","observation_count":0,"topics_affected":0}"""); }
        return;
    }
    let snapshot = method == "_aster/memory/snapshot";
    let keys = if snapshot { " workspace_root session_id layer count_only " } else { " workspace_root session_id request " };
    let request = json::member(params, "request");
    let supplied = value::text(params, "workspace_root");
    if size > 528384 || !memory::keys_valid(params, keys) || (bound && !memory::string(binding)) ||
        !memory::string(json::member(params, "workspace_root")) || (!snapshot && !memory::valid_request(request)) ||
        value::encode(params).len > (if snapshot { 8192 } else { 524288 }) { invalid(id, "Invalid memory request"); return; }
    let workspace = if index >= 0 && bound { server.sessions[index].workspace[..] } else { server.workspace[..] };
    var canonical: u8[>..] = [];
    if (bound && (sid.len == 0 || index < 0)) || supplied != workspace || !realpath(workspace, canonical) || canonical[..] != workspace {
        if snapshot { invalid(id, "Invalid live memory scope"); }
        else { failure(id, -32002, "Unknown workspace or session"); }
        return;
    }
    let dir = memory::directory(cat.memory_dir, workspace);
    let prefix = str("{\"workspace_root\":", value::quoted(workspace)[..], ",\"memory_directory\":", value::quoted(dir)[..]);
    if !snapshot {
        send_result(id, str(prefix[..], ",\"outcome\":", memory::manage_with(dir, request, view, collection)[..], "}"));
        return;
    }
    let layer = value::text(params, "layer");
    let count, has_count = json::as_bool(json::member(params, "count_only"));
    if (!has_count && json::member(params, "count_only")) || (layer != "session" && layer != "working" && !(layer == "durable" && count)) {
        invalid(id, "Invalid memory snapshot layer");
        return;
    }
    let response = str(prefix[..], ",\"layer\":\"", layer, "\"");
    if layer == "durable" {
        let page = memory::execute(dir, """{"operation":"list","query":""}""");
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let outcome, err = json::parse(page, nodes, decoded);
        let n = value::number(json::member(outcome, "Ok"), "total", -1);
        if err.len > 0 || n < 0 { failure(id, -32603, "Memory count unavailable"); return; }
        send_result(id, str(response[..], ",\"count\":", n, "}"));
        return;
    }
    send_result(id, str(response[..], if count { ",\"count\":0}" } else { ",\"items\":[]}" }));
}

fn memory_request(input: const u8[:]) -> u8[>..] {
    if input.len > 4096 { return str(""); }
    let operation, tail, _ = split_once(input, ' ');
    let arg = trim(tail);
    if operation == "" || operation == "list" { return str("{\"operation\":\"list\",\"query\":", value::quoted(arg)[..], "}"); }
    if operation == "next" {
        let end = find(arg, "}");
        if end < 0 { return str(""); }
        return str("{\"operation\":\"list\",\"cursor\":", value::quoted(arg[..end + 1])[..], ",\"query\":", value::quoted(trim(arg[end + 1..]))[..], "}");
    }
    if operation == "read" { return str("{\"operation\":\"read\",\"id\":", value::quoted(arg)[..], "}"); }
    if operation == "delete" {
        let pos = rfind(arg, " ");
        if pos < 0 { return str(""); }
        return str("{\"operation\":\"delete\",\"id\":", value::quoted(trim(arg[..pos]))[..], ",\"revision\":", value::quoted(arg[pos + 1..])[..], "}");
    }
    return str("");
}

fn memory_command(s: const Session&, cat: const config::Catalog&, arg: const u8[:], out: u8[>..]&) -> bool {
    var input: json::Node[>..] = [];
    var buffer: u8[>..] = [];
    let action, content = commands::parts(arg);
    if action == "remember" {
        let issue = retention::save_note(memory::directory(cat.memory_dir, s.workspace), s.workspace, s.id, content);
        if issue.len > 0 { out.append(issue); return false; }
        out.append("Saved workspace memory.");
        return true;
    }
    let raw = memory_request(arg);
    let req, error = json::parse(raw, input, buffer);
    if error.len > 0 || !memory::valid_request(req) {
        out.append("Usage: /memory [list [query] | next <cursor> [query] | read <id> | delete <id> <revision>]");
        return false;
    }
    let data = memory::manage(memory::directory(cat.memory_dir, s.workspace), req);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let result, err = json::parse(data, nodes, decoded);
    if err.len != 0 { out.append("Invalid memory result"); return false; }
    let failure = json::member(result, "Err");
    if failure {
        format(out, value::text(failure, "code"), ": ", value::text(failure, "message"));
        return false;
    }
    let ok = json::member(result, "Ok");
    let op = value::text(ok, "operation");
    if op == "read" {
        let item = json::member(ok, "item");
        format(out, "Memory ", value::quoted(value::text(item, "id"))[..], "\nType: ", value::text(item, "memory_type"),
            "\nRevision: ", value::text(item, "revision"), "\n\n", value::text(item, "content"));
    } else if op == "delete" {
        format(out, "Deleted memory ", value::quoted(value::text(ok, "id"))[..], ".");
    } else if op == "list" {
        format(out, "Stored memories: ", value::number(ok, "total"), "\n\n");
        let items = json::member(ok, "items");
        if items {
            json::each(items) { item =>
                var preview: u8[>..] = [];
                var n = 0;
                each_utf8(value::text(item, "content")) { scalar => if n < 160 { push_utf8(preview, scalar); n++; } }
                format(out, "- ", value::quoted(value::text(item, "id"))[..], " · ", value::text(item, "memory_type"), " · ", value::quoted(preview)[..], "\n");
            }
        }
        let cursor = value::text(ok, "next_cursor");
        if cursor.len > 0 { format(out, "\nNext page: /memory next ", cursor, " ", value::text(req, "query"), "\n"); }
    } else { out.append("Unexpected memory result"); return false; }
    return true;
}
