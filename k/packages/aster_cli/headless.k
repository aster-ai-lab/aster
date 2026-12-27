namespace cli;
import std;
import os;
import json;
import uuid;
import path;
import text.unicode;
import base64;
import aster_core.store_files;
import aster_packages.identity;
import aster_json;
import aster_acp_client;
import aster_os;
import .options;
import .persistence;
import .usage;

root struct Turn {
    started: i64,
    text: u8[>..] = [],
    thinking: u8[>..] = [],
    directory: u8[>..] = [],
}

fn headless(options: const Options&, identity: const u8[:]) -> i32 {
    var raw: u8[>..] = [];
    var prompt_nodes: json::Node[>..] = [];
    var prompt_strings: u8[>..] = [];
    let blocks, problem = read_prompt(options, raw, prompt_nodes, prompt_strings);
    if problem.len != 0 {
        let source = if options.source == .File { str("'", options.prompt[..], "'") }
            else if options.source == .Json { str("--prompt-json") } else { str("--single") };
        write_stderr(str("Error: ", source[..], ": ", problem, "\n"));
        return 1;
    }
    var turn = Turn { started: clock_ns(), .. };
    if !realpath(options.directory, turn.directory) {
        write_stderr("Error: Invalid working directory\n");
        return 1;
    }
    var client = acpclient::Client { disable_web_search: options.disable_web_search,
        tool_options: options.tool_options, max_turns: options.max_turns, .. };
    defer acpclient::close(client);
    if !acpclient::open(client, identity, turn.directory, options.model, options.effort,
                        false, options.resume, options.continue_last, launch_mode(options), "",
                        options.fork_session, options.sandbox, options.session_id) {
        acpclient::startup_error(client, "Error: ");
        return 1;
    }
    if !duplex::prepare_output() { return 1; }
    var journal = projection::Journal { .. };
    defer { if journal.lock != 0 { filelock::release(journal.lock); } }
    if !projection::begin(journal, client, turn.directory, blocks) {
        write_stderr("Error: Cannot open local session history\n");
        return 1;
    }
    if !acpclient::prompt_blocks(client, value::encode(blocks), options.output_schema) {
        write_stderr(str("Error: ", client.error[..], "\n"));
        return 1;
    }
    var line: u8[>..] = [];
    loop {
        if is_cancelled() {
            acpclient::cancel(client);
            return 130;
        }
        let status = acpclient::receive(client, line, 100);
        if status == 0 { continue; }
        if status < 0 {
            // SIGINT can interrupt the blocking read after the loop's cancellation check.
            if is_cancelled() { return 130; }
            write_stderr(str("Error: ", client.error[..], "\n"));
            return 1;
        }
        var nodes: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let packet, error = json::parse(line, nodes, strings);
        if error.len != 0 { return 1; }
        if status == 2 {
            let result = json::member(packet, "result");
            guard result else { return 1; }
            let title = value::text(json::member(result, "_meta"), "sessionTitle");
            if journal.lock != 0 && ((title.len > 0 && !projection::patch(journal, title, false)) ||
                !usage::persist(journal.directory, client.session, result)) {
                write_stderr("Error: Cannot save local session metadata\n");
                return 1;
            }
            let completed = value::text(result, "stopReason") == "end_turn";
            let meta = json::member(result, "_meta");
            var problem = value::text(meta, "structuredOutputError");
            if completed && options.output_schema.len > 0 && !json::member(meta, "structuredOutput") && problem.len == 0 {
                problem = "Missing structured output";
            }
            if completed && problem.len > 0 { write_stderr(str("Error: ", problem, "\n")); }
            let code = output_code(finish(turn, options.output, client, result, problem));
            return if completed && problem.len == 0 { code } else { 1 };
        }
        if value::text(packet, "method") != "session/update" { continue; }
        let params = json::member(packet, "params");
        if !projection::record(journal, client, params) {
            acpclient::cancel(client);
            write_stderr("Error: Cannot append local session history\n");
            return 1;
        }
        let update = json::member(params, "update");
        let kind = value::text(update, "sessionUpdate");
        var written: i32 = 0;
        if kind == "available_commands_update" {
            written = announce(turn, options.output, client, json::member(update, "availableCommands"));
        } else if kind == "agent_message_chunk" || kind == "agent_thought_chunk" {
            let text = value::text(json::member(update, "content"), "text");
            let thought = kind == "agent_thought_chunk";
            if text.len == 0 { continue; }
            if options.output == .Plain {
                if !thought { written = duplex::write_stream(text); }
            } else if options.output == .Stream {
                let label = if thought { "thinking" } else { "text" };
                written = duplex::write_stream(str("{\"type\":\"", label, "\",\"data\":", value::quoted(text)[..], "}\n"));
            } else {
                if text.len > 67108864 - turn.text.len - turn.thinking.len {
                    acpclient::cancel(client);
                    write_stderr("Error: Response exceeds the headless output limit\n");
                    return 1;
                }
                if thought { turn.thinking.append(text); }
                else { turn.text.append(text); }
            }
        }
        if written != 0 {
            acpclient::cancel(client);
            return output_code(written);
        }
    }
}

