namespace effects;
import std;
import sync;
import os;
import json;
import crypto;
import .store;
import .config;
import .value;
import .stream;
import .turn;
import .effect_log;
import .effect_workspace;
import .policy;

fn steer_key(session: const u8[:], run: const u8[:], request: const u8[:]) -> u8[>..] {
    let identity = str("[", value::quoted(session)[..], ",", value::quoted(run)[..], ",", value::quoted(request)[..], "]");
    return str("run-steer-v1:", digest("aster.code.steer-input.identity.v1", identity)[..]);
}

fn user_fact(log: Journal&, key: const u8[:], payload: const u8[:], durable: bool = true) -> bool {
    if !append(log, "user.message", key, "", payload, durable) { return false; }
    // The fact log alone advances the turn counter. Compaction, retries,
    // tool replies and resuming an interrupted prompt do not add a turn.
    if log.observer >= 0 { agent::post(agent::Event { kind: agent::TURN_COUNT, owner: log.observer, turns: log.turn, .. }); }
    return true;
}

fn steer(log: Journal&, text: const u8[:], request: const u8[:] = "") -> bool {
    let identity = if request.len > 0 { str(request) } else { store::unique() };
    let key = steer_key(log.subject, log.run_id, identity);
    return user_fact(log, key, str("{\"text\":", value::quoted(text)[..], "}"), true);
}

fn begin(log: Journal&, prompt: const u8[:], photos: const u8[:] = "") -> bool {
    carry_mutations(log);
    if log.verified {
        log.entries.clear();
        log.modified.clear();
        log.incomplete = false;
        log.previous.clear();
    }
    clear_directory_checks(log);
    log.checked_read.clear();
    log.read_digest.clear();
    log.keys.clear();
    log.background.clear();
    log.changed = false;
    log.verified = false;
    log.verified_suite = -1;
    log.observations = crypto::sha256_init();
    let key = str("m-", store::unique()[..]);
    let images = if photos.len > 0 { str(",\"images\":[", photos, "]") } else { str("") };
    return user_fact(log, key, str("{\"text\":", value::quoted(prompt)[..], images[..], "}"), false);
}

fn call_args(reply: const model::Completion&, i: i64) -> u8[>..] {
    let raw = model::arguments(reply, i);
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let args, err = json::parse(raw, nodes, strings);
    if err.len > 0 || !value::is_object(args) { return str(""); }
    return value::encode(args);
}

// Retain only the identity of a call rejected before dispatch. No arguments,
// permission grant, prepared invocation or tool result enter the next turn.
fn budget_denied(log: Journal&, name: const u8[:]) -> bool {
    let id = str("call_", store::unique()[..]);
    let step = str(log.turn, ":", log.cycle);
    let suffix = str(step[..], ":", id[..]);
    let payload = str("{\"kind\":\"tool\",\"call\":{\"id\":\"", id[..], "\",\"name\":",
        value::quoted(name)[..], ",\"args\":{},\"needs_confirmation\":false},\"tool_effect_protocol\":1}");
    return append(log, "model.turn", str("model:", step[..]), str("infer:", step[..]), payload) &&
        append(log, "budget.denied", str("budget-denied:", suffix[..]), str("budget:", suffix[..]), str("{\"toolCallId\":\"", id[..], "\"}"));
}

fn model_turn(log: Journal&, reply: const model::Completion&, calls: model::Call[>..]&) -> bool {
    var payload: u8[>..] = [];
    if reply.calls.len == 0 {
        format(payload, "{\"kind\":\"text\",\"text\":", value::quoted(reply.text)[..]);
    } else {
        payload.append("{\"kind\":\"tool\",\"call\":");
        for entry, i in reply.calls {
            var call = model::Call { name: entry.name, .. };
            call.id.append("call_");
            call.id.append(store::unique()[..]);
            calls.push(call);
            if i == 1 { payload.append(",\"also\":["); }
            if i > 1 { payload.push(','); }
            let args = call_args(reply, i);
            if args.len == 0 { return false; }
            format(payload, "{\"id\":", value::quoted(call.id)[..], ",\"name\":", value::quoted(call.name)[..],
                ",\"args\":", args[..], ",\"needs_confirmation\":false");
            if i == 0 && reply.text.len > 0 { format(payload, ",\"text\":", value::quoted(reply.text)[..]); }
            payload.push('}');
        }
        if calls.len > 1 { payload.push(']'); }
    }
    // Match the fact protocol's per-response count. Never use cumulative
    // billing, a tokenizer estimate or a previous turn when usage is absent.
    if reply.has_usage && reply.input > 0 { format(payload, ",\"prompt_tokens\":", reply.input); }
    payload.append(",\"tool_effect_protocol\":1}");
    let suffix = str(log.turn, ":", log.cycle);
    return append(log, "model.turn", str("model:", suffix[..]), str("infer:", suffix[..]), payload, false);
}

