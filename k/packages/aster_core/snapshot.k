// Interchange with the product FileSessionStore. The local model wire is a
// separate representation; never persist provider keys, headers or endpoints.
namespace snapshot;
import std;
import os;
import json;
import json.stream;
import aster_os;
import .policy;
import .store;
import .effect_log;
import .turn;
import .value;
import .standing;
import .goal_source;
import .snapshot_wal;
import channel;
import .artifacts;
import aster_packages;
import base64;
import .git_tool;

const EMPTY_USAGE = """{"prompt_tokens":0,"completion_tokens":0,"total_tokens":0,"cache_read_tokens":null,"cache_write_tokens":null}""";
const OPTIONS = """
"auto_compact":true,"auto_compact_threshold":0.8,"storage_type":"file","confirmation_policy":{"enabled":true,"default_timeout_ms":1800000,"timeout_action":"Reject","yolo_lanes":[]},"max_parallel_tasks":8,"planning_mode":"Disabled","goal_tracking":false,"tool_presentation_profile":{"schema":"aster.code.tool-presentation-profile.v1","mode":"adaptive"},"tool_result_transform_policy":{"schema":"aster.code.tool-result-transform-policy.v1","max_output_bytes":16384,"head_bytes":10582,"tail_bytes":5290,"fold_repeated_lines":false,"repeated_line_threshold":3,"structured_sample_items":0}
""";

fn model_fields(model: const u8[:]) -> u8[>..] {
    let slash = find(model, "/");
    if slash < 1 || slash + 1 >= model.len { return str(""); }
    return str(",\"llm_config\":{\"provider\":", value::quoted(model[..slash])[..], ",\"model\":", value::quoted(model[slash+1..])[..], ",\"base_url\":null}");
}

fn initial(workspace: const u8[:], id: const u8[:], model: const u8[:], context: i64, now: i64, bound: const u8[:] = "") -> u8[>..] {
    let window = if context > 0 { context } else { 128000 };
    let key = value::quoted(id);
    let binding = if bound.len > 0 { str(",\"package_binding\":", bound) } else { str("") };
    return str("{\"schema_version\":1,\"session\":{\"id\":", key[..],
        binding[..], ",\"config\":{\"name\":\"\",\"workspace\":", value::quoted(workspace)[..],
        ",\"system_prompt\":null,\"max_context_length\":", window, ",", trim(OPTIONS), "},\"state\":\"Active\",\"messages\":[],",
        "\"context_usage\":{\"used_tokens\":0,\"max_tokens\":200000,\"percent\":0.0,\"turns\":0},\"total_usage\":", EMPTY_USAGE,
        ",\"total_cost\":0.0,\"model_name\":", value::quoted(model)[..], ",\"cost_records\":[],\"tool_names\":[],",
        "\"thinking_enabled\":false,\"thinking_budget\":null,\"created_at\":", now, ",\"updated_at\":", now,
        model_fields(model)[..], ",\"tasks\":[]},\"artifacts\":[],\"retained_artifact_uris\":[],\"trace_events\":[],\"run_records\":[],",
        "\"verification_reports\":[],\"subagent_tasks\":[],\"session_review\":{\"schema\":\"aster.code.session-review-store.v1\",\"sessionId\":", key[..], ",\"findings\":[]}}");
}

fn prepare_root(configured: const u8[:]) -> bool {
    if configured.len == 0 { return store::private_dir(store::product_home()); }
    if stat_kind(configured, false) == 2 { return true; }
    return stat_kind(configured, false) == 0 && os::make_dir_all(configured) && stat_kind(configured, false) == 2 && chmod(configured, 448);
}

fn create(configured: const u8[:], workspace: const u8[:], id: const u8[:], model: const u8[:], context: i64, bound: const u8[:] = "") -> bool {
    if !prepare_root(configured) { return false; }
    let root = store::snapshot_root(configured);
    let blank = initial(workspace, id, model, context, time_ns() / 1000000000, bound);
    return swalog::commit(root, id, "", blank);
}