fn output_code(status: i32) -> i32 {
    if status == 1 { write_stderr("Error: Cannot write to stdout\n"); }
    return max(0, status);
}

fn read_prompt(options: const Options&, raw: u8[>..]&, nodes: json::Node[>..]&,
               strings: u8[>..]&) -> json::Node?, const u8[:] {
    var input: u8[>..] = [];
    var structured = options.source == .Json;
    if options.source == .File {
        var file: u8[>..] = [];
        if !realpath(options.prompt, file) || !store::read_bounded(file, store::MAX_HISTORY, input) {
            return null, "Failed to read prompt file";
        }
        structured = path::ext(options.prompt) == ".json";
    } else { input.append(options.prompt[..]); }
    if !unicode::valid_utf8(input) { return null, "Invalid UTF-8"; }
    if structured { raw.append(input[..]); }
    else {
        var start = input.len;
        var end = 0;
        var i = 0;
        while i < input.len {
            var cp: u32 = 0;
            var width = 0;
            if !unicode::decode_rune(input, i, cp, width) { return null, "Invalid UTF-8"; }
            if !packages::space(cp) {
                start = min(start, i);
                end = i + width;
            }
            i += width;
        }
        if end == 0 { return null, "prompt is empty"; }
        raw.append("[{\"type\":\"text\",\"text\":");
        json::format_string(raw, input[start..end]);
        raw.append("}]");
    }
    if raw.len > store::MAX_HISTORY { return null, "Prompt exceeds the ACP input limit"; }
    let doc, error = json::parse(raw, nodes, strings);
    if error.len != 0 { return null, "Invalid JSON"; }
    if value::is_object(doc) && value::text(doc, "type") != "acp" { return null, "Expected an ACP wrapper"; }
    let blocks = if value::is_object(doc) { json::member(doc, "content") } else { doc };
    guard blocks else { return null, "Missing content"; }
    if !value::is_array(blocks) { return null, "Expected an array of ACP content blocks"; }
    if !blocks.first { return null, "content blocks array is empty"; }
    var content = false;
    json::each(blocks) { part =>
        let kind = value::text(part, "type");
        if kind == "text" {
            let text, valid = json::as_string(json::member(part, "text"));
            if !valid { return null, "Invalid ACP text"; }
            for c in text { if !is_space(c) { content = true; break; } }
        } else if kind == "image" {
            let mime = value::text(part, "mimeType");
            if mime != "image/jpeg" && mime != "image/png" && mime != "image/webp" && mime != "image/gif" {
                return null, "Unsupported ACP image format";
            }
            let data = value::text(part, "data");
            var decoded: u8[>..] = [];
            if data.len == 0 || data.len > 27962028 || !base64::decode_strict(decoded, data) || decoded.len == 0 {
                return null, "Invalid ACP image data";
            }
            content = true;
        } else { return null, "Unsupported ACP content block (expected text or image)"; }
    }
    if !content { return null, "prompt is empty"; }
    return blocks, "";
}

fn identifier() -> u8[>..] {
    var id: u8[>..] = [];
    uuid::format(uuid::v4(), id);
    return id;
}