fn identity_json(log: const Journal&, run: const agent::Run&, call: const model::Call&, child: bool = false) -> u8[>..] {
    if child {
        return str("{\"turn\":", log.turn, ",\"cycle\":", log.cycle, ",\"tool_call_id\":", value::quoted(call.id)[..], ",\"batch_index\":0}");
    }
    let binding = digest("aster.k.tool-capability.v1", str(run.workspace[..], "\0", run.mode, "\0", run.denies[..], "\0", run.allows[..], "\0", run.host.memory, "\0", run.host.wiki, "\0", run.plugins.revision, "\0", run.remote));
    // Only the invocation about to be executed is prepared. Its position
    // within the remaining batch is zero, and the cycle advances on result.
    return str("{\"turn\":", log.turn, ",\"cycle\":", log.cycle, ",\"tool_call_id\":", value::quoted(call.id)[..],
        ",\"batch_index\":0,\"admission\":{\"run_id\":", value::quoted(log.run_id)[..], ",\"thread_id\":\"",
        log.subject[..], "\",\"capability_binding_digest\":\"", binding[..], "\"}}");
}

fn prepare(log: Journal&, identity: const u8[:], call: const model::Call&, args: const u8[:], mutating: bool) -> bool {
    let args_digest = digest("aster.code.tool-arguments.v1", args);
    let payload = str("{\"schema\":\"aster.code.tool-prepared.v1\",\"identity\":", identity, ",\"tool_name\":", value::quoted(call.name)[..],
        ",\"original_args_digest\":\"", args_digest[..], "\",\"effective_args_digest\":\"", args_digest[..],
        "\",\"recovery\":\"", if mutating { "never_replay" } else { "replay_safe" }, "\"}");
    if !register(log, identity, payload, mutating) { return false; }
    let entry = log.pending[log.pending.len - 1];
    return append(log, "tool.prepared", str("tool-prepared:", entry.key[..]), "", str("{\"prepared\":", payload[..], "}"), mutating);
}

// A missing exit code is distinct from a process exit or a built-in failure.
// Use the same value for the model observation and the durable receipt.
fn result_code(name: const u8[:], success: bool, declined: bool, cancelled: bool, status: i64) -> i64 {
    if status >= 0 { return status; }
    if declined || cancelled || name == "bash" { return -1; }
    return if success { 0 } else { 1 };
}

fn result(log: Journal&, identity: const u8[:], call: const model::Call&, success: bool, declined: bool, cancelled: bool,
          output: const u8[:], observation: const u8[:], exit_status: i64 = -1, raw: const u8[:] = "", photos: const u8[:] = "",
          report: const u8[:] = "", details: const u8[:] = "", window: ObservationWindow = ObservationWindow { .. }) -> bool {
    // Background admission adds its own obligation before the start result.
    let n = find_pending(log, digest("aster.code.tool-invocation.v1", identity));
    if n < 0 { return false; }
    let pending = log.pending[n];
    let interrupted = policy::receipt_cancelled(call.name[..] == "bash", exit_status, cancelled);
    let outcome = if success { "succeeded" } else if declined { "denied" } else if interrupted { "cancelled" } else { "failed" };
    let status = result_code(call.name, success, declined, interrupted, exit_status);
    let code = if status < 0 { str("null") } else { str(status) };
    var meta = str(",\"metadata\":{");
    // Only K-generated observations may contribute top-level metadata.
    // Keep external tool output and script values below their own keys.
    // A failed search can still have completed HTTP exchanges. Preserve
    // the engine observations in its receipt so a reload can explain the
    // failure. Denied and cancelled actions must not attest to any result.
    let failed_search = call.name[..] == "web_search" && !declined && !cancelled;
    if details.len > 0 && (success || failed_search) {
        var nodes: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let object, issue = json::parse(details, nodes, bytes);
        if details.len > 1048576 || issue.len > 0 || !value::is_object(object) ||
            json::member(object, "verification_author") || json::member(object, "verification_report") ||
            json::member(object, "host_refusal") || details[0] != '{' || details[details.len - 1] != '}' { return false; }
        if details.len > 2 { meta.append(details[1..details.len - 1]); meta.push(','); }
    }
    if exit_status >= 0 && call.name[..] == "bash" {
        var nodes: json::Node[>..] = [];
        var parsed: u8[>..] = [];
        let args, err = json::parse(raw, nodes, parsed);
        if err.len == 0 {
            format(meta, "\"exit_code\":", exit_status, ",\"verification_shell_command\":", value::quoted(value::text(args, "command"))[..], ",");
        }
    }
    if declined { meta.append("\"host_refusal\":\"permission_denied\","); }
    if report.len > 0 && success { format(meta, "\"verification_author\":\"host\",\"verification_report\":", report, ","); }
    if meta[meta.len - 1] == ',' { meta.pop(); }
    meta.push('}');
    let envelope = str("{\"kind\":\"aster.fact_tool_result\",\"text\":", value::quoted(output)[..], ",\"is_error\":",
        !success, ",\"images\":[", photos, "],\"exit_code\":", code[..], meta[..], ",\"outcome\":\"", outcome, "\",\"observation_incomplete\":",
        find(observation, "\"completeness\":\"incomplete\"") >= 0, "}");
    let receipt = str("{\"schema\":\"aster.code.tool-result.v1\",\"identity\":", identity,
        ",\"prepared_digest\":\"", pending.prepared[..], "\",\"outcome\":\"", outcome, "\",\"exit_code\":", code[..], ",\"output\":",
        value::quoted(envelope)[..], ",\"effects\":", observation, "}");
    let timing = if window.first > 0 { str(",\"observed_from_ns\":", window.first, ",\"observed_to_ns\":", window.last) } else { str("") };
    let payload = str("{\"toolCallId\":", value::quoted(call.id)[..], ",\"ok\":", success, timing[..], ",\"output\":\"\",\"receipt\":", receipt[..], "}");
    let suffix = str(log.turn, ":", log.cycle, ":", call.id[..]);
    if !append(log, "tool.result", str("tool-result:", suffix[..]), str("tool:", suffix[..]), payload, pending.unsafe) { return false; }
    if success { log.tool_runs++; }
    if log.keys.len > 0 { log.keys.push(','); }
    json::format_string(log.keys, pending.key);
    crypto::sha256_update(log.observations, observation);
    log.pending[n].pending = false;
    return true;
}

