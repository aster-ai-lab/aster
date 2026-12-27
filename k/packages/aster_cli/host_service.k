// Host operations must never inherit a model endpoint or model credentials.
// Refuse unknown policy layers instead of silently changing the destination.
namespace host_service;
import std;
import os;
import path;
import http.client;
import aster_http;
import aster_core.config_paths;
import aster_core.store_files;

fn prepare(req: http::Request&, base: u8[>..]&, deployment: bool&) -> bool {
    let home = store::product_home();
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
    return true;
}

fn exchange(method: const u8[:], endpoint: const u8[:], body: const u8[:], data: u8[>..]&) -> i32 {
    var req = http::Request { timeout_ms: 5000, connect_timeout_ms: 5000, max_response_bytes: 1048576, .. };
    var base: u8[>..] = [];
    var authenticated = false;
    if !prepare(req, base, authenticated) || !authenticated || base.len + endpoint.len > req.url.cap { return 0; }
    while base.len > 0 && base[base.len - 1] == '/' { base.pop(); }
    req.method.clear();
    req.method.append(method);
    req.url.append(base[..]);
    req.url.append(endpoint);
    if body.len > 0 {
        req.headers.append("Content-Type: application/json\r\n");
        req.body.append(body);
    }
    var response = http::Response { .. };
    var error: u8[>..] = [];
    if !agent_http::request(req, response, error) { return -1; }
    if response.status >= 200 && response.status < 300 { data.append(response.body[..]); }
    return response.status;
}