fn compatible(record: json::Node?, workspace: const u8[:], id: const u8[:], raw: const u8[:]) -> bool {
    let session = json::member(record, "session");
    if !store::legacy_schema(record) || value::text(session, "id") != id ||
        value::text(json::member(session, "config"), "workspace") != workspace ||
        !value::is_array(json::member(session, "messages")) { return false; }
    let source = json::member(session, "durable_source");
    if value::number(record, "schema_version") == 1 { return true; }
    let seq = value::number(source, "sequence");
    var actual: u8[>..] = [];
    var expected: u8[>..] = [];
    return seq > 0 && scope::canonical(actual, source) && scope::ordered(scope::prefix(id, raw, seq), expected) && actual[..] == expected[..];
}

fn verify(configured: const u8[:], workspace: const u8[:], dir: const u8[:], id: const u8[:], outputs: channel::ByteChannel = channel::ByteChannel { id: 0 }, bound: const u8[:] = "") -> bool {
    var prior = agent::Usage { .. };
    return verify_usage(configured, workspace, dir, id, prior, outputs, bound);
}

fn verify_usage(configured: const u8[:], workspace: const u8[:], dir: const u8[:], id: const u8[:], prior: agent::Usage&, outputs: channel::ByteChannel = channel::ByteChannel { id: 0 }, bound: const u8[:] = "") -> bool {
    let root = store::snapshot_root(configured);
    let file = store::snapshot_path(root, id);
    if stat_kind(file, false) == 0 { return bound.len == 0; }
    var payload: u8[>..] = [];
    var raw: u8[>..] = [];
    if !store::snapshot_dir(root) || !store::read_bounded(file, store::MAX_HISTORY, payload) ||
        !store::read_bounded(config::join_path(dir, str(id, ".jsonl")), store::MAX_HISTORY, raw) { return false; }
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let record, issue = json::parse(payload, table, buf);
    if issue.len > 0 || !compatible(record, workspace, id, raw) || !packages::snapshot_matches(record, bound) ||
        !read_usage(json::member(record, "session"), prior) { return false; }
    return artifacts::restore(record, outputs);
}

fn arguments(input: const u8[:]) -> u8[>..] {
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let node, issue = json::parse(input, table, buf);
    if issue.len != 0 { return value::quoted(input); }
    return value::encode(node);
}

// Convert the provider-neutral OpenAI call representation to the original
// Message/ContentBlock wire. Tool outputs remain tool results on reload.
fn messages(history: const u8[:], out: u8[>..]&, answer: u8[>..]&) -> bool {
    var count = 0;
    return project_messages(history, out, answer, count);
}

fn project_messages(history: const u8[:], out: u8[>..]&, answer: u8[>..]&, count: i64&) -> bool {
    let wire = str("[", history, "]");
    var table: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let list, issue = json::parse(wire, table, buf);
    guard list else { return false; }
    if issue.len != 0 || !value::is_array(list) { return false; }
    var index = 0;
    var last = -1;
    json::each(list) { msg =>
        if value::text(msg, "role") == "assistant" { last = index; }
        index++;
    }
    count = index;
    index = 0;
    out.push('[');
    json::each(list) { msg =>
        if index > 0 { out.push(','); }
        let role = value::text(msg, "role");
        let text = store::text_content(json::member(msg, "content"));
        if index == last { answer.append(text[..]); }
        if role == "tool" {
            format(out, "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":",
                value::quoted(value::text(msg, "tool_call_id"))[..], ",\"content\":", value::quoted(text)[..], ",\"is_error\":null}]}");
        } else {
            if role != "user" && role != "assistant" { return false; }
            format(out, "{\"role\":\"", role, "\",\"content\":[");
            let calls = json::member(msg, "tool_calls");
            var has_block = text.len > 0 || !calls;
            if has_block { format(out, "{\"type\":\"text\",\"text\":", value::quoted(text)[..], "}"); }
            if calls {
                if role != "assistant" || !value::is_array(calls) { return false; }
                json::each(calls) { call =>
                    let function = json::member(call, "function");
                    if has_block { out.push(','); }
                    format(out, "{\"type\":\"tool_use\",\"id\":", value::quoted(value::text(call, "id"))[..],
                        ",\"name\":", value::quoted(value::text(function, "name"))[..], ",\"input\":",
                        arguments(value::text(function, "arguments"))[..], "}");
                    has_block = true;
                }
            }
            let native = json::member(msg, "_aster_gemini");
            if native {
                if role != "assistant" || !value::is_object(native) { return false; }
                if has_block { out.push(','); }
                format(out, "{\"type\":\"gemini_state\",\"state\":", value::encode(native)[..], "}");
            }
            out.push(']');
            if starts_with(text, "[Earlier conversation summary") || starts_with(text, "[host tool recovery]") ||
                starts_with(text, "[Context Summary:") { out.append(",\"transcript_visibility\":\"wire\""); }
            out.push('}');
        }
        index++;
    }
    out.push(']');
    return true;
}

