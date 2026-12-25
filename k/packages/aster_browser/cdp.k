namespace browser;
import std;
import json;
import time;
import sync;
import aster_json;

struct Page {
    target: u8[..256] = "",
    session: u8[..256] = "",
    sequence: i64 = 0,
    token: sync::CancelToken,
    until: i64,
}

fn call(sock: Socket&, page: Page&, method: const u8[:], params: const u8[:], out: u8[>..]&) -> bool {
    if time::monotonic_ns() >= page.until || sync::cancel_token_is_canceled(page.token) { return false; }
    page.sequence++;
    var data = str("{\"id\":", page.sequence, ",\"method\":", value::quoted(method)[..], ",\"params\":", params);
    if page.session.len > 0 { format(data, ",\"sessionId\":", value::quoted(page.session)[..]); }
    data.push('}');
    if !socket_send(sock, data, page.token, page.until) { return false; }
    for _ in 4096 {
        var packet: u8[>..] = [];
        if !socket_receive(sock, page.token, page.until, packet) { return false; }
        var nodes: json::Node[>..] = [];
        var buf: u8[>..] = [];
        let reply, error = json::parse(packet, nodes, buf);
        if error.len > 0 || !value::is_object(reply) { return false; }
        if value::number(reply, "id", -1) != page.sequence { continue; }
        let result = json::member(reply, "result");
        if value::text(reply, "sessionId") != page.session[..] || json::member(reply, "error") ||
            !value::is_object(result) || json::member(result, "exceptionDetails") || json::member(result, "errorText") { return false; }
        out.clear();
        if method == "Target.createTarget" || method == "Target.attachToTarget" {
            let key = if method == "Target.createTarget" { "targetId" } else { "sessionId" };
            let identity = value::text(result, key);
            if identity.len == 0 || identity.len > 256 { return false; }
            if method == "Target.createTarget" { page.target.append(identity); }
            else { page.session.append(identity); }
        } else if method == "Runtime.evaluate" {
            let observed = json::member(json::member(result, "result"), "value");
            if !observed { return false; }
            value::write(out, observed);
        } else if method == "Target.closeTarget" { return value::flag(result, "success"); }
        return true;
    }
    return false;
}

fn close_target(sock: Socket&, page: Page&) {
    if page.target.len == 0 { return; }
    // Do not reuse a cancelled token or depend on the page process to close
    // itself. Only a target created by this request can populate page.target.
    page.session.clear();
    page.token = sync::cancel_token_none();
    page.until = time::monotonic_ns() + 1500000000;
    let params = str("{\"targetId\":", value::quoted(page.target)[..], "}");
    var unused: u8[>..] = [];
    call(sock, page, "Target.closeTarget", params, unused);
    page.target.clear();
}

fn evaluate(sock: Socket&, page: Page&, expression: const u8[:], out: u8[>..]&) -> bool {
    let params = str("{\"returnByValue\":true,\"expression\":", value::quoted(expression)[..], "}");
    return call(sock, page, "Runtime.evaluate", params, out);
}
