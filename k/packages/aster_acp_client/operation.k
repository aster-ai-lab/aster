namespace acpclient;
import std;
import json;
import uuid;
import aster_json;

enum Operation { None, Worktree, Delete, Reconcile, Compact, Snapshot, Question, Recap, Page, Prefix, Skills, Workflows, Plugins, Hooks, Marketplace }
const OP_RESULT = 8;
const OP_ERROR = 9;

struct Control {
    id: i64 = 0,
    kind: Operation = .None,
    cancel_id: i64 = 0,
}

fn side(kind: Operation) -> bool {
    return kind == .Question || kind == .Recap;
}

fn accepted(kind: Operation, result: json::Node?, session: const u8[:]) -> bool {
    if topic(kind).len > 0 { return resource_result(kind, result, session); }
    if kind == .Delete { return value::fields(result, " success ") && value::flag(result, "success"); }
    if kind == .Compact || kind == .Snapshot { return value::fields(result, " "); }
    if side(kind) {
        let body = json::member(result, "result");
        let answer = value::text(body, "answer");
        return value::fields(result, " result ") && value::fields(body, " answer ") &&
            trim(answer).len > 0 && answer.len <= 32768;
    }
    if kind != .Reconcile || !value::fields(result, " schema sessionId recoveredRun reconciledObligations workspaceDigest alreadyClear ") ||
       value::text(result, "schema") != "aster.acp.session-reconcile-effects.v1" || value::text(result, "sessionId") != session { return false; }
    let clear, valid = json::as_bool(json::member(result, "alreadyClear"));
    let keys = json::member(result, "reconciledObligations");
    if !valid || !value::is_array(keys) { return false; }
    guard keys else { return false; }
    var count = 0;
    json::each(keys) { entry =>
        let key, ok = json::as_string(entry);
        if !ok || key.len == 0 { return false; }
        count++;
    }
    if clear { return count == 0; }
    return count > 0 && value::text(result, "workspaceDigest").len > 0;
}

fn operation_params(kind: Operation, session: const u8[:], arg: const u8[:], workspace: const u8[:] = "") -> u8[>..] {
    if kind == .Worktree {
        if workspace.len == 0 || arg.len > 100 { return str(""); }
        var key: u8[>..] = [];
        uuid::format(uuid::v4(), key);
        var body = str("{\"sourceWorktreePath\":", value::quoted(workspace)[..],
            ",\"newSessionId\":\"pager-", key[..8], key[9..13], "\",\"copyMode\":\"dirty\"");
        if arg.len > 0 { format(body, ",\"label\":", value::quoted(arg)[..]); }
        body.push('}');
        return body;
    }
    var params = str("{\"sessionId\":", value::quoted(session)[..]);
    if topic(kind).len > 0 {
        if arg.len > 0 { return str(""); }
        format(params, ",\"schema\":\"", RESOURCE_SCHEMA, "\",\"topic\":\"", topic(kind), "\"");
    } else if kind == .Compact {
        if arg.len > 16384 { return str(""); }
        format(params, ",\"mode\":\"llm\",\"userContext\":", value::quoted(arg)[..]);
    } else if kind == .Snapshot { params.append(",\"mode\":\"deterministic_snapshot\""); }
    else if side(kind) {
        if arg.len == 0 || arg.len > 32768 { return str(""); }
        let text = value::quoted(arg);
        if text.len + 26 > 32768 { return str(""); }
        format(params, ",\"threadId\":\"", if kind == .Recap { "recap" } else { "default" }, "\",\"question\":", text[..]);
    } else if kind != .Delete && kind != .Reconcile { return str(""); }
    params.push('}');
    return params;
}

const RESOURCE_SCHEMA = "aster.acp.session-resources.v1";

fn topic(kind: Operation) -> const u8[:] {
    if kind == .Skills { return "skills"; }
    if kind == .Workflows { return "workflows"; }
    if kind == .Plugins { return "plugins"; }
    if kind == .Marketplace { return "marketplace"; }
    if kind == .Hooks { return "hooks"; }
    return "";
}

fn resource_result(kind: Operation, result: json::Node?, session: const u8[:]) -> bool {
    if !value::fields(result, " schema sessionId topic items truncated ") ||
       value::text(result, "schema") != RESOURCE_SCHEMA || value::text(result, "sessionId") != session ||
       value::text(result, "topic") != topic(kind) { return false; }
    let items = json::member(result, "items");
    let _, valid = json::as_bool(json::member(result, "truncated"));
    guard items else { return false; }
    if !valid || !value::is_array(items) { return false; }
    var count = 0;
    var size = 0;
    json::each(items) { item =>
        let name = value::text(item, "name");
        let detail = value::text(item, "detail");
        if !value::fields(item, " name detail ") || name.len == 0 || name.len > 256 ||
           detail.len == 0 || detail.len > 1024 { return false; }
        for s in [name, detail] {
            for c in s { if c < 32 || c == 127 { return false; } }
        }
        count++;
        size += name.len + detail.len;
        if count > 512 || size > 131072 { return false; }
    }
    return true;
}

struct WorkflowRow {
    handle: u8[..144] = "",
    summary: u8[..1024] = "",
    can_save: bool = false,
}

fn workflow_id(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 144 || !ascii::is_alnum(name[0]) { return false; }
    for c in name { if !ascii::is_alnum(c) && !contains("-._", c) { return false; } }
    return true;
}

fn read_runs(list: json::Node?, rows: WorkflowRow[>..]&) -> bool {
    guard list else { return false; }
    if !value::is_array(list) { return false; }
    var next: WorkflowRow[>..] = [];
    json::each(list) { entry =>
        let handle = value::text(entry, "handle");
        let summary = value::text(entry, "summary");
        let save, ok = json::as_bool(json::member(entry, "canSave"));
        if next.len >= 64 || !value::fields(entry, " handle summary canSave ") || !ok ||
           !workflow_id(handle) || summary.len == 0 || summary.len > 1024 { return false; }
        for c in summary { if c < 32 || c == 127 { return false; } }
        for prior in next { if prior.handle[..] == handle { return false; } }
        var item = WorkflowRow { can_save: save, .. };
        item.handle.append(handle);
        item.summary.append(summary);
        next.push(item);
    }
    rows = copy(next);
    return true;
}