fn read_usage(session: json::Node?, totals: agent::Usage&) -> bool {
    let previous = json::member(session, "total_usage");
    totals.input = value::number(previous, "prompt_tokens");
    totals.output = value::number(previous, "completion_tokens");
    totals.cached = value::number(previous, "cache_read_tokens");
    totals.cache_written = value::number(previous, "cache_write_tokens");
    if value::number(previous, "cache_read_tokens", -1) >= 0 { totals.cache_reports = 1; }
    if value::number(previous, "cache_write_tokens", -1) >= 0 { totals.write_reports = 1; }
    for count in [totals.input, totals.output, totals.cached, totals.cache_written] {
        if count < 0 || count > 1000000000000000 { return false; }
    }
    return true;
}

fn merge_counters(merged: agent::Usage&, delta: const agent::Usage&) -> bool {
    let input = policy::session_counter(merged.input, delta.input);
    let output = policy::session_counter(merged.output, delta.output);
    let read = policy::session_counter(merged.cached, delta.cached);
    let written = policy::session_counter(merged.cache_written, delta.cache_written);
    if input < 0 || output < 0 || read < 0 || written < 0 { return false; }
    merged.input = input;
    merged.output = output;
    merged.cached = read;
    merged.cache_written = written;
    merged.cache_reports += delta.cache_reports;
    merged.write_reports += delta.write_reports;
    return true;
}

fn usage(tokens: const agent::Usage&) -> u8[>..] {
    let reads = if tokens.cache_reports > 0 || tokens.cached > 0 { str(tokens.cached) } else { str("null") };
    let writes = if tokens.write_reports > 0 || tokens.cache_written > 0 { str(tokens.cache_written) } else { str("null") };
    return str("{\"prompt_tokens\":", tokens.input, ",\"completion_tokens\":", tokens.output, ",\"total_tokens\":", tokens.input + tokens.output,
        ",\"cache_read_tokens\":", reads[..], ",\"cache_write_tokens\":", writes[..], "}");
}

