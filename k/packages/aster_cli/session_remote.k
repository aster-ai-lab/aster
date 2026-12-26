// SessionRegistryClient search. Only host-side shell settings may select the
// registry and its credentials. Never reuse a model endpoint or model API key.
namespace registry;
import std;
import os;
import path;
import json;
import time;
import text.unicode;
import http.client;
import http.server;
import aster_json;
import aster_http;
import aster_sqlite;
import aster_core.config_paths;
import aster_core.store_files;

const TIMEOUT: i32 = 5000;
const MAX_BYTES = 4194304;
const OFFLINE = "warning: remote session search unavailable; searched local sessions only.\n";
const FAILED = "warning: remote session search failed: ";

fn search(db: u64, query: const u8[:], limit: i64, local: const u8[..128][:], out: u8[>..]&) -> i64 {
    var req = http::Request { timeout_ms: TIMEOUT, connect_timeout_ms: TIMEOUT, max_response_bytes: MAX_BYTES, .. };
    var deployment = false;
    if !prepare(req, query, limit, deployment) { write_stderr(OFFLINE); return 0; }
    var response = http::Response { .. };
    var error: u8[>..] = [];
    let start = time::monotonic_ns();
    if !agent_http::request(req, response, error) {
        if (time::monotonic_ns() - start) / 1000000 >= TIMEOUT - 1 {
            write_stderr("warning: remote session search timed out\n");
        } else { write_stderr(str(FAILED, "session search\n")); }
        return 0;
    }
    if response.status < 200 || response.status >= 300 {
        status_error(response.status, deployment);
        return 0;
    }
    var remote: u8[>..] = [];
    let shown = merge(db, response.body, limit, local, remote);
    if shown < 0 {
        write_stderr(str(FAILED, "parse search response\n"));
        return 0;
    }
    out.append(remote[..]);
    return shown;
}

fn prepare(req: http::Request&, query: const u8[:], limit: i64, deployment: bool&) -> bool {
    let home = store::product_home();
    // The K host cannot yet apply shell TOML policy layers or refresh a
    // signed-in session. Falling back to a different endpoint would disclose
    // the query to the wrong server. Keep local search available.
    var overlay: u8[>..] = [];
    if !path::is_abs(home) || env("GROK_CONFIG", overlay) || env("GROK_CONFIG_PATH", overlay) { return false; }
    for name in ["config.toml", "managed_config.toml", "requirements.toml", "managed_config_cache.json",
                 "managed_config.sig.json", "managed_identity.sig.json"] {
        if stat_kind(config::join_path(home, name), false) != 0 { return false; }
    }
    var host: u8[>..] = [];
    if !host_os(host) { return false; }
    // Match aster-config's system_config_dir(), including the legacy path.
    if host[..] != "windows" && (stat_kind("/etc/grok/managed_config.toml", false) != 0 ||
                                  stat_kind("/etc/grok/requirements.toml", false) != 0) { return false; }
    var base: u8[>..] = [];
    if !env("GROK_CLI_CHAT_PROXY_BASE_URL", base) || trim(base[..]).len == 0 {
        base.clear();
        base.append("https://api.aster/v1");
    }
    var target = http::ParsedUrl { .. };
    if contains(base[..], '?') || contains(base[..], '#') || !http::parse_url(base, target) { return false; }
    let loopback = target.host[..] == "127.0.0.1" || target.host[..] == "::1";
    if !target.is_https && !loopback { return false; }
    req.allow_private = loopback;
    var proxy = http::ParsedUrl { .. };
    req.use_env_proxy = http::resolve_proxy_url(target.is_https, target.host, proxy);
    // The selected transport supports HTTP CONNECT, not SOCKS or TLS to
    // the forward proxy. A malformed proxy must never imply a direct dial.
    if req.use_env_proxy {
        if proxy.is_https || host[..] == "windows" { return false; }
    } else if !http::host_matches_no_proxy(target.host) {
        var proxy_env: u8[>..] = [];
        let selected = if target.is_https { http::env_ci("HTTPS_PROXY", "https_proxy", proxy_env) }
            else { http::env_ci("HTTP_PROXY", "http_proxy", proxy_env) };
        if selected || http::env_ci("ALL_PROXY", "all_proxy", proxy_env) { return false; }
    }
    var key: u8[>..] = [];
    if env("GROK_DEPLOYMENT_KEY", key) && trim(key[..]).len != 0 {
        if key.len > 16384 { return false; }
        for c in key { if c <= 32 || c >= 127 { return false; } }
        format(req.headers, "Authorization: Bearer ", key[..], "\r\n");
        deployment = true;
    } else if stat_kind(config::join_path(home, "auth.json"), false) != 0 { return false; }
    if limit > 3074457345618258602 { return false; }
    var url = str(base[..], "/sessions/search?limit=", max(100, limit * 3), "&query=");
    let hex = "0123456789ABCDEF";
    for c in query {
        if ascii::is_alnum(c) || contains("*-._", c) { url.push(c); }
        else if c == ' ' { url.push('+'); }
        else { url.push('%'); url.push(hex[c >> 4]); url.push(hex[c & 15]); }
    }
    if url.len > req.url.cap { return false; }
    req.url.append(url[..]);
    return true;
}

