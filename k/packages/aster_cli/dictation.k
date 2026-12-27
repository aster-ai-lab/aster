// Voice owns its connection independently of the model and the ACP session.
// No input device is opened until the server accepts this transcription.
namespace voice;
import std;
import os;
import time;
import sync;
import url;
import base64;
import net.ws;
import http.client;
import json;
import text.unicode;
import aster_json;
import aster_http;
import aster_browser.socket;
import .host_service;
import .capture;

enum Phase { Idle, Start, Connect, Listen, Stop, Finalize, Insert, Discard, Notice }

struct State {
    phase: Phase = .Idle,
    source: mic::Capture = mic::Capture { .. },
    open: bool = false,
    fragmented: bool = false,
    started: i64 = 0,
    until: i64 = 0,
    trailing: bool = false,
    low: u8 = 0,
    notice: u8[..256] = "",
    interim: u8[..8192] = "",
    transcript: u8[..32768] = "",
}

const SILENCE = "No speech was detected. Voice stopped. Check the input device and microphone permissions.";
const NO_DEVICE = "Audio input unavailable. Check the microphone and permissions.";
const SERVICE = "Speech recognition unavailable. Try again.";
const MAX_FRAME = 262144;

fn now() -> i64 { return time::monotonic_ns(); }

fn enabled() -> bool {
    var mode: u8[>..] = [];
    if !env("GROK_VOICE_MODE", mode) { return true; }
    to_lower(mode[..]);
    return mode[..] == "true" || mode[..] == "1" || mode[..] == "on";
}

fn stop(state: State&, sock: agent_http::Flow&) {
    mic::close(state.source);
    if state.open {
        browser::socket_close(sock);
        state.open = false;
        sock.status = 0;
        sock.eof = false;
        sock.raw_buf.clear();
        sock.raw_pos = 0;
    }
}

fn fail(state: State&, sock: agent_http::Flow&, message: const u8[:]) {
    stop(state, sock);
    state.phase = .Notice;
    state.notice.clear();
    state.notice.append(message);
    state.interim.clear();
    state.transcript.clear();
}

fn begin(state: State&, sock: agent_http::Flow&) -> const u8[:] {
    if !enabled() { return "Voice mode is disabled."; }
    var auth = http::Request { .. };
    defer secure_zero(auth.headers[..]);
    var base: u8[>..] = [];
    var deployment = false;
    if !host_service::prepare(auth, base, deployment) || auth.headers.len == 0 { return "Sign in to use dictation."; }
    if auth.use_env_proxy { return "Voice is unavailable through the configured proxy."; }
    var target = http::ParsedUrl { .. };
    var endpoint = str(base[..], if ends_with(base, "/v1") { "/stt?" } else { "/v1/stt?" });
    url::query_append(endpoint, "sample_rate", "16000");
    url::query_append(endpoint, "encoding", "pcm");
    url::query_append(endpoint, "interim_results", "true");
    url::query_append(endpoint, "language", "en");
    url::query_append(endpoint, "endpointing", "400");
    if endpoint.len > 2048 || !http::parse_url(endpoint, target) { return SERVICE; }
    let token = sync::cancel_token_none();
    let deadline = now() + 5000000000;
    state.open = true;
    if !agent_http::flow_open(sock, target, token, deadline, auth.allow_private, auth.allow_private, 5000) { return SERVICE; }
    var nonce: u8[16] = [0; 16];
    if !random_bytes(nonce[..]) { return SERVICE; }
    var key: u8[>..] = [];
    base64::encode(key, nonce[..]);
    var request = str("GET ", target.path[..], " HTTP/1.1\r\nHost: ", target.host_header[..],
        "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ",
        key[..], "\r\n", auth.headers[..], "\r\n");
    defer secure_zero(request[..]);
    if !agent_http::flow_send(sock, request, token, deadline) { return SERVICE; }
    while sock.raw_buf.len <= 65536 && browser::socket_read(sock, token, deadline) {
        let end = http::find_header_end(sock.raw_buf);
        if end < 0 { continue; }
        if end > 65536 || !browser::upgraded(sock.raw_buf[..end], key) { return SERVICE; }
        sock.raw_pos = end;
        sock.status = 101;
        state.phase = .Connect;
        state.until = now() + 5000000000;
        return "";
    }
    return SERVICE;
}

fn accept_text(text: const u8[:]) -> bool {
    var pos = 0;
    var cp: u32 = 0;
    var size = 0;
    while pos < text.len {
        if !unicode::decode_rune(text, pos, cp, size) || (cp < 32 && cp != 9 && cp != 10) ||
           (cp >= 127 && cp <= 159) { return false; }
        pos += size;
    }
    return true;
}

