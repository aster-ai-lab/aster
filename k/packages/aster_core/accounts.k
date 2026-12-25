// Opt-in, local account catalog projection. Never trust a model cache to
// choose endpoint URLs, headers, or new account sources.
namespace accounts;
import std;
import os;
import path;
import sync;
import base64;
import json;
import time;
import .config;
import .store;
import .process;
import .value;
import .account_cursor;
import aster_browser;

fn env_flag(key: const u8[:]) -> bool {
    var v: u8[>..] = [];
    if !env(key, v) { return false; }
    to_lower(v[..]);
    let flag = trim(v[..]);
    return flag == "1" || flag == "yes" || flag == "true" || flag == "on";
}

fn home_dir(first: const u8[:], second: const u8[:], fallback: const u8[:]) -> u8[>..] {
    var dir: u8[>..] = [];
    if env(first, dir) && dir.len > 0 { return dir; }
    if second.len > 0 && env(second, dir) && dir.len > 0 { return dir; }
    return config::join_path(config::home(), fallback);
}

fn provider(cat: config::Catalog&, name: const u8[:], url: const u8[:], key: const u8[:], protocol: const u8[:]) -> i64 {
    if cat.providers.len >= 512 || key.len == 0 || key.len > 8192 || !config::clean(key) { return -1; }
    for p in cat.providers { if p.id[..] == name { return -1; } }
    var p = config::Provider { imported: true, .. };
    p.id.append(name);
    p.url.append(url);
    p.key.append(key);
    p.protocol.append(protocol);
    cat.providers.push(p);
    return cat.providers.len - 1;
}

fn add(cat: config::Catalog&, p: i64, id: const u8[:], label: const u8[:], headers: const u8[:], context: i64) {
    if p < 0 || cat.models.len >= 4096 || id.len == 0 || id.len > 1024 || contains(id, ' ') ||
        !config::clean(id) || headers.len > 4096 { return; }
    for item in cat.models { if item.provider == p && item.id[..] == id { return; } }
    var m = config::Model { provider: p, context: max(0, min(context, 4294967295)), .. };
    m.id.append(id);
    if label.len > 0 && label.len <= 512 && config::clean(label) { m.name.append(label); }
    m.headers.append(headers);
    cat.models.push(m);
}

fn supported(item: json::Node?) -> bool {
    let api, specified = json::as_bool(json::member(item, "supported_in_api"));
    return !value::flag(item, "hidden") && value::text(item, "visibility") != "hide" && (!specified || api);
}

// Local expiry is a hint only. The provider still authenticates every request.
fn current(token: const u8[:]) -> bool {
    let _, rest, split1 = split_once(token, '.');
    let body, tail, split2 = split_once(rest, '.');
    if !split1 || !split2 || body.len == 0 || tail.len == 0 || contains(tail, '.') { return false; }
    var bytes: u8[>..] = [];
    if !base64::decode_url(bytes, body) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let data, err = json::parse(bytes, nodes, decoded);
    return err.len == 0 && value::number(data, "exp") > time::now_unix();
}

fn codex(cat: config::Catalog&) {
    let dir = home_dir("ASTERX_HOME", "CODEX_HOME", ".codex");
    if !path::is_abs(dir) { return; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "auth.json"), 262144, raw) { return; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let login, error = json::parse(raw, nodes, buf);
    if error.len > 0 { return; }
    let tokens = json::member(login, "tokens");
    let access = value::text(tokens, "access_token");
    let id = value::text(tokens, "account_id");
    if id.len == 0 || id.len > 1024 || !config::clean(id) || !current(access) { return; }
    var bytes: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "models_cache.json"), 1048576, bytes) { return; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let cache, err = json::parse(bytes, doc, decoded);
    if err.len > 0 { return; }
    let entries = json::member(cache, "models");
    guard entries else { return; }
    if !value::is_array(entries) { return; }
    let p = provider(cat, "codex", "https://chatgpt.com/backend-api/codex", access, "codex");
    if p < 0 { return; }
    let headers = str("chatgpt-account-id: ", id, "\r\n");
    json::each(entries) { item =>
        if supported(item) {
            add(cat, p, trim(value::text(item, "slug")), trim(value::text(item, "display_name")), headers, value::number(item, "context_window"));
        }
    }
}