fn announce(turn: const Turn&, output: Output, client: const acpclient::Client&, commands: json::Node?) -> i32 {
    if output != .Messages && output != .Stream { return 0; }
    var names = str("[");
    if commands {
        json::each(commands) { entry =>
            if names.len > 1 { names.push(','); }
            json::format_string(names, value::text(entry, "name"));
        }
    }
    names.push(']');
    if output == .Stream {
        return duplex::write_stream(str("{\"type\":\"available_commands\",\"tools\":[],\"commands\":", names[..], "}\n"));
    } else {
        return duplex::write_stream(str("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":", value::quoted(client.session)[..],
            ",\"apiKeySource\":\"oauth\",\"model\":", value::quoted(client.current_model)[..],
            ",\"cwd\":", value::quoted(turn.directory)[..],
            ",\"permissionMode\":", value::quoted(if client.mode[..] == "yolo" { "bypassPermissions" } else { client.mode[..] }),
            ",\"tools\":[],\"slash_commands\":", names[..],
            ",\"mcp_servers\":[],\"skills\":[],\"uuid\":\"", identifier()[..], "\"}\n"));
    }
}

struct Usage {
    input: i64,
    output: i64,
    cached: i64,
    written: i64,
    reasoning: i64,
    turns: i64,
    incomplete: bool,
    partial: bool,
}

fn read_usage(data: json::Node?) -> Usage {
    let input = max(0, value::number(data, "inputTokens"));
    let cached = min(input, max(0, value::number(data, "cachedReadTokens")));
    let written = min(input - cached, max(0, value::number(data, "cacheCreationTokens")));
    return Usage {
        input: input - cached - written,
        output: max(0, value::number(data, "outputTokens")),
        cached: cached, written: written,
        reasoning: value::number(data, "reasoningTokens"),
        turns: value::number(data, "numTurns"),
        incomplete: value::flag(data, "usageIsIncomplete"),
        partial: value::flag(data, "costIsPartial"),
    };
}

fn finish(turn: const Turn&, output: Output, client: const acpclient::Client&, result: json::Node?,
          problem: const u8[:]) -> i32 {
    let reason = value::text(result, "stopReason");
    let meta = json::member(result, "_meta");
    let usage = read_usage(json::member(meta, "usage"));
    let limited = reason == "max_turn_requests";
    if reason != "end_turn" {
        write_stderr(str("Error: ", reason, "\n"));
        if !limited || output == .Plain { return 0; }
        if output == .Messages { return message_result(turn, client, usage, true); }
        if output == .Stream {
            let sent = duplex::write_stream(str("{\"type\":\"max_turns_reached\",\"num_turns\":", usage.turns, "}\n"));
            if sent != 0 { return sent; }
        }
    }
    if output == .Plain { return duplex::write_stream("\n"); }
    if output == .Messages {
        return messages(turn, client, usage, json::member(meta, "structuredOutput"), problem);
    }
    let pretty = output == .Json;
    let comma = if pretty { ",\n  " } else { "," };
    let nested = if pretty { ",\n    " } else { "," };
    let sep = if pretty { ": " } else { ":" };
    var out: u8[>..] = [];
    if pretty {
        format(out, "{\n  \"text\": ", value::quoted(turn.text)[..]);
        if turn.thinking.len > 0 { format(out, comma, "\"thinking\"", sep, value::quoted(turn.thinking)[..]); }
    } else { out.append("{\"type\":\"end\""); }
    format(out, comma, "\"stopReason\"", sep, value::quoted(reason)[..],
        comma, "\"sessionId\"", sep, value::quoted(client.session)[..],
        comma, "\"requestId\"", sep, value::quoted(value::text(meta, "requestId"))[..]);
    if usage.turns > 0 {
        format(out, comma, "\"usage\"", sep, if pretty { "{\n    " } else { "{" },
            "\"input_tokens\"", sep, usage.input,
            nested, "\"cache_read_input_tokens\"", sep, usage.cached,
            nested, "\"cache_creation_input_tokens\"", sep, usage.written,
            nested, "\"output_tokens\"", sep, usage.output,
            nested, "\"reasoning_tokens\"", sep, usage.reasoning,
            nested, "\"total_tokens\"", sep, value::number(json::member(meta, "usage"), "totalTokens"),
            if pretty { "\n  }" } else { "}" }, comma, "\"num_turns\"", sep, usage.turns);
    }
    if usage.incomplete { format(out, comma, "\"usage_is_incomplete\"", sep, "true"); }
    if usage.partial { format(out, comma, "\"cost_is_partial\"", sep, "true"); }
    let item = json::member(meta, "structuredOutput");
    if problem.len > 0 { format(out, comma, "\"structuredOutputError\"", sep, value::quoted(problem)[..]); }
    else if item && !limited {
        format(out, comma, "\"structuredOutput\"", sep);
        value::write(out, item);
    }
    let terminal = if limited { "max_turn_requests" } else if problem.len > 0 { "structured_output_error" } else { "completed" };
    format(out, comma, "\"outcome\"", sep, if limited || problem.len > 0 { "\"failed\"" } else { "\"completed\"" },
        comma, "\"terminalReason\"", sep, value::quoted(terminal)[..], if pretty { "\n}" } else { "}" });
    out.push('\n');
    return duplex::write_stream(out);
}