// Preserve the exact original bytes of unrelated fields and run receipts,
// including opaque artifacts and floating point values owned by the client.
fn replace_usage(prior: const u8[:], totals: const agent::Usage&, out: u8[>..]&, outputs: const u8[:] = "") -> bool {
    var reader = json_stream::reader_new();
    var session = false;
    var found = false;
    var wrote_usage = false;
    var wrote_artifacts = false;
    var end = 0;
    loop {
        let token = json_stream::next_token(reader, prior);
        if token.kind == json_stream::TOK_ERROR { return false; }
        if token.kind == json_stream::TOK_EOF { break; }
        if token.kind != json_stream::TOK_KEY || reader.depth > 2 { continue; }
        var name: u8[>..] = [];
        if !json_stream::unescape_string(json_stream::token_slice(token, prior), name) { return false; }
        if reader.depth == 1 {
            session = name[..] == "session";
            if session && found { return false; }
            if session { found = true; }
            if name[..] == "artifacts" && outputs.len > 0 {
                if wrote_artifacts || !json_stream::skip_value(reader, prior) { return false; }
                out.append(prior[end..token.end + 1]);
                out.push(':');
                out.append(outputs);
                end = reader.pos;
                wrote_artifacts = true;
            }
        } else if session && name[..] == "total_usage" {
            if wrote_usage || !json_stream::skip_value(reader, prior) { return false; }
            out.append(prior[end..token.end + 1]);
            out.push(':');
            out.append(usage(totals)[..]);
            end = reader.pos;
            wrote_usage = true;
        }
    }
    if !wrote_usage || (outputs.len > 0 && !wrote_artifacts) { return false; }
    out.append(prior[end..]);
    return true;
}

fn background(configured: const u8[:], workspace: const u8[:], dir: const u8[:], id: const u8[:], delta: const agent::Usage&) -> bool {
    if !store::valid_id(id) || stat_kind(dir, false) != 2 { return false; }
    let owner = effects::fence(dir, str("run-owner-", id, ".lock"));
    if owner == 0 { return false; }
    defer filelock::release(owner);
    return auxiliary(configured, workspace, dir, id, delta, "");
}

// The caller holds the session's run-owner lease. Auxiliary work can
// consume tokens and retain outputs without creating a conversation turn.
fn auxiliary(configured: const u8[:], workspace: const u8[:], dir: const u8[:], id: const u8[:],
             delta: const agent::Usage&, outputs: const u8[:]) -> bool {
    let root = store::snapshot_root(configured);
    var prior: u8[>..] = [];
    var raw: u8[>..] = [];
    if !store::snapshot_dir(root) || !store::read_bounded(store::snapshot_path(root, id), store::MAX_HISTORY, prior) ||
        !store::read_bounded(config::join_path(dir, str(id, ".jsonl")), store::MAX_HISTORY, raw) { return false; }
    var table: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let base, err = json::parse(prior, table, strings);
    var merged = agent::Usage { .. };
    var updated: u8[>..] = [];
    return err.len == 0 && compatible(base, workspace, id, raw) && read_usage(json::member(base, "session"), merged) &&
        merge_counters(merged, delta) && replace_usage(prior, merged, updated, outputs) &&
        (prior[..] == updated[..] || swalog::commit(root, id, prior, updated));
}

fn terminal(log: const effects::Journal&) -> u8[>..] {
    if !log.changed && !log.verified { return str("{\"kind\":\"narrative\"}"); }
    return str("{\"kind\":\"", if log.verified { "verified" } else { "unverified" }, "\",\"effect_digest\":\"", effects::current_digest(log)[..], "\"}");
}

// Persist immutable evidence in the same WAL commit as the terminal run.
// Failure to capture a Git tree must not turn a completed model run into a retry.
fn capture_workspace(run: const agent::Run&, stamp: i64, out: u8[>..]&) {
    if run.protocol_image.len == 0 { return; }
    format(out, ",\"agent_release_identity\":", value::quoted(run.protocol_image)[..]);
    if run.protocol_checkpoint.len > 0 {
        format(out, ",\"checkpoint_run_id\":", value::quoted(run.protocol_checkpoint)[..]);
    }
    if run.protocol_base.len == 0 { return; }
    let tree = gitops::capture_tree(run.workspace);
    var patch: u8[>..] = [];
    if !gitops::diff_trees(run.workspace, run.protocol_base, tree, patch) { return; }
    var encoded: u8[>..] = [];
    base64::encode(encoded, patch);
    format(out, ",\"workspace_change_set\":{\"base_tree\":\"git-tree:", run.protocol_base[..],
        "\",\"result_tree\":\"git-tree:", tree[..], "\",\"patch_digest\":\"", packages::sha256(patch)[..],
        "\",\"patch_bytes\":", patch.len, ",\"patch_base64\":\"", encoded[..], "\",\"observed_at_ms\":", stamp, "}");
}

