namespace model;
import std;
import aster_http;
import os;
import json;
import http.client;
import sync;
import time;
import .turn;
import .policy;

fn header_timeout() -> i32 {
    var setting: u8[>..] = [];
    if env("ASTER_LLM_STREAM_HEADERS_TIMEOUT_MS", setting) {
        let n, ok = parse_int(setting);
        if ok && 0 < n && n <= 900000 { return n as i32; }
    }
    return 120000;
}

fn retry_after(headers: const u8[:]) -> i64 {
    for line in split(headers, '\n') {
        let key, val, found = split_once(line, ':');
        if found && http::eq_ci(key, "Retry-After") {
            let delay, ok = parse_flt(trim(val));
            if ok && delay >= 0.0 && delay <= 300.0 { return (delay * 1000.0) as! i64; }
        }
    }
    return -1;
}

fn backoff(attempt: i64, requested: i64, cancel: sync::CancelToken, remaining: i64 = 300000) -> bool {
    var ms = requested;
    if ms < 0 {
        ms = 1000;
        for i in 5 { if i + 1 < attempt { ms = min(30000, 2 * ms); } }
        ms = 3 * ms / 4 + (random_seed() % ((ms / 2 + 1) as u64)) as i64;
    }
    let deadline = clock_ns() + min(ms, min(remaining, 300000)) * 1000000;
    while clock_ns() < deadline {
        if sync::cancel_token_is_canceled(cancel) { return false; }
        sleep_ms(min(25, max(1, (deadline - clock_ns()) / 1000000)));
    }
    return !sync::cancel_token_is_canceled(cancel);
}

// K stream_start discards Retry-After. Use the same checked socket/TLS exchange
// and keep the header block until the retry decision. Never follow redirects.
fn open_once(req: const http::Request&, token: sync::CancelToken, stream: agent_http::Stream&, raw: u8[>..]&) -> i64 {
    return agent_http::open_request(req, token, stream, raw);
}

fn idle_timeout() -> i32 {
    var setting: u8[>..] = [];
    if env("ASTER_LLM_STREAM_IDLE_TIMEOUT_MS", setting) {
        let n, ok = parse_int(setting);
        if ok && 0 < n && n <= 3600000 { return n as i32; }
    }
    return 120000;
}

fn kimi_requires_automatic_tools(model_id: const u8[:], base_url: const u8[:]) -> bool {
    if model_id == "k3.1-pro" || model_id == "kimi-k3.1-pro" || model_id == "k3.1-pro-highspeed" ||
        model_id == "kimi-k3.1-pro-highspeed" || model_id == "moonshotai/kimi-k3.1-pro" ||
        model_id == "kimi-for-coding" || model_id == "kimi-for-coding-highspeed" { return true; }
    return base_url == "https://api.kimi.com/coding" || base_url == "https://api.kimi.ai/coding" ||
        base_url == "https://api.kimi.com/coding/" || base_url == "https://api.kimi.ai/coding/";
}

// Parse a bounded, known error shape. Never reflect provider error bodies or
// include them in history, since they can echo private request material.
fn inspect_error_body(stream: agent_http::Stream&, status: i64, exceeded: bool&, billing_limit: bool&) {
    var buf: u8[16384] = [0; 16384];
    if stream.content_length > buf.len { return; }
    var used = 0;
    let end = clock_ns() + 2000000000;
    while used < buf.len {
        let left = (end - clock_ns()) / 1000000;
        if left <= 0 { return; }
        let n = agent_http::stream_read(stream, buf[used..], left as i32);
        if n < 0 { return; }
        if n == 0 { break; }
        used += n;
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let body, err = json::parse(buf[..used], doc, decoded);
    if err.len != 0 { return; }
    let error = json::member(body, "error");
    let code = value::text(error, "code");
    let kind = value::text(error, "type");
    if (status == 400 || status == 413) && (code == "context_length_exceeded" || kind == "context_length_exceeded") {
        exceeded = true;
    }
    if status == 429 && (code == "insufficient_quota" || code == "billing_hard_limit_reached" ||
        code == "exceeded_current_quota_error" || code == "quota_exceeded" ||
        kind == "insufficient_quota" || kind == "billing_hard_limit_reached" ||
        kind == "exceeded_current_quota_error" || kind == "quota_exceeded") {
        billing_limit = true;
    }
}

fn open_stream(req: const http::Request&, token: sync::CancelToken, owner: i64, stream: agent_http::Stream&, detail: u8[>..]&, exceeded: bool&, rejected: bool&, model_id: const u8[:] = "", base_url: const u8[:] = "") -> i64 {
    exceeded = false;
    rejected = false;
    for i in 11 {
        if sync::cancel_token_is_canceled(token) { return -1; }
        var raw: u8[>..] = [];
        let status = open_once(req, token, stream, raw);
        if status == 200 { return status; }
        // Reading an error payload for classification is not delivery of model output.
        let started = stream.body_read > 0;
        var billing_limit = false;
        if status == 400 || status == 413 || status == 429 {
            inspect_error_body(stream, status, exceeded, billing_limit);
        }
        if status > 0 { agent_http::stream_close(stream); }
        let terminal_rejection = billing_limit || (status >= 400 && status < 500 && status != 429 && status != 408);
        // A failed dial can recover during a relay restart. Bound delays for an offline host.
        let dial = status == agent_http::DIAL_FAILED;
        let retries = if dial { 2 } else { 10 };
        if terminal_rejection || !policy::retry(if dial { 0 } else { status }, i + 1, retries, sync::cancel_token_is_canceled(token), started) {
            rejected = terminal_rejection;
            if status <= 0 { detail.append("Connection failed. Check the provider address and network settings."); }
            else if (status == 400 || status == 403) && kimi_requires_automatic_tools(model_id, base_url) {
                if status == 403 { detail.append("Kimi denied access. Check account and endpoint permissions."); }
                else { detail.append("Kimi rejected the request. Check model and reasoning settings."); }
            }
            else if billing_limit { detail.append("Model provider billing quota exceeded (HTTP 429)."); }
            else { format(detail, "Model provider returned HTTP ", status, "."); }
            return status;
        }
        if owner >= 0 {
            let reason = if status == 0 { str("No response headers") } else { str("HTTP ", status) };
            let update = str("{\"sessionUpdate\":\"retry_state\",\"type\":\"retrying\",\"attempt\":", i + 1, ",\"maxRetries\":", retries, ",\"reason\":", value::quoted(reason)[..], "}");
            agent::post(agent::Event { kind: agent::NOTICE, owner: owner, data: update[..], .. });
        }
        agent_http::reset_stream(stream);
        if !backoff(i + 1, retry_after(raw), token) { return -1; }
    }
    return -1;
}
