// The GenerateContent wire can split a candidate, its finish reason and its
// usage into separate SSE records. No partial batch is eligible for execution.
namespace model;
import std;
import json;
import .value;
import .stream;
import .turn;
import .store;
import .config;

const GEMINI_BYTES = 8388608;

fn gemini_origin(run: const agent::Run&) -> u8[>..] {
    let extra = config::request_headers(run.provider, run.model, run.session);
    var origin = str(run.provider.id[..]);
    var found = false;
    for line in split(extra[..], '\n') {
        let key, label, pair = split_once(line, ':');
        if !pair { continue; }
        let lower = str(trim(key));
        to_lower(lower[..]);
        if lower[..] == "x-aster-provider-id" {
            if found { return str(""); }
            origin.clear();
            origin.append(trim(label));
            found = true;
        }
    }
    if origin.len > 256 || !config::clean(origin) || trim(origin[..]).len != origin.len { return str(""); }
    return origin;
}

fn bind_response(reply: Completion&, run: const agent::Run&) {
    if config::protocol_of(run.provider) == "gemini" {
        let origin = gemini_origin(run);
        if origin.len > 0 && run.model.id.len <= 256 {
            reply.gemini_provider.append(origin[..]);
            reply.gemini_model.append(run.model.id[..]);
        }
    }
}

fn gemini_duplicates(obj: json::Node?, first: const u8[:], second: const u8[:]) -> bool {
    return json::member(obj, first) != null && json::member(obj, second) != null;
}

fn gemini_count(data: json::Node?, key: const u8[:], snake: const u8[:], fallback: i64) -> i64 {
    if gemini_duplicates(data, key, snake) { return -1; }
    let name = if json::member(data, key) { key } else { snake };
    if !json::member(data, name) { return fallback; }
    let n = value::number(data, name, -1);
    return if n >= 0 && n <= 2147483647 { n } else { -1 };
}

fn gemini_usage(reply: Completion&, data: json::Node?) -> bool {
    if !value::is_object(data) { return false; }
    let input = gemini_count(data, "promptTokenCount", "prompt_token_count", -1);
    let tool = gemini_count(data, "toolUsePromptTokenCount", "tool_use_prompt_token_count", 0);
    let cache = gemini_count(data, "cachedContentTokenCount", "cached_content_token_count", 0);
    let generated = gemini_count(data, "candidatesTokenCount", "candidates_token_count", 0);
    let thought = gemini_count(data, "thoughtsTokenCount", "thoughts_token_count", 0);
    let total = gemini_count(data, "totalTokenCount", "total_token_count", -1);
    if !policy::generation_usage(input, tool, generated, thought, cache, total) { return false; }
    reply.input = input + tool;
    reply.output = generated + thought;
    reply.cached = cache;
    reply.has_cache = json::member(data, "cachedContentTokenCount") != null || json::member(data, "cached_content_token_count") != null;
    reply.has_usage = true;
    return true;
}

fn gemini_part(reply: Completion&, owner: i64, part: json::Node?) -> bool {
    if !value::is_object(part) || gemini_duplicates(part, "thoughtSignature", "thought_signature") { return false; }
    var signature = json::member(part, "thoughtSignature");
    if !signature { signature .= json::member(part, "thought_signature"); }
    if signature {
        let _, valid = json::as_string(signature);
        if !valid { return false; }
    }
    let thought, marked = json::as_bool(json::member(part, "thought"));
    if !marked && json::member(part, "thought") { return false; }
    var count = 0;
    for key in split("text inlineData inline_data functionCall function_call functionResponse function_response fileData file_data executableCode executable_code codeExecutionResult code_execution_result toolCall tool_call toolResponse tool_response", ' ') {
        if json::member(part, key) { count++; }
    }
    if count > 1 || (count == 0 && !signature) { return false; }
    var call = json::member(part, "functionCall");
    if !call { call .= json::member(part, "function_call"); }
    var image = json::member(part, "inlineData");
    if !image { image .= json::member(part, "inline_data"); }
    if call {
        let name, valid = json::as_string(json::member(call, "name"));
        let native = json::member(call, "id");
        let id, supplied = json::as_string(native);
        let args = json::member(call, "args");
        if !valid || name.len == 0 || name.len > 128 || !config::clean(name) ||
            (native && (!supplied || id.len == 0 || !config::clean(id))) || (args && !value::is_object(args)) { return false; }
        let local = if supplied { str(id) } else { str("call_", store::unique()[..]) };
        let body = if args { value::encode(args) } else { str("{}") };
        if !fragment(reply, reply.calls.len, local, name, body, if supplied { "native" } else { "" }) { return false; }
    } else if image {
        if gemini_duplicates(image, "mimeType", "mime_type") { return false; }
        let mime = if json::member(image, "mimeType") { value::text(image, "mimeType") } else { value::text(image, "mime_type") };
        if !starts_with(mime, "image/") || value::text(image, "data").len == 0 { return false; }
    } else if json::member(part, "text") {
        let text, valid = json::as_string(json::member(part, "text"));
        if !valid || !chunk(reply, owner, text, thought) { return false; }
    } else if count > 0 { return false; }
    if reply.gemini_parts.len > 0 { reply.gemini_parts.push(','); }
    value::write(reply.gemini_parts, part);
    return reply.gemini_parts.len <= GEMINI_BYTES - 2;
}