fn status_error(status: i32, deployment: bool) {
    if status == 401 {
        let hint = if deployment { "Your GROK_DEPLOYMENT_KEY is invalid or expired. Please contact a team admin." }
            else { "Your auth token is invalid or expired. Run `aster login` to re-authenticate." };
        write_stderr(str(FAILED, "session search: ", hint, "\n"));
        return;
    }
    let reason = http_server::status_reason(status);
    write_stderr(str(FAILED, "session search failed: ", status, " ", if reason == "OK" { "<unknown status code>" } else { reason }, "\n"));
}

fn stamp(out: u8[>..]&, digits: const u8[:]) -> bool {
    let months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    var month = 0;
    var hour = 0;
    if digits.len != 8 || !time::parse_digits(digits, 0, 2, month) || !time::parse_digits(digits, 4, 2, hour) ||
       month < 1 || month > 12 || hour > 23 { return false; }
    let h = (hour + 11) % 12 + 1;
    format(out, months[month*3-3..month*3], " ", digits[2..4], if h < 10 { ",  " } else { ", " }, h, ":", digits[6..8],
        if hour < 12 { "am" } else { "pm" });
    return true;
}

fn local_time(db: u64, updated: const u8[:], out: u8[>..]&) {
    var seconds = 0;
    if !time::parse_rfc3339(updated, seconds) { return; }
    let stmt = sqlite::prepare(db, "SELECT strftime('%m%d%H%M',?1,'unixepoch','localtime')");
    if stmt == 0 { return; }
    defer sqlite::finalize(stmt);
    var digits: u8[>..] = [];
    if sqlite::bind_i64(stmt, 1, seconds) == 0 && sqlite::step(stmt) == sqlite::ROW && sqlite::text(stmt, 0, digits) {
        stamp(out, digits);
    }
}

fn valid_record(row: json::Node?) -> bool {
    for name in ["sessionId", "summary", "createdAt", "updatedAt", "cwd", "status", "gcsTracePrefix", "gcsBucket"] {
        let _, valid = json::as_string(json::member(row, name));
        if !valid { return false; }
    }
    for name in ["firstPrompt", "modelId", "repoRemoteUrl", "hostname", "lastActiveAt"] {
        let item = json::member(row, name);
        if item { match item.val { Null => {}, Str => {}, _ => { return false; }, } }
    }
    for name in ["lastTurnNumber", "restorableTurnNumber"] {
        let item = json::member(row, name);
        if name == "restorableTurnNumber" {
            if !item { continue; }
            match item.val { Null => { continue; }, _ => {}, }
        }
        let n, valid = json::as_i64(item);
        if !valid || n < -2147483648 || n > 2147483647 { return false; }
    }
    return true;
}

fn merge(db: u64, raw: const u8[:], limit: i64, local: const u8[..128][:], out: u8[>..]&) -> i64 {
    if !unicode::valid_utf8(raw) { return -1; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, strings);
    let rows = json::member(doc, "sessions");
    if err.len > 0 || !value::is_array(rows) { return -1; }
    guard rows else { return -1; }
    var count = 0;
    var current = rows.first;
    while current {
        let row .= current;
        current .= current.next;
        if !valid_record(row) { return -1; }
        if local.len + count >= limit { continue; }
        let id = value::text(row, "sessionId");
        var duplicate = false;
        for entry in local { if entry[..] == id { duplicate = true; break; } }
        if duplicate { continue; }
        let title = value::text(row, "summary");
        let prompt = value::text(row, "firstPrompt");
        var end = 0;
        for _ in 80 {
            if end == prompt.len { break; }
            var cp: u32 = 0;
            var width = 0;
            if !unicode::decode_rune(prompt, end, cp, width) { return -1; }
            end += width;
        }
        format(out, id, " (remote)  ");
        local_time(db, value::text(row, "updatedAt"), out);
        format(out, "\n  ", if trim(title).len == 0 { "(untitled)" } else { title }, "\n  ", prompt[..end], "\n");
        count++;
    }
    return count;
}
