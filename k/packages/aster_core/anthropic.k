namespace model;
import std;
import json;
import .value;
import .stream;
import .catalog;

fn anthropic_message(reply: Completion&, owner: i64, part: json::Node?, index: i64) -> bool {
    let kind = value::text(part, "type");
    if kind == "text" { return chunk(reply, owner, value::text(part, "text"), false); }
    if kind == "thinking" { return chunk(reply, owner, value::text(part, "thinking"), true); }
    if kind == "tool_use" {
        let key = str(index);
        let input = json::member(part, "input");
        var raw: u8[>..] = [];
        if input && input.first { value::write(raw, input); }
        return fragment(reply, reply.calls.len, value::text(part, "id"), value::text(part, "name"), raw, key);
    }
    return kind == "redacted_thinking";
}

fn anthropic_event(reply: Completion&, owner: i64, event: json::Node?, kind: const u8[:]) -> bool {
    if kind == "message_start" { return usage(reply, json::member(json::member(event, "message"), "usage"), true); }
    if kind == "message" {
        let content = json::member(event, "content");
        guard content else { return false; }
        var count = 0;
        json::each(content) { item =>
            if !anthropic_message(reply, owner, item, count) { return false; }
            count++;
        }
        if !usage(reply, json::member(event, "usage"), true) { return false; }
        reply.limited = value::text(event, "stop_reason") == "max_tokens";
        reply.terminal = true;
        reply.done = true;
        return true;
    }
    if kind == "content_block_start" {
        return anthropic_message(reply, owner, json::member(event, "content_block"), value::number(event, "index"));
    }
    let change = json::member(event, "delta");
    if kind == "content_block_delta" {
        let part = value::text(change, "type");
        if part == "text_delta" { return chunk(reply, owner, value::text(change, "text"), false); }
        if part == "thinking_delta" { return chunk(reply, owner, value::text(change, "thinking"), true); }
        if part == "input_json_delta" {
            let key = str(value::number(event, "index"));
            for c, i in reply.calls {
                if c.item[..] == key[..] { return fragment(reply, i, "", "", value::text(change, "partial_json"), ""); }
            }
            return false;
        }
        return part == "signature_delta";
    }
    if kind == "message_delta" {
        if !usage(reply, json::member(event, "usage"), true) { return false; }
        reply.limited = value::text(change, "stop_reason") == "max_tokens";
        return true;
    }
    if kind == "message_stop" { reply.terminal = true; reply.done = true; return true; }
    return kind == "ping" || kind == "content_block_stop";
}

fn anthropic_messages(out: u8[>..]&, history: const u8[:]) -> bool {
    let raw = str("[", history, "]");
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let messages, err = json::parse(raw, nodes, decoded);
    guard messages else { return false; }
    if err.len != 0 { return false; }
    var first = true;
    json::each(messages) { msg =>
        if !first { out.push(','); }
        first = false;
        let role = value::text(msg, "role");
        if role == "tool" {
            format(out, "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":", value::quoted(value::text(msg, "tool_call_id"))[..], ",\"content\":", value::quoted(value::text(msg, "content"))[..], "}]}");
        } else {
            format(out, "{\"role\":", value::quoted(role)[..], ",\"content\":[");
            let content = json::member(msg, "content");
            var sep = false;
            if content && value::is_array(content) {
                json::each(content) { part =>
                    if sep { out.push(','); }
                    sep = true;
                    if value::text(part, "type") == "image_url" {
                        let url = value::text(json::member(part, "image_url"), "url");
                        let prefix, data, ok = split_once(url, ";base64,");
                        if !ok || !starts_with(prefix, "data:image/") { return false; }
                        format(out, "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":", value::quoted(prefix[5..])[..], ",\"data\":", value::quoted(data)[..], "}}");
                    } else { value::write(out, part); }
                }
            } else if value::text(msg, "content").len > 0 {
                format(out, "{\"type\":\"text\",\"text\":", value::quoted(value::text(msg, "content"))[..], "}");
                sep = true;
            }
            let calls = json::member(msg, "tool_calls");
            if calls {
                json::each(calls) { call =>
                    if sep { out.push(','); }
                    sep = true;
                    let f = json::member(call, "function");
                    let args = value::text(f, "arguments");
                    var adoc: json::Node[>..] = [];
                    var buffer: u8[>..] = [];
                    let arg, bad = json::parse(args, adoc, buffer);
                    if bad.len > 0 || !value::is_object(arg) { return false; }
                    format(out, "{\"type\":\"tool_use\",\"id\":", value::quoted(value::text(call, "id"))[..], ",\"name\":", value::quoted(value::text(f, "name"))[..], ",\"input\":", args, "}");
                }
            }
            out.append("]}");
        }
    }
    return true;
}

fn anthropic_tools(out: u8[>..]&, child: bool, mode: i64, remote: const u8[:] = "", host: tools::HostFeatures = tools::HostFeatures { .. }) {
    let raw = str("[", tools::schemas(false, child, mode, remote, host)[..], "]");
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let items, err = json::parse(raw, nodes, decoded);
    guard items else { return; }
    if err.len > 0 { return; }
    var first = true;
    json::each(items) { item =>
        if !first { out.push(','); }
        first = false;
        let f = json::member(item, "function");
        format(out, "{\"name\":", value::quoted(value::text(f, "name"))[..], ",\"description\":", value::quoted(value::text(f, "description"))[..], ",\"input_schema\":");
        value::write(out, json::member(f, "parameters"));
        out.push('}');
    }
}
