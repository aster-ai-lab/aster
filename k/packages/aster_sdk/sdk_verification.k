namespace sdk;
import std;
import json;
import json.stream;
import text.unicode;
import aster_core;
import aster_packages;
import aster_os;
import .sdk;
import .sdk_tools;

struct VerificationCommand {
    id: u8[] = "",
    kind: u8[] = "",
    description: u8[] = "",
    command: u8[] = "",
    required: bool = false,
    timeout_ms: i64 = 0,
    expect_exit: i64 = 0,
}

fn valid_check(check: const VerificationCommand&) -> bool {
    return trim(check.id).len > 0 && check.id.len <= 256 && unicode::valid_utf8(check.id) &&
        check.kind.len <= 256 && unicode::valid_utf8(check.kind) &&
        check.description.len <= 65536 && unicode::valid_utf8(check.description) &&
        trim(check.command).len > 0 && check.command.len <= 65536 && !contains(check.command, 0) &&
        unicode::valid_utf8(check.command) && check.timeout_ms >= 0 && check.timeout_ms <= 600000 &&
        check.expect_exit >= 0 && check.expect_exit <= 2147483647;
}

// Host-provided commands only. Match a single approval to this exact shell
// call. Model turns and nested invocations cannot obtain this approval.
fn verification_request(event: const Update&, call: const u8[:], command: const u8[:]) -> bool {
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let body, issue = json::parse(event.data, nodes, buf);
    let tool = json::member(json::member(body, "params"), "toolCall");
    let args = json::member(tool, "rawInput");
    return issue.len == 0 && value::text(body, "method") == "session/request_permission" &&
        value::text(body, "id") == event.key && value::text(tool, "toolCallId") == call &&
        value::text(tool, "title") == "bash (host)" && value::text(args, "command") == command &&
        value::text(args, "sandbox_permissions") == "require_escalated";
}

fn verify_command(app: Agent&, id: i64, check: const VerificationCommand&) -> i64, bool {
    let args = str("{\"command\":", value::quoted(check.command)[..],
        ",\"sandbox_permissions\":\"require_escalated\",\"justification\":\"Host-controlled verification command\",",
        "\"timeout\":", if check.timeout_ms == 0 { 120000 } else { check.timeout_ms }, "}");
    if !governed_tool(app, id, "bash", args) { return -1, false; }
    let call = str("sdk_", app.sessions[id].prompt[..]);
    var answered = false;
    while app.sessions[id].active {
        let event, ok = stream(app);
        if !ok { continue; }
        decline_external(app, event);
        if event.kind == agent::REQUEST {
            let allow = !answered && event.owner == id && verification_request(event, call, check.command);
            if !confirm_tool_use(app, id, event.key, allow) { cancel(app, id); }
            answered = true;
        }
        if event.kind == agent::HOST_TOOL_RESULT {
            var table: json::Node[>..] = [];
            var buf: u8[>..] = [];
            let meta, issue = json::parse(event.metadata, table, buf);
            let status = value::number(meta, "exitCode", -1);
            let settled = issue.len == 0 && event.owner == id && value::text(meta, "callId") == call[..] &&
                !event.usage.incomplete && ((status == 0 && event.key == "completed") ||
                (status > 0 && event.key == "failed"));
            return status, settled;
        }
    }
    return -1, false;
}

