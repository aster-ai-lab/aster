// Opt-in, local account catalog projection. Never trust a model cache to
// choose endpoint URLs, headers, or new account sources.
namespace accounts;
import std;
import os;
import path;
import sync;
import crypto;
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

fn codex(cat: config::Catalog&, state: const u8[:], pinned: const u8[:]) -> config::ImportIssue {
    let dir = home_dir("ASTERX_HOME", "CODEX_HOME", ".codex");
    if !path::is_abs(dir) { return .Credentials; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "auth.json"), 262144, raw) { return .Credentials; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let login, error = json::parse(raw, nodes, buf);
    if error.len > 0 { return .Credentials; }
    let tokens = json::member(login, "tokens");
    let access = value::text(tokens, "access_token");
    let id = value::text(tokens, "account_id");
    if id.len == 0 || id.len > 1024 || !config::clean(id) || !current(access) { return .Credentials; }
    var bytes: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "models_cache.json"), 1048576, bytes) { return .Models; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let cache, err = json::parse(bytes, doc, decoded);
    if err.len > 0 { return .Models; }
    let entries = json::member(cache, "models");
    guard entries else { return .Models; }
    if !value::is_array(entries) { return .Models; }
    let version = value::text(cache, "client_version");
    var pin: u8[>..] = [];
    if pinned.len > 0 { pin.append(pinned); } else { env("ASTER_CODEX_MODEL_VERSION", pin); }
    var selected: u8[>..] = [];
    if codex_release(version) >= 0 {
        var root = str(state);
        if root.len == 0 { root = home_dir("ASTER_HOME", "", ".aster"); }
        let folder = config::join_path(root, "codex-models");
        if path::is_abs(root) && store::private_dir(root) && store::private_dir(folder) {
            var scope: u8[>..] = [];
            crypto::sha256_hex(str(dir, "\0", id, "\0", value::text(cache, "identity")), scope);
            codex_snapshot(folder, scope, version, entries, pin, selected);
        }
    }
    if selected.len == 0 && pin.len > 0 && pin[..] != version { return .Version; }
    if selected.len > 0 {
        var saved: json::Node[>..] = [];
        var strings: u8[>..] = [];
        let models, issue = json::parse(selected, saved, strings);
        if issue.len > 0 || !models || !value::is_array(models) { return .Models; }
        return codex_models(cat, access, id, models);
    } else { return codex_models(cat, access, id, entries); }
}

fn codex_models(cat: config::Catalog&, access: const u8[:], id: const u8[:], entries: json::Node&) -> config::ImportIssue {
    let p = provider(cat, "codex", "https://chatgpt.com/backend-api/codex", access, "codex");
    if p < 0 { return .Conflict; }
    let start = cat.models.len;
    let headers = str("chatgpt-account-id: ", id, "\r\n");
    json::each(entries) { item =>
        if supported(item) {
            add(cat, p, trim(value::text(item, "slug")), trim(value::text(item, "display_name")), headers, value::number(item, "context_window"));
        }
    }
    if cat.models.len == start { cat.providers.pop(); return .Models; }
    return .None;
}

// Compare only the numeric release. Builds of the same release keep their
// exact cache keys and follow the latest refresh unless explicitly pinned.
fn codex_release(version: const u8[:]) -> i64 {
    if version.len == 0 || version.len > 128 || !config::clean(version) { return -1; }
    let core, _, _ = split_once(version, '-');
    var rank: i64 = 0;
    var count = 0;
    for part in split(core, '.') {
        if count >= 3 || part.len == 0 || part.len > 6 { return -1; }
        for c in part { if c < '0' || c > '9' { return -1; } }
        let n, ok = parse_int(part);
        if !ok { return -1; }
        rank = rank * 1000000 + n;
        count++;
    }
    return if count == 3 { rank } else { -1 };
}

fn codex_file(folder: const u8[:], scope: const u8[:], version: const u8[:]) -> u8[>..] {
    var key: u8[>..] = [];
    crypto::sha256_hex(str(scope, "\0", version), key);
    return config::join_path(folder, str(key, ".json"));
}

fn codex_snapshot(folder: const u8[:], scope: const u8[:], version: const u8[:], entries: json::Node&,
                   pin: const u8[:], selected: u8[>..]&) {
    var projection = str("[");
    json::each(entries) { item =>
        if supported(item) {
            if projection.len > 1 { projection.push(','); }
            format(projection, "{\"slug\":", value::quoted(value::text(item, "slug"))[..],
                ",\"display_name\":", value::quoted(value::text(item, "display_name"))[..],
                ",\"context_window\":", value::number(item, "context_window"), "}");
            if projection.len >= 1048576 { return; }
        }
    }
    projection.push(']');
    let file = codex_file(folder, scope, version);
    var previous: u8[>..] = [];
    let same = store::read_bounded(file, 1048576, previous) && previous[..] == projection[..];
    let pointer = config::join_path(folder, str(scope, ".version"));
    var newest: u8[>..] = [];
    store::read_bounded(pointer, 128, newest);
    if codex_release(version) >= codex_release(newest) && newest[..] != version {
        if same || store::write_private_fast(file, projection) { store::write_private_fast(pointer, version); }
        newest = str(version);
    } else if !same { store::write_private_fast(file, projection); }
    let wanted = if pin.len > 0 { pin } else { newest[..] };
    if wanted != version && codex_release(wanted) >= 0 {
        if !store::read_bounded(codex_file(folder, scope, wanted), 1048576, selected) { selected.clear(); }
    }
}