fn event(state: State&, data: const u8[:]) -> const u8[:] {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let result, err = json::parse(data, nodes, decoded);
    let kind = value::text(result, "type");
    if err.len > 0 || kind == "error" || kind.len == 0 { return SERVICE; }
    if kind == "transcript.created" {
        if state.phase != .Connect { return SERVICE; }
        if !mic::open(state.source) { return NO_DEVICE; }
        state.phase = .Listen;
        state.started = now();
        state.until = state.started + 10000000000;
        return "";
    }
    if kind != "transcript.partial" && kind != "transcript.done" { return ""; }
    if state.phase != .Listen && state.phase != .Finalize { return SERVICE; }
    let text = value::text(result, "text");
    if !accept_text(text) { return SERVICE; }
    if kind == "transcript.done" {
        if text.len > state.transcript.cap { return SERVICE; }
        if trim(text).len > 0 {
            state.transcript.clear();
            state.transcript.append(text);
        } else if state.interim.len > 0 {
            if state.transcript.len + state.interim.len > state.transcript.cap { return SERVICE; }
            state.transcript.append(state.interim[..]);
        }
        if trim(state.transcript).len == 0 { return SILENCE; }
        state.phase = .Insert;
        return "";
    }
    if state.phase == .Listen && trim(text).len > 0 { state.until = state.started + 300000000000; }
    state.interim.clear();
    if value::flag(result, "is_final") {
        if state.transcript.len + text.len > state.transcript.cap { return SERVICE; }
        state.transcript.append(text);
    } else {
        if text.len > state.interim.cap { return SERVICE; }
        state.interim.append(text);
    }
    return "";
}

// Retain an incomplete message across input polls. WebSocket control frames
// may arrive between fragments of a single UTF-8 transcript.
fn receive(state: State&, sock: agent_http::Flow&, message: u8[>..]&) -> i32 {
    var frame = ws::Frame { .. };
    let token = sync::cancel_token_none();
    for _ in 8 {
        let status = ws::decode_frame(sock.raw_buf[sock.raw_pos..], MAX_FRAME, frame);
        if status < 0 { return -1; }
        if status == 0 {
            if sock.raw_pos > 0 {
                let tail = str(sock.raw_buf[sock.raw_pos..]);
                sock.raw_buf.clear();
                sock.raw_buf.append(tail[..]);
                sock.raw_pos = 0;
            }
            if sock.raw_buf.len > MAX_FRAME + 14 { return -1; }
            let size = agent_http::flow_receive(sock, token, 2);
            if size == -3 { return 0; }
            if size <= 0 { return -1; }
            continue;
        }
        if frame.masked { return -1; }
        sock.raw_pos += frame.consumed;
        if frame.opcode == ws::OP_PING {
            if !browser::socket_send(sock, frame.payload, token, now() + 500000000, ws::OP_PONG) { return -1; }
            continue;
        }
        if frame.opcode == ws::OP_PONG { continue; }
        if frame.opcode != (if state.fragmented { ws::OP_CONT } else { ws::OP_TEXT }) ||
           message.len + frame.payload.len > MAX_FRAME { return -1; }
        message.append(frame.payload[..]);
        state.fragmented = !frame.fin;
        if frame.fin { return 1; }
    }
    return 0;
}

fn audio(state: State&, sock: agent_http::Flow&) -> const u8[:] {
    var pcm: u8[>..] = [];
    if state.trailing { pcm.push(state.low); }
    if !mic::read(state.source, pcm) { return NO_DEVICE; }
    state.trailing = pcm.len % 2 != 0;
    if state.trailing { state.low = pcm[pcm.len - 1]; pcm.pop(); }
    if pcm.len > 0 && !browser::socket_send(sock, pcm, sync::cancel_token_none(), now() + 500000000, ws::OP_BINARY) {
        return SERVICE;
    }
    return "";
}

fn advance(state: State&, sock: agent_http::Flow&, fragment: u8[>..]&) -> bool {
    if state.phase == .Idle || state.phase == .Notice { return false; }
    if state.phase == .Start {
        fragment.clear();
        let problem = begin(state, sock);
        if problem.len > 0 { fail(state, sock, problem); }
        return true;
    }
    if state.phase == .Discard {
        stop(state, sock);
        state = State { .. };
        return true;
    }
    if state.phase == .Stop {
        mic::close(state.source);
        if !browser::socket_send(sock, """{"type":"audio.done"}""", sync::cancel_token_none(), now() + 500000000) {
            fail(state, sock, SERVICE);
        } else {
            state.phase = .Finalize;
            state.until = now() + 5000000000;
        }
        return true;
    }
    if now() >= state.until {
        if state.phase == .Listen && state.until > state.started + 10000000000 { state.phase = .Stop; }
        else { fail(state, sock, if state.phase == .Listen { SILENCE } else { SERVICE }); }
        return true;
    }
    if state.phase == .Listen {
        let problem = audio(state, sock);
        if problem.len > 0 { fail(state, sock, problem); return true; }
    }
    let n = receive(state, sock, fragment);
    if n == 0 { return false; }
    if n < 0 { fail(state, sock, SERVICE); return true; }
    let problem = event(state, fragment);
    fragment.clear();
    if problem.len > 0 { fail(state, sock, problem); }
    else if state.phase == .Insert { stop(state, sock); }
    return true;
}