fn gemini_delta(reply: Completion&, owner: i64, payload: const u8[:]) -> bool {
    if payload.len > GEMINI_BYTES - reply.gemini_bytes { return false; }
    reply.gemini_bytes += payload.len;
    var table: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let frame, err = json::parse(payload, table, decoded);
    if err.len > 0 || !value::is_object(frame) || json::member(frame, "error") ||
        gemini_duplicates(frame, "responseId", "response_id") || gemini_duplicates(frame, "usageMetadata", "usage_metadata") ||
        gemini_duplicates(frame, "promptFeedback", "prompt_feedback") { return false; }
    var source = json::member(frame, "responseId");
    if !source { source .= json::member(frame, "response_id"); }
    if source {
        let id, valid = json::as_string(source);
        if !valid || id.len == 0 || (reply.gemini_id.len > 0 && reply.gemini_id[..] != id) { return false; }
        if reply.gemini_id.len == 0 { reply.gemini_id.append(id); }
    }
    var feedback = json::member(frame, "promptFeedback");
    if !feedback { feedback .= json::member(frame, "prompt_feedback"); }
    if feedback {
        if gemini_duplicates(feedback, "blockReason", "block_reason") { return false; }
        let blocked = if json::member(feedback, "blockReason") { value::text(feedback, "blockReason") } else { value::text(feedback, "block_reason") };
        if blocked.len > 0 && blocked != "BLOCK_REASON_UNSPECIFIED" { reply.refused = true; return false; }
    }
    var totals = json::member(frame, "usageMetadata");
    if !totals { totals .= json::member(frame, "usage_metadata"); }
    if totals && !gemini_usage(reply, totals) { return false; }
    let candidates = json::member(frame, "candidates");
    guard candidates else { return true; }
    if !value::is_array(candidates) { return false; }
    let candidate = candidates.first;
    guard candidate else { return true; }
    if candidate.next || !value::is_object(candidate) || (json::member(candidate, "index") && value::number(candidate, "index", -1) != 0) ||
        gemini_duplicates(candidate, "finishReason", "finish_reason") { return false; }
    let content = json::member(candidate, "content");
    if content {
        if !value::is_object(content) { return false; }
        let role, known = json::as_string(json::member(content, "role"));
        if json::member(content, "role") && (!known || (role.len > 0 && role != "model")) { return false; }
        let parts = json::member(content, "parts");
        if parts {
            if !value::is_array(parts) || (reply.terminal && parts.first) { return false; }
            json::each(parts) { part => if !gemini_part(reply, owner, part) { return false; } }
        }
    }
    var finish = json::member(candidate, "finishReason");
    if !finish { finish .= json::member(candidate, "finish_reason"); }
    if finish {
        let reason, valid = json::as_string(finish);
        if !valid || (reply.terminal && reason != reply.gemini_finish[..]) { return false; }
        if reason.len == 0 || reason == "FINISH_REASON_UNSPECIFIED" || reply.terminal { return true; }
        if reason != "STOP" && reason != "MAX_TOKENS" {
            reply.refused = true;
            return false;
        }
        reply.gemini_finish.append(reason);
        reply.terminal = true;
        reply.limited = reason == "MAX_TOKENS";
    }
    return true;
}