fn messages(turn: const Turn&, client: const acpclient::Client&, usage: Usage, item: json::Node?, problem: const u8[:]) -> i32 {
    let session = value::quoted(client.session);
    let text = value::quoted(turn.text);
    var content = str("[");
    if turn.thinking.len > 0 {
        format(content, "{\"type\":\"thinking\",\"thinking\":", value::quoted(turn.thinking)[..], "},");
    }
    format(content, "{\"type\":\"text\",\"text\":", text[..], "}]");
    let written = duplex::write_stream(str("{\"type\":\"assistant\",\"message\":{\"id\":\"msg_0\",\"type\":\"message\",\"role\":\"assistant\",\"model\":",
        value::quoted(client.current_model)[..], ",\"content\":", content[..],
        ",\"stop_reason\":\"end_turn\",\"stop_sequence\":null,\"usage\":{\"input_tokens\":0,\"output_tokens\":0,",
        "\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}},\"parent_tool_use_id\":null,\"session_id\":",
        session[..], ",\"uuid\":\"", identifier()[..], "\"}\n"));
    if written != 0 { return written; }
    return message_result(turn, client, usage, false, item, problem);
}

fn message_result(turn: const Turn&, client: const acpclient::Client&, usage: Usage, limited: bool,
                  item: json::Node? = null, problem: const u8[:] = "") -> i32 {
    let session = value::quoted(client.session);
    let text = value::quoted(turn.text);
    var subtype: u8[>..] = [];
    if limited { subtype.append("\"error_max_turns\",\"is_error\":true,\"errors\":[\"Maximum turns reached\"]"); }
    else if problem.len > 0 {
        format(subtype, "\"error_max_structured_output_retries\",\"is_error\":true,\"errors\":[", value::quoted(problem)[..], "]");
    } else {
        subtype.append("\"success\",\"is_error\":false");
        if item {
            subtype.append(",\"structured_output\":");
            value::write(subtype, item);
        }
    }
    return duplex::write_stream(str("{\"type\":\"result\",\"subtype\":", subtype[..], ",\"duration_ms\":",
        (clock_ns() - turn.started) / 1000000, ",\"duration_api_ms\":0,\"num_turns\":", usage.turns,
        ",\"result\":", text[..], ",\"stop_reason\":", if limited { "\"max_turn_requests\"" } else { "\"end_turn\"" },
        ",\"total_cost_usd\":0.0,\"usage\":{\"input_tokens\":",
        usage.input, ",\"output_tokens\":", usage.output, ",\"cache_read_input_tokens\":", usage.cached,
        ",\"cache_creation_input_tokens\":", usage.written,
        ",\"server_tool_use\":{\"web_search_requests\":0}},\"modelUsage\":{},\"session_id\":",
        session[..], ",\"uuid\":\"", identifier()[..], "\",\"outcome\":",
        if limited { "\"failed\",\"terminalReason\":\"max_turn_requests\"" }
        else if problem.len > 0 { "\"failed\",\"terminalReason\":\"structured_output_error\"" }
        else { "\"completed\",\"terminalReason\":\"completed\"" }, "}\n"));
}