fn skipped(log: Journal&, id: const u8[:], reason: const u8[:]) -> bool {
    let payload = str("{\"toolCallId\":", value::quoted(id)[..], ",\"ok\":false,\"output\":", value::quoted(reason)[..], "}");
    let suffix = str(log.turn, ":", log.cycle, ":", id);
    return append(log, "tool.result", str("tool-result:", suffix[..]), str("tool:", suffix[..]), payload);
}

fn forced_stop(stop: const u8[:]) -> const u8[:] {
    if stop == "max_turn_requests" { return "tool_budget"; }
    if stop == "max_tokens" { return "response_truncated"; }
    return "";
}

fn complete(log: Journal&, stop: const u8[:] = "") -> bool {
    if stop == "cancelled" || unresolved(log)[..] != "[]" { return false; }
    let digest = cut(log.state);
    let state = if log.verified { "verified" } else if log.changed { "unverified" } else { "narrative" };
    let identity = if log.changed || log.verified { value::quoted(current_digest(log)) } else { str("null") };
    let forced = forced_stop(stop);
    let reason = if forced.len > 0 { value::quoted(forced) } else { str("null") };
    let data = str("{\"terminal\":\"", state, "\",\"effect_digest\":", identity[..], ",\"forced_stop\":", reason[..], ",\"receipt_keys\":[",
        log.keys[..], "],\"background_receipt_keys\":[", log.background[..], "],\"log_cut\":{\"seq\":", log.seq,
        ",\"digest\":\"", digest[..], "\"},\"log_byte_len\":", log.bytes, "}");
    return append(log, "turn.complete", str("turn-complete:", log.seq, ":", digest[..]), "", data);
}

fn reconcile(log: Journal&, workspace: const u8[:], recovered: bool, entries: i64 = config::DEFAULT_OBSERVATION_ENTRIES) -> u8[>..] {
    let keys = unresolved(log);
    let clear = keys[..] == "[]";
    var hash = str("null");
    if !clear {
        var snapshot = Snapshot { entry_limit: entries, .. };
        capture(snapshot, workspace, sync::CancelToken { .. }, true);
        if snapshot.partial {
            for item in log.pending {
                if item.pending && starts_with(item.key[..], "background:") { return str(""); }
            }
        }
        let stamp = workspace_digest(snapshot);
        let payload = reconciliation(log.subject, keys, stamp, time_ns() / 1000000);
        if !append(log, "effect.reconciled", reconcile_key(payload), "", payload) { return str(""); }
        for i in log.pending.len { log.pending[i].pending = false; }
        hash.clear();
        json::format_string(hash, stamp);
    }
    return str("{\"schema\":\"aster.acp.session-reconcile-effects.v1\",\"sessionId\":\"", log.subject[..],
        "\",\"recoveredRun\":", recovered, ",\"reconciledObligations\":", keys[..], ",\"workspaceDigest\":", hash[..],
        ",\"alreadyClear\":", clear, "}");
}