// Preserve the exact bytes of fields owned by other clients, including
// floating point cost records. swalog also checks the prior snapshot.
fn stored_reports(app: const Agent&, id: i64, report: const u8[:], out: u8[>..]&) -> bool {
    if !valid(app, id) || app.sessions[id].active { return false; }
    let state = app.sessions[id];
    let owner = effects::fence(state.directory, str("run-owner-", state.session[..], ".lock"));
    if owner == 0 { return false; }
    defer filelock::release(owner);
    let root = store::snapshot_root(app.sessions_dir);
    var prior: u8[>..] = [];
    var raw: u8[>..] = [];
    if !store::snapshot_dir(root) ||
       !store::read_bounded(store::snapshot_path(root, state.session), store::MAX_HISTORY, prior) ||
       !store::read_bounded(config::join_path(state.directory, str(state.session[..], ".jsonl")), store::MAX_HISTORY, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let record, issue = json::parse(prior, nodes, buf);
    if issue.len > 0 || !snapshot::compatible(record, app.workspace, state.session, raw) ||
        !packages::snapshot_matches(record, state.package_context.binding) { return false; }
    var reader = json_stream::reader_new();
    var start = -1;
    var end = -1;
    loop {
        let token = json_stream::next_token(reader, prior);
        if token.kind == json_stream::TOK_ERROR { return false; }
        if token.kind == json_stream::TOK_EOF { break; }
        if token.kind != json_stream::TOK_KEY || reader.depth != 1 { continue; }
        var name: u8[>..] = [];
        if !json_stream::unescape_string(json_stream::token_slice(token, prior), name) { return false; }
        if name[..] != "verification_reports" { continue; }
        if start >= 0 || !value::is_array(json::member(record, "verification_reports")) { return false; }
        start = reader.pos;
        if !json_stream::skip_value(reader, prior) { return false; }
        end = reader.pos - 1;
        while start < end && prior[start] != '[' { start++; }
        if start >= end || prior[end] != ']' { return false; }
    }
    if report.len == 0 {
        if start < 0 { out.append("[]"); } else { out.append(prior[start..end+1]); }
        return true;
    }
    var updated: u8[>..] = [];
    if start < 0 {
        let length = trim_end(prior[..]).len;
        if length == 0 || prior[length-1] != '}' { return false; }
        format(updated, prior[..length-1], ",\"verification_reports\":[", report, "]", prior[length-1..]);
    } else {
        updated.append(prior[..end]);
        if trim(prior[start+1..end]).len > 0 { updated.push(','); }
        format(updated, report, prior[end..]);
    }
    return swalog::commit(root, state.session, prior, updated);
}

fn verification_reports(app: const Agent&, id: i64, out: u8[>..]&) -> bool {
    return stored_reports(app, id, "", out);
}

// Returning true means a report was produced and committed. Failed checks
// remain part of that report, including optional checks. Unbound reports
// never close a turn's effect digest.
fn verify_commands(app: Agent&, id: i64, subject: const u8[:], commands: const VerificationCommand[:],
                   out: u8[>..]&) -> bool {
    if !valid(app, id) || subject.len > 65536 || !unicode::valid_utf8(subject) || commands.len > 128 { return false; }
    for check, index in commands {
        if !valid_check(check) { return false; }
        for previous, j in commands {
            if j == index { break; }
            if previous.id == check.id { return false; }
        }
    }
    if !settle_memory(app) { return false; }
    var passed = true;
    var checks: u8[>..] = [];
    for check, index in commands {
        let code, ran = verify_command(app, id, check);
        let ok = policy::verification_passed(ran, code, check.expect_exit);
        passed = passed && ok;
        if index > 0 { checks.push(','); }
        format(checks, "{\"id\":", value::quoted(check.id)[..], ",\"kind\":", value::quoted(check.kind)[..],
            ",\"description\":", value::quoted(check.description)[..], ",\"required\":", check.required,
            ",\"suggested_tools\":[\"bash\"],\"status\":\"", if ok { "passed" } else { "failed" }, "\"");
        if !ok {
            let risk = if !ran { str("verification command could not run or was interrupted") }
                else { str("verification command exited with code ", code, ", expected ", check.expect_exit) };
            format(checks, ",\"residual_risk\":", value::quoted(risk)[..]);
        }
        checks.push('}');
    }
    let status = if commands.len == 0 { "skipped" } else if passed { "passed" } else { "failed" };
    let body = str("{\"schema\":\"aster.verification_report.v1\",\"subject\":", value::quoted(subject)[..],
        ",\"status\":\"", status, "\",\"checks\":[", checks[..], "]}");
    if !stored_reports(app, id, body, out) { return false; }
    out.append(body);
    return true;
}