fn record(run: const agent::Run&, log: const effects::Journal&, totals: const agent::Usage&, prompt: const u8[:], answer: const u8[:],
          stop: const u8[:], stamp: i64) -> u8[>..] {
    let begin = min(stamp, run.started_ms);
    let status = if stop == "cancelled" { "cancelled" } else if stop == "end_turn" && totals.verdict != 3 && totals.verdict != 4 { "completed" } else { "failed" };
    let done = status == "completed";
    let raw = value::quoted(prompt);
    let text = value::quoted(answer);
    var out = str("{\"snapshot\":{\"id\":", value::quoted(log.run_id)[..], ",\"session_id\":", value::quoted(run.session)[..],
        ",\"status\":\"", status, "\",\"prompt\":", raw[..], ",\"created_at_ms\":", begin, ",\"updated_at_ms\":", stamp);
    if done { format(out, ",\"result_text\":", text[..]); }
    capture_workspace(run, stamp, out);
    let bound = run.package_context.binding[..];
    if bound.len > 0 { format(out, ",\"package_binding\":", bound); }
    let sequence = if bound.len > 0 { 2 } else { 1 };
    let event_count = if done { sequence + 1 } else { sequence };
    format(out, ",\"event_count\":", event_count, "},\"events\":[{\"sequence\":0,\"timestamp_ms\":", begin,
        ",\"event\":{\"type\":\"agent_start\",\"prompt\":", raw[..], "}}");
    if bound.len > 0 {
        format(out, ",{\"sequence\":1,\"timestamp_ms\":", begin,
            ",\"event\":{\"type\":\"package_context_bound\",\"binding\":", bound, "}}");
    }
    if done {
        format(out, ",{\"sequence\":", sequence, ",\"timestamp_ms\":", stamp, ",\"event\":{\"type\":\"agent_end\",\"text\":", text[..],
            ",\"usage\":", usage(totals)[..],
            ",\"verification_summary\":{\"status\":\"", if log.verified { "passed" } else { "skipped" }, "\",\"report_count\":0,\"required_check_count\":0,",
            "\"pending_required_check_count\":0,\"failed_check_count\":0,\"residual_risk_count\":0},\"completion_terminal\":", terminal(log)[..], "}}");
    }
    out.append("]}");
    return out;
}

// Replay the existing snapshot without changing its other host-owned fields.
// Retained artifacts, prior runs, review findings and package bindings survive.
fn merge_session(run: const agent::Run&, old: json::Node?, source: const u8[:], projected: const u8[:], totals: const agent::Usage&,
                 now: i64, out: u8[>..]&) -> bool {
    guard old else { return false; }
    var merged = agent::Usage { .. };
    if !read_usage(old, merged) || !merge_counters(merged, totals) { return false; }
    var catalog: u8[>..] = [];
    if !standing::names_for(run.mode, run.remote, run.host, catalog) { return false; }
    let name = str(run.provider.id[..], "/", run.model.id[..]);
    out.push('{');
    var comma = false;
    if source != "null" {
        format(out, "\"durable_source\":", source);
        comma = true;
    }
    json::each(old) { field =>
        if field.key != "durable_source" {
            if comma { out.push(','); }
            comma = true;
            json::format_key(out, field.key);
            if field.key == "updated_at" { format(out, now); }
            else if field.key == "model_name" { json::format_string(out, name); }
            else if field.key == "llm_config" {
                format(out, "{\"provider\":", value::quoted(run.provider.id)[..], ",\"model\":", value::quoted(run.model.id)[..], ",\"base_url\":null}");
            } else if field.key == "messages" { out.append(projected); }
            else if field.key == "tool_names" { format(out, "[", catalog[..], "]"); }
            else if field.key == "total_usage" { out.append(usage(merged)[..]); }
            else { value::write(out, field); }
        }
    }
    out.push('}');
    return true;
}

