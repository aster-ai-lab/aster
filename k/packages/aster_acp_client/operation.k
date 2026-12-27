namespace acpclient;
import std;
import json;
import aster_json;

enum Operation { None, Delete, Reconcile, Compact, Snapshot, Question, Recap, Page, Prefix }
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

fn operation_params(kind: Operation, session: const u8[:], arg: const u8[:]) -> u8[>..] {
    var params = str("{\"sessionId\":", value::quoted(session)[..]);
    if kind == .Compact {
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
