// Windows API checks. All peer traffic is confined to the disposable
// fixture. The search proxy accepts or refuses a CONNECT then closes it.
import std;
import os;
import sync;
import time;
import http.client;
import aster_http;
import aster_browser;
import aster_os;
import aster_web.resolve;

thread_fn interrupt(token: sync::CancelToken) {
    sleep_ms(200);
    sync::cancel_token_cancel(token);
}

fn command(stop: bool) {
    let raw = if stop {
        str(winargv::SHELL, "echo started& cmd.exe /d /c \"ping.exe -n 3 127.0.0.1 >nul && echo orphan>orphan\"\0\0")
    } else { str(winargv::SHELL, "set /p payload=& set payload& echo notice 1>&2& exit /b 17\0\0") };
    var root: u8[>..] = [];
    var directory: u8[>..] = [];
    assert(env("SYSTEMROOT", root) && root.len > 0 && cwd(directory));
    let environment = str("SYSTEMROOT=", root[..], "\0PATH=", root[..], "\\system32\0TEMP=", directory[..], "\0TMP=", directory[..], "\0\0");
    let input = "payload-value\r\n";
    var child = owned_child::Handle { .. };
    assert(owned_child::start(child, raw, directory, environment, input));
    defer owned_child::close(child);
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    let begin = clock_ns();
    var forced = false;
    loop {
        let mask = owned_child::poll(child, input, 20);
        let a = owned_child::read_stream(child, false, out, 8192);
        let b = owned_child::read_stream(child, true, err, 8192);
        assert(mask >= 0 && a >= 0 && b >= 0 && out.len + err.len <= 8192);
        let ms = (clock_ns() - begin) / 1000000;
        if stop && ms >= 750 {
            assert(mask & 4 == 0 && owned_child::stop(child));
            forced = true;
            break;
        }
        if mask & 4 != 0 && a == 0 && b == 0 { break; }
        assert(ms < 5000);
    }
    let code = owned_child::wait(child);
    let active = owned_child::active(child.endpoint.group);
    assert(active == 0 && stop == forced);
    if stop {
        assert(code == 137 && trim(out[..]) == "started");
        sleep_ms(2300);
        assert(!file_exists("orphan"));
    } else {
        assert(code == 17 && trim(out[..]) == "payload=payload-value" && trim(err[..]) == "notice");
    }
    print("{\"exit\":", code, ",\"active\":", active, ",\"forced\":", forced, "}");
}

fn transport(mode: const u8[:], port: i64, token: sync::CancelToken) {
    var ips: u8[>..] = [];
    assert(agent_http::resolve("127.0.0.1", ips) && trim(ips[..]) == "127.0.0.1");
    var req = http::Request { method: "POST", timeout_ms: 4000, allow_private: true, .. };
    format(req.url, "http://127.0.0.1:", port, "/", mode);
    req.headers.append("Content-Type: application/json\r\nAuthorization: Bearer synthetic\r\n");
    req.body.append("{\"hello\":\"world\"}");
    if mode == "private-denied" { req.allow_private = false; }
    var stream = agent_http::Stream { .. };
    var raw: u8[>..] = [];
    let start = clock_ns();
    let cancel = starts_with(mode, "cancel");
    let owner = if cancel { thread_spawn(interrupt, token) } else { -1 };
    let status = agent_http::open_request(req, token, stream, raw);
    var body: u8[>..] = [];
    var read: i64 = 0;
    if status > 0 {
        var b: u8[8192] = [0; 8192];
        loop {
            read = agent_http::stream_read(stream, b[..], 5000);
            if read <= 0 { break; }
            body.append(b[..read]);
            assert(body.len <= 8192);
        }
    }
    agent_http::stream_close(stream);
    let ms = (clock_ns() - start) / 1000000;
    if owner >= 0 { thread_wait(owner); }
    assert(sync::cancel_token_is_canceled(token) == cancel);
    if cancel { assert(ms >= 100 && ms < 1500 && body.len == 0); }
    if mode == "normal" || mode == "chunked" { assert(status == 200 && read == 0 && body[..] == "ACPT-123"); }
    else if mode == "redirect" { assert(status == 307 && body.len == 0); }
    else if mode == "cancel-body" { assert(status == 200 && read < 0); }
    else if mode == "truncated" { assert(status == 200 && read < 0); }
    else { assert(status < 0); }
    print("{\"status\":", status, ",\"body_bytes\":", body.len, ",\"elapsed_ms\":", ms, ",\"cancelled\":", cancel, "}");
}

