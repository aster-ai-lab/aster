// Host operations must never inherit a model endpoint or model credentials.
// Refuse unknown policy layers instead of silently changing the destination.
namespace host_transport;
import std;
import os;
import path;
import toml;
import .plugin_config;
import http.client;
import aster_http;
import aster_core.config_paths;
import aster_core.store_files;

const DEFAULT_BASE = "https://api.aster/v1";

// Display, plugin and telemetry preferences do not override the account service. Unknown
// configuration layers still require a full endpoint policy resolution.
fn local_preferences(file: const u8[:]) -> bool {
    var doc = toml::Doc { .. };
    var raw: u8[>..] = [];
    if !store::read_bounded(file, 1048576, raw) || pluginprefs::parse(raw, doc) < 0 || doc.entries.len == 0 { return false; }
    for item in doc.entries {
        let key = doc.key_buf[item.key_start..item.key_start + item.key_len];
        if key == "plugins.enabled" || key == "plugins.disabled" {
            let count = toml::array_len(doc, key);
            if count < 0 { return false; }
            for i in count {
                var label: u8[>..] = [];
                if !toml::array_get_str(doc, key, i, label) { return false; }
            }
            continue;
        }
        if starts_with(key, "marketplace.sources.") {
            if !ends_with(key, ".name") && !ends_with(key, ".path") &&
               !ends_with(key, ".git") && !ends_with(key, ".branch") { return false; }
            var text: u8[>..] = [];
            if !toml::get_str(doc, key, text) { return false; }
            continue;
        }
        if (key != "features.telemetry" && key != "telemetry.trace_upload") || item.kind != toml::VAL_BOOL { return false; }
    }
    return true;
}

fn endpoint(base: u8[>..]&) -> bool {
    let home = store::product_home();
    var overlay: u8[>..] = [];
    if !path::is_abs(home) || env("GROK_CONFIG", overlay) || env("GROK_CONFIG_PATH", overlay) { return false; }
    for name in ["config.toml", "managed_config.toml", "requirements.toml", "managed_config_cache.json",
                 "managed_config.sig.json", "managed_identity.sig.json"] {
        let file = config::join_path(home, name);
        if stat_kind(file, false) != 0 && (name != "config.toml" || !local_preferences(file)) { return false; }
    }
    var host: u8[>..] = [];
    if !host_os(host) { return false; }
    // Match aster-config's system_config_dir(), including the legacy path.
    if host[..] != "windows" && (stat_kind("/etc/grok/managed_config.toml", false) != 0 ||
                                  stat_kind("/etc/grok/requirements.toml", false) != 0) { return false; }
    if !env("GROK_CLI_CHAT_PROXY_BASE_URL", base) || trim(base[..]).len == 0 {
        base.clear();
        base.append(DEFAULT_BASE);
    }
    while base.len > 0 && base[base.len - 1] == '/' { base.pop(); }
    return valid_url(base);
}

fn plain(text: const u8[:], limit: i64) -> bool {
    if text.len == 0 || text.len > limit { return false; }
    for c in text { if c <= 32 || c >= 127 { return false; } }
    return true;
}

fn valid_url(base: const u8[:]) -> bool {
    var target = http::ParsedUrl { .. };
    if !plain(base, 2048) || contains(base, '?') || contains(base, '#') || contains(base, '@') ||
       contains(base, '\\') || !http::parse_url(base, target) { return false; }
    return target.is_https || target.host[..] == "127.0.0.1" || target.host[..] == "::1";
}

fn route(req: http::Request&, base: const u8[:]) -> bool {
    var host: u8[>..] = [];
    if !host_os(host) { return false; }
    var target = http::ParsedUrl { .. };
    if !http::parse_url(base, target) { return false; }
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
    return true;
}

fn authorize(req: http::Request&, token: const u8[:]) {
    format(req.headers, "Authorization: Bearer ", token, "\r\nX-Aster-Token-Auth: aster-cli\r\n");
}

// The identity provider and the account API have independent addresses.
// Only the account API receives the access token in a request header.
fn identity(url: const u8[:], form: const u8[:], key: const u8[:], body: u8[>..]&) -> i32 {
    var req = http::Request { timeout_ms: 5000, connect_timeout_ms: 5000, max_response_bytes: 262144, .. };
    if !valid_url(url) || !route(req, url) { return 0; }
    req.url.append(url);
    if form.len != 0 {
        req.method = "POST";
        req.headers.append("Content-Type: application/x-www-form-urlencoded\r\n");
        req.body.append(form);
    } else if key.len != 0 { authorize(req, key); }
    var response = http::Response { .. };
    var error: u8[>..] = [];
    if !agent_http::request(req, response, error) { return -1; }
    body.append(response.body[..]);
    return response.status;
}