fn merge_record(records: json::Node?, addition: const u8[:], run: const agent::Run&, log: const effects::Journal&, out: u8[>..]&) -> bool {
    if records && !value::is_array(records) { return false; }
    out.push('[');
    var count = 0;
    if records {
        json::each(records) { row =>
            let prior = json::member(row, "snapshot");
            if value::text(prior, "session_id") != run.session[..] || value::text(prior, "id") == log.run_id[..] { return false; }
            if count > 0 { out.push(','); }
            value::write(out, row);
            count++;
        }
    }
    if addition.len != 0 {
        if count > 0 { out.push(','); }
        out.append(addition);
    }
    out.push(']');
    return true;
}

fn persist(run: const agent::Run&, log: const effects::Journal&, history: const u8[:], totals: const agent::Usage&, prompt: const u8[:], stop: const u8[:]) -> bool {
    let model = str(run.provider.id[..], "/", run.model.id[..]);
    // history.k.json is a derived cache bound by SHA-256 to the already-synced .jsonl journal.
    if !store::save(run.directory, run.session, model, history, run.unattended) { return false; }
    if run.unattended { return true; }
    if !prepare_root(run.sessions_dir) { return false; }
    let root = store::snapshot_root(run.sessions_dir);
    let file = store::snapshot_path(root, run.session);
    var prior: u8[>..] = [];
    if stat_kind(file, false) != 0 && (!store::snapshot_dir(root) || !store::read_bounded(file, store::MAX_HISTORY, prior)) { return false; }
    let stamp = time_ns() / 1000000;
    let body = if prior.len == 0 { initial(run.workspace, run.session, model, run.model.context, stamp / 1000, run.package_context.binding) } else { str(prior[..]) };
    var table: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let base, err = json::parse(body, table, strings);
    guard base else { return false; }
    var raw: u8[>..] = [];
    if err.len != 0 || !store::read_bounded(log.file, store::MAX_HISTORY, raw) || log.bytes != raw.len ||
        !compatible(base, run.workspace, run.session, raw) || !packages::snapshot_matches(base, run.package_context.binding) { return false; }
    let source = scope::prefix(run.session, raw);
    var projected: u8[>..] = [];
    var answer: u8[>..] = [];
    var count = 0;
    if source.len == 0 || !project_messages(history, projected, answer, count) { return false; }
    let addition = if stop == "compacted" { str("") } else { record(run, log, totals, prompt, answer, stop, stamp) };
    var updated = str("{\"schema_version\":", if source[..] == "null" { 1 } else { 2 }, ",\"session\":");
    if !merge_session(run, json::member(base, "session"), source, projected, totals, stamp / 1000, updated) { return false; }
    var had_records = false;
    var had_artifacts = false;
    json::each(base) { field =>
        if field.key != "schema_version" && field.key != "session" {
            updated.push(',');
            json::format_key(updated, field.key);
            if field.key == "artifacts" && run.outputs.id != 0 {
                if had_artifacts || !artifacts::snapshot_array(run, updated) { return false; }
                had_artifacts = true;
            } else if field.key == "run_records" {
                if had_records || !merge_record(field, addition, run, log, updated) { return false; }
                had_records = true;
            } else { value::write(updated, field); }
        }
    }
    if !had_artifacts && run.outputs.id != 0 {
        updated.append(",\"artifacts\":");
        if !artifacts::snapshot_array(run, updated) { return false; }
    }
    if !had_records {
        updated.append(",\"run_records\":");
        if !merge_record(null, addition, run, log, updated) { return false; }
    }
    updated.push('}');
    if !swalog::commit(root, run.session, prior, updated) { return false; }
    if log.observer >= 0 {
        agent::post(agent::Event { kind: agent::MESSAGE_COUNT, owner: log.observer, messages: count, .. });
    }
    return true;
}