fn search(mode: const u8[:], port: i64, token: sync::CancelToken) {
    var req = http::Request { timeout_ms: 4000, .. };
    if mode == "outside-catalog" { req.url.append("https://example.org/"); }
    else { req.url.append("https://en.wikipedia.org/w/api.php"); }
    let proxy = str(if mode == "http-connect" { "http://" } else { "socks5://" }, "127.0.0.1:", port);
    var stream = agent_http::Stream { .. };
    let start = clock_ns();
    assert(!web::start(req, token, stream, proxy));
    agent_http::stream_close(stream);
    assert(stream.worker == -1 && !sync::cancel_token_valid(stream.stop));
    print("{\"rejected\":true,\"worker\":", stream.worker, ",\"elapsed_ms\":", (clock_ns() - start) / 1000000, "}");
}

fn upgrade(port: i64, token: sync::CancelToken) {
    let raw = str("ws://127.0.0.1:", port, "/devtools/browser/probe");
    let until = time::monotonic_ns() + 4000000000;
    var url = http::ParsedUrl { .. };
    assert(browser::debugger_url(raw, url));
    var sock = browser::Socket { .. };
    defer browser::socket_close(sock);
    assert(browser::socket_open(sock, url, token, until));
    assert(browser::socket_send(sock, "probe", token, until));
    var response: u8[>..] = [];
    assert(browser::socket_receive(sock, token, until, response) && response[..] == "response");
    print("{\"status\":101,\"body_bytes\":", response.len, "}");
}

fn upload(mode: const u8[:], port: i64, token: sync::CancelToken) {
    let tls = mode == "duplex-tls";
    var req = http::Request { method: "POST", timeout_ms: 4000, allow_private: true, .. };
    format(req.url, if tls { "https" } else { "http" }, "://127.0.0.1:", port, "/", mode);
    req.body.append("first");
    var stream = agent_http::Flow { .. };
    var headers: u8[>..] = [];
    let start = time::monotonic_ns();
    let until = start + 4000000000;
    let status = agent_http::direct_post(req, token, stream, true, headers, until);
    if tls {
        assert(status < 0 && stream.sock <= 0 && stream.secure.storage == 0 && headers.len == 0);
        print("{\"rejected\":true}");
        return;
    }
    assert(status == 200 && stream.chunked);
    defer agent_http::flow_close(stream);
    var buf: u8[32] = [0; 32];
    var answer: u8[>..] = [];
    let cancel = mode == "duplex-cancel";
    let owner = if cancel { thread_spawn(interrupt, token) } else { -1 };
    var sent = false;
    loop {
        let n = agent_http::duplex_read(stream, buf[..], 3800);
        if n <= 0 {
            if cancel { assert(n < 0 && sync::cancel_token_is_canceled(token)); }
            else if mode == "duplex-truncated" { assert(n < 0); }
            else { assert(n == 0 && sent && answer[..] == "ask:ok"); }
            break;
        }
        assert(n <= buf.len && answer.len < 20);
        answer.append(buf[..n]);
        if !sent && answer[..] == "ask:" {
            assert(agent_http::duplex_send(stream, "second", until));
            sent = true;
        }
    }
    let ms = (time::monotonic_ns() - start) / 1000000;
    if cancel { thread_wait(owner); assert(ms < 1500 && answer.len == 0); }
    print("{\"status\":", status, ",\"body_bytes\":", answer.len, ",\"elapsed_ms\":", ms, "}");
}

fn main() {
    var mode: u8[>..] = [];
    var service: u8[>..] = [];
    arg(1, mode);
    arg(2, service);
    let port, ok = parse_int(service);
    assert(ok && port > 0 && port <= 65535);
    if mode[..] == "command" || mode[..] == "stop" { command(mode[..] == "stop"); return; }
    let token = sync::cancel_token_new();
    defer sync::cancel_token_release(token);
    if starts_with(mode, "duplex-") { upload(mode, port, token); }
    else if mode[..] == "websocket" { upgrade(port, token); }
    else if starts_with(mode, "socks-") || mode[..] == "outside-catalog" || mode[..] == "http-connect" { search(mode, port, token); }
    else { transport(mode, port, token); }
}