fn grok(cat: config::Catalog&) {
    let dir = home_dir("ASTER_GROK_HOME", "GROK_HOME", ".grok");
    if !path::is_abs(dir) { return; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "auth.json"), 262144, raw) { return; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let login, error = json::parse(raw, nodes, buf);
    if error.len > 0 { return; }
    let entry = json::member(login, "default");
    let key = trim(value::text(entry, "key"));
    let expiry = value::text(entry, "expires_at");
    var seconds = 0;
    if expiry.len > 0 && (!time::parse_rfc3339(expiry, seconds) || seconds <= time::now_unix()) { return; }
    let p = provider(cat, "grok", "https://cli-chat-proxy.grok.com/v1", key, "openai");
    if p < 0 { return; }
    let start = cat.models.len;
    var bytes: u8[>..] = [];
    store::read_bounded(config::join_path(dir, "models_cache.json"), 4194304, bytes);
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let cache, err = json::parse(bytes, doc, decoded);
    let version = value::text(cache, "grok_version");
    let headers = str("x-xai-token-auth: xai-grok-cli\r\nx-grok-client-version: ",
        if version.len > 0 && version.len <= 128 && config::clean(version) { version } else { "0.1.202" }, "\r\n");
    let entries = json::member(cache, "models");
    if entries && err.len == 0 && value::is_object(entries) {
        json::each(entries) { item =>
            var info = json::member(item, "info");
            if !info { info .= item; }
            if supported(info) { add(cat, p, item.key, value::text(info, "name"), headers, value::number(info, "context_window")); }
        }
    }
    if cat.models.len == start { add(cat, p, "grok-4", "grok-4", headers, 0); }
}

fn cursor_models(dir: const u8[:], bytes: u8[>..]&) -> bool {
    var file: u8[>..] = [];
    if env("ASTER_CURSOR_MODELS_FILE", file) {
        return path::is_abs(file) && store::read_bounded(file, 1048576, bytes);
    }
    var search: u8[>..] = [];
    var host: u8[>..] = [];
    if !host_os(host) || !env("PATH", search) { return false; }
    let windows = host[..] == "windows";
    for part in split(search[..], if windows { ';' } else { ':' }) {
        if !path::is_abs(part) { continue; }
        let binary = config::join_path(part, if windows { "agent.exe" } else { "agent" });
        if stat_kind(binary, true) != 1 { continue; }
        let argv = str(binary[..], "\0models\0\0");
        var err: u8[>..] = [];
        return process::run(argv, dir, "\n", 5000, 1048576, sync::cancel_token_none(), bytes, err) == 0;
    }
    return false;
}

fn cursor(cat: config::Catalog&) {
    let dir = home_dir("ASTER_CURSOR_HOME", "", ".cursor");
    var file: u8[>..] = [];
    var token: u8[>..] = [];
    if !path::is_abs(dir) || !env("ASTER_CURSOR_TOKEN_FILE", file) || !path::is_abs(file) ||
        !store::read_bounded(file, 16384, token) || trim(token[..]).len == 0 { return; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "cli-config.json"), 1048576, raw) { return; }
    var doc: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let login, error = json::parse(raw, doc, strings);
    if error.len != 0 || !cursor_identity(login) || !cursor_usable(trim(token[..])) { return; }
    var data: u8[>..] = [];
    if !cursor_models(dir, data) { return; }
    var endpoint: u8[>..] = [];
    var version: u8[>..] = [];
    env("CURSOR_API_ENDPOINT", endpoint);
    env("ASTER_CURSOR_CLIENT_VERSION", version);
    let p = provider(cat, "cursor", cursor_origin(endpoint), trim(token[..]), "cursor");
    if p < 0 { return; }
    cursor_options(login, version, cat.providers[p].headers);
    let before = cat.models.len;
    cursor_catalog(cat, p, data);
    if before == cat.models.len { cat.providers.pop(); }
}

fn quark(cat: config::Catalog&, endpoint: const u8[:], prefer: bool) -> bool {
    if cat.providers.len >= 512 || cat.models.len >= 4096 || !browser::origin(endpoint) { return false; }
    var p = config::Provider { id: "quark", quark_account: true, imported: true, .. };
    p.url.append(endpoint);
    cat.providers.push(p);
    cat.models.push(config::Model { provider: cat.providers.len - 1, id: "kbot", name: "夸克 Kbot", text_only: true, .. });
    if prefer || trim(cat.preferred[..]).len == 0 {
        cat.preferred.clear();
        cat.preferred.append("quark/kbot");
    }
    return true;
}

fn load(cat: config::Catalog&) {
    if cat.error.len > 0 || cat.deny_imports { return; }
    if cat.imports.grok && !env_flag("ASTER_DISABLE_GROK_ACCOUNT") { grok(cat); }
    if cat.imports.cursor && !env_flag("ASTER_DISABLE_CURSOR_ACCOUNT") { cursor(cat); }
    if cat.imports.codex && !env_flag("ASTER_DISABLE_CODEX_ACCOUNT") { codex(cat); }
    if cat.imports.quark && !env_flag("ASTER_DISABLE_QUARK_ACCOUNT") {
        var raw: u8[>..] = [];
        env("ASTER_QUARK_CDP_URL", raw);
        let endpoint = trim(raw[..]);
        quark(cat, if endpoint.len == 0 { "http://127.0.0.1:9222" } else { endpoint }, env_flag("ASTER_PREFER_QUARK"));
    }
}
