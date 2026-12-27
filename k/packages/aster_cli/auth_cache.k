// Local account inspection and scope removal. Never forward credentials to
// the logger or put them into the command's long-lived state.
namespace account;
import std;
import os;
import path;
import time;
import json;
import aster_json;
import aster_os;
import aster_core.store_files;
import aster_core.config_paths;
import .command_output;
import .command_args;
import .user_guide;

const LIMIT = 4194304;

struct Authority {
    issuer: u8[..1024] = "",
    client: u8[..512] = "",
    custom: bool = false,
}

fn authority(auth: Authority&) -> bool {
    for prefix in ["GROK_OIDC_", "GROK_OAUTH2_"] {
        var issuer: u8[>..] = [];
        var id: u8[>..] = [];
        let configured = env(str(prefix, "ISSUER"), issuer);
        let named = env(str(prefix, "CLIENT_ID"), id);
        if configured || named {
            while issuer.len > 0 && issuer[issuer.len-1] == '/' { issuer.pop(); }
            if issuer.len == 0 || issuer.len > auth.issuer.cap || id.len == 0 || id.len > auth.client.cap ||
               find(id, "::") >= 0 || contains(id, '\n') || contains(issuer, '\n') { return false; }
            auth.issuer.append(issuer[..]);
            auth.client.append(id[..]);
            auth.custom = prefix == "GROK_OIDC_";
            return true;
        }
    }
    var local: u8[>..] = [];
    let dev = env("GROK_LOCAL_AUTH", local) && local.len > 0 && local[..] != "0";
    auth.issuer = if dev { "http://localhost:22255" } else { "https://auth.aster" };
    auth.client = "b1a00492-073a-47ea-816f-4c329264a828";
    return true;
}

fn scope(auth: const Authority&) -> u8[>..] {
    return str(auth.issuer[..], "::", auth.client[..]);
}

fn mode(row: json::Node?) -> const u8[:] {
    let kind = value::text(row, "auth_mode");
    if kind == "oidc" { return "Oidc"; }
    if kind == "api_key" { return "ApiKey"; }
    if kind == "external" { return "External"; }
    if kind == "web_login" || kind == "aster" { return "WebLogin"; }
    return "";
}

fn valid(row: json::Node?) -> bool {
    let _, key = json::as_string(json::member(row, "key"));
    let _, id = json::as_string(json::member(row, "user_id"));
    var stamp = 0;
    return key && id && mode(row).len > 0 && time::parse_rfc3339(value::text(row, "create_time"), stamp);
}

fn valid_map(doc: json::Node?) -> bool {
    if !value::is_object(doc) { return false; }
    guard doc else { return false; }
    var seen: u8[>..] = [];
    json::each(doc) { item =>
        let name = str("\n", item.key, "\n");
        if item.key.len == 0 || contains(item.key, '\n') || find(seen, name) >= 0 || !valid(item) { return false; }
        seen.append(name[..]);
    }
    return true;
}

enum SignedOut { Removed, Empty, Environment, Failed }

fn location() -> u8[>..] {
    var file: u8[>..] = [];
    if !env("GROK_AUTH_PATH", file) || file.len == 0 {
        file = config::join_path(store::product_home(), "auth.json");
    }
    if !path::is_abs(file) || path::base(file) == "auth.json.lock" { return []; }
    return file;
}

fn lock_file(file: const u8[:]) -> u64 {
    let dir = path::dir(file);
    if dir.len == 0 || stat_kind(dir, false) != 2 { return 0; }
    let lock = config::join_path(dir, "auth.json.lock");
    if stat_kind(lock, false) == 0 { store::publish_new(lock, ""); }
    return filelock::acquire(lock, true);
}

fn startup(guides: bool = true) {
    if guides { guide::extract(store::product_home()); }
}

// Login and logout operate only on the current issuer/client entry.
// A busy or malformed store must never be reported as a successful logout.
fn remove_current() -> SignedOut {
    var inline_value: u8[>..] = [];
    if env("GROK_AUTH", inline_value) && inline_value.len > 0 { return .Environment; }
    let file = location();
    if file.len == 0 { return .Failed; }
    if stat_kind(file, false) == 0 { return .Empty; }
    let handle = lock_file(file);
    if handle == 0 { return .Failed; }
    defer filelock::release(handle);
    var raw: u8[>..] = [];
    if !store::read_bounded(file, LIMIT, raw) { return .Failed; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, error = json::parse(raw, nodes, strings);
    if error.len > 0 || !valid_map(doc) { return .Failed; }
    guard doc else { return .Failed; }
    var auth = Authority { .. };
    if !authority(auth) { return .Failed; }
    let name = scope(auth);
    if !json::member(doc, name) { return .Empty; }
    var kept = str("{");
    json::each(doc) { row =>
        if row.key != name[..] {
            if kept.len > 1 { kept.push(','); }
            cmdout::line(kept, 1);
            json::format_key(kept, row.key);
            kept.push(' ');
            if !cmdout::pretty(kept, row, 1) { return .Failed; }
        }
    }
    if kept.len == 1 {
        if !os::delete_file(file) { return .Failed; }
    } else {
        kept.append("\n}");
        if kept.len > LIMIT || !store::write_private(file, kept) { return .Failed; }
    }
    return .Removed;
}

fn logout(start: i32) -> i32 {
    var args = cmdargs::Args { .. };
    let status = cmdargs::parse(args, "logout", start);
    if status >= 0 { return status; }
    let result = remove_current();
    if result == .Environment { return cmdout::fail("GROK_AUTH is set. Unset it before signing out."); }
    if result == .Failed { return cmdout::fail("Failed to clear auth. Check the account file and lock."); }
    if result == .Empty { write_stderr("No cached session to log out of.\n"); }
    else { write_stderr("Logged out\n"); }
    var api: u8[>..] = [];
    if env("ASTER_API_KEY", api) || env("GROK_CODE_ASTER_API_KEY", api) {
        write_stderr("ASTER_API_KEY is still set and will be used for authentication.\n");
    }
    return 0;
}