fn grok(cat: config::Catalog&) -> config::ImportIssue {
    let dir = home_dir("ASTER_GROK_HOME", "GROK_HOME", ".grok");
    if !path::is_abs(dir) { return .Credentials; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "auth.json"), 262144, raw) { return .Credentials; }
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let login, error = json::parse(raw, nodes, buf);
    if error.len > 0 { return .Credentials; }
    let entry = json::member(login, "default");
    let key = trim(value::text(entry, "key"));
    let expiry = value::text(entry, "expires_at");
    var seconds = 0;
    if expiry.len > 0 && (!time::parse_rfc3339(expiry, seconds) || seconds <= time::now_unix()) { return .Credentials; }
    let p = provider(cat, "grok", "https://cli-chat-proxy.grok.com/v1", key, "openai");
    if p < 0 { return .Conflict; }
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
    return .None;
}

fn cursor_models(dir: const u8[:], bytes: u8[>..]&) -> config::ImportIssue {
    var file: u8[>..] = [];
    if env("ASTER_CURSOR_MODELS_FILE", file) {
        if path::is_abs(file) && store::read_bounded(file, 1048576, bytes) { return .None; }
        return .Models;
    }
    var search: u8[>..] = [];
    var host: u8[>..] = [];
    if !host_os(host) || !env("PATH", search) { return .Client; }
    let windows = host[..] == "windows";
    for part in split(search[..], if windows { ';' } else { ':' }) {
        if !path::is_abs(part) { continue; }
        let binary = config::join_path(part, if windows { "agent.exe" } else { "agent" });
        if stat_kind(binary, true) != 1 { continue; }
        let argv = str(binary[..], "\0models\0\0");
        var err: u8[>..] = [];
        if process::run(argv, dir, "\n", 5000, 1048576, sync::cancel_token_none(), bytes, err) == 0 { return .None; }
        return .Models;
    }
    return .Client;
}

fn cursor(cat: config::Catalog&) -> config::ImportIssue {
    let dir = home_dir("ASTER_CURSOR_HOME", "", ".cursor");
    var file: u8[>..] = [];
    var token: u8[>..] = [];
    if !path::is_abs(dir) || !env("ASTER_CURSOR_TOKEN_FILE", file) || !path::is_abs(file) ||
        !store::read_bounded(file, 16384, token) || trim(token[..]).len == 0 { return .Credentials; }
    var raw: u8[>..] = [];
    if !store::read_bounded(config::join_path(dir, "cli-config.json"), 1048576, raw) { return .Credentials; }
    var doc: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let login, error = json::parse(raw, doc, strings);
    if error.len != 0 || !cursor_identity(login) || !cursor_usable(trim(token[..])) { return .Credentials; }
    var data: u8[>..] = [];
    let issue = cursor_models(dir, data);
    if issue != .None { return issue; }
    var endpoint: u8[>..] = [];
    var version: u8[>..] = [];
    env("CURSOR_API_ENDPOINT", endpoint);
    env("ASTER_CURSOR_CLIENT_VERSION", version);
    let p = provider(cat, "cursor", cursor_origin(endpoint), trim(token[..]), "cursor");
    if p < 0 { return .Conflict; }
    cursor_options(login, version, cat.providers[p].headers);
    let before = cat.models.len;
    cursor_catalog(cat, p, data);
    if before == cat.models.len { cat.providers.pop(); return .Models; }
    return .None;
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

fn report(cat: config::Catalog&, source: const u8[:], issue: config::ImportIssue) {
    if issue == .None { return; }
    var failure = config::ImportFailure { issue: issue, .. };
    failure.source.append(source);
    cat.import_failures.push(failure);
}

fn load(cat: config::Catalog&, state: const u8[:] = "", pinned: const u8[:] = "") {
    cat.import_failures.clear();
    if cat.error.len > 0 || cat.deny_imports { return; }
    if cat.imports.grok {
        let issue: config::ImportIssue = if env_flag("ASTER_DISABLE_GROK_ACCOUNT") { .Disabled } else { grok(cat) };
        report(cat, "grok", issue);
    }
    if cat.imports.cursor {
        let issue: config::ImportIssue = if env_flag("ASTER_DISABLE_CURSOR_ACCOUNT") { .Disabled } else { cursor(cat) };
        report(cat, "cursor", issue);
    }
    if cat.imports.codex {
        let issue: config::ImportIssue = if env_flag("ASTER_DISABLE_CODEX_ACCOUNT") { .Disabled } else { codex(cat, state, pinned) };
        report(cat, "codex", issue);
    }
    if cat.imports.quark && !env_flag("ASTER_DISABLE_QUARK_ACCOUNT") {
        var raw: u8[>..] = [];
        env("ASTER_QUARK_CDP_URL", raw);
        let endpoint = trim(raw[..]);
        quark(cat, if endpoint.len == 0 { "http://127.0.0.1:9222" } else { endpoint }, env_flag("ASTER_PREFER_QUARK"));
    }
}
