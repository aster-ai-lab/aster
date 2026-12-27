namespace account;
import std;
import os;
import path;
import time;
import crypto;
import url;
import json;
import http.client;
import aster_json;
import aster_os;
import aster_core.store_files;
import .host_transport;
import .auth_cache;
import .command_output;

struct Provider {
    auth: Authority = Authority { .. },
    base: u8[..2048] = "",
    token: u8[..2048] = "",
    browser: u8[..2048] = "",
    device: u8[..2048] = "",
    revision: u8[..64] = "",
}

fn same_origin(issuer: const u8[:], endpoint: const u8[:]) -> bool {
    var a = http::ParsedUrl { .. };
    var b = http::ParsedUrl { .. };
    return host_transport::valid_url(endpoint) && http::parse_url(issuer, a) && http::parse_url(endpoint, b) &&
           a.host[..] == b.host[..] && a.port == b.port && a.is_https == b.is_https;
}

fn configure(provider: Provider&, base: const u8[:]) -> bool {
    if !authority(provider.auth) || !host_transport::valid_url(provider.auth.issuer) ||
       !host_transport::plain(provider.auth.client, 512) || base.len == 0 || base.len > provider.base.cap { return false; }
    var policy: u8[>..] = [];
    if env("GROK_FORCE_LOGIN_TEAM_ID", policy) || env("GROK_AUTH_PROVIDER_COMMAND", policy) { return false; }
    provider.base.append(base);
    return true;
}

fn discover(provider: Provider&, device: bool) -> bool {
    let issuer = provider.auth.issuer[..];
    if device && !provider.auth.custom {
        format(provider.token, issuer, "/oauth2/token");
        format(provider.device, issuer, "/oauth2/device/code");
        return true;
    }
    var data: u8[>..] = [];
    if host_transport::identity(str(issuer, "/.well-known/openid-configuration"), "", "", data) != 200 { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(data, nodes, strings);
    let token = value::text(doc, "token_endpoint");
    let authorize = value::text(doc, if device { "device_authorization_endpoint" } else { "authorization_endpoint" });
    if err.len != 0 || value::text(doc, "issuer") != issuer || !same_origin(issuer, token) ||
       !same_origin(issuer, authorize) { return false; }
    provider.token.append(token);
    if device { provider.device.append(authorize); }
    else { provider.browser.append(authorize); }
    return true;
}

fn load_file(file: const u8[:], raw: u8[>..]&) -> bool {
    if file.len == 0 { return false; }
    if stat_kind(file, false) == 0 { raw.append("{}"); return true; }
    var host: u8[>..] = [];
    if !host_os(host) || (host[..] != "windows" && (stat_mode(file, false) & 63) != 0) { return false; }
    return store::read_bounded(file, LIMIT, raw);
}

fn revision(entry: json::Node?) -> u8[>..] {
    var result: u8[>..] = [];
    crypto::sha256_hex(value::encode(entry), result);
    return result;
}

fn begin_login(provider: Provider&, device: bool) -> bool {
    var base: u8[>..] = [];
    var supplied: u8[>..] = [];
    if env("GROK_AUTH", supplied) || env("GROK_DEPLOYMENT_KEY", supplied) ||
       !host_transport::endpoint(base) || !configure(provider, base) { return false; }
    var raw: u8[>..] = [];
    if !load_file(location(), raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, strings);
    if err.len > 0 || !valid_map(doc) { return false; }
    provider.revision.append(revision(json::member(doc, scope(provider.auth))));
    return discover(provider, device);
}

// Replace only the scope observed when this login or refresh began. Do not
// resurrect a signed-out account if a delayed network response arrives.
fn replace_entry(provider: const Provider&, entry: const u8[:]) -> bool {
    let file = location();
    if file.len == 0 || !store::private_dir(path::dir(file)) { return false; }
    let lock = lock_file(file);
    if lock == 0 { return false; }
    defer filelock::release(lock);
    var raw: u8[>..] = [];
    if !load_file(file, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, strings);
    let name = scope(provider.auth);
    if err.len > 0 || !valid_map(doc) || revision(json::member(doc, name))[..] != provider.revision[..] { return false; }
    guard doc else { return false; }
    var data = str("{", value::quoted(name), ":", entry);
    json::each(doc) { other =>
        if other.key != name[..] {
            data.push(',');
            json::format_key(data, other.key);
            if !cmdout::pretty(data, other, 1) { return false; }
        }
    }
    data.append("}\n");
    return data.len <= LIMIT && store::write_private(file, data);
}

// Resolve the user from the authenticated service. Unverified ID-token claims
// never determine the local account, team or privileges.
fn complete(provider: const Provider&, response: const u8[:], previous: json::Node?, access: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let token, error = json::parse(response, nodes, strings);
    let key = value::text(token, "access_token");
    let kind = value::text(token, "token_type");
    if error.len > 0 || !host_transport::plain(key, 16384) || (kind != "Bearer" && kind != "bearer") { return false; }
    let ttl = value::number(token, "expires_in", if json::member(token, "expires_in") { 0 } else { 2592000 });
    if ttl < 1 || ttl > 253402300799 - time::now_unix() { return false; }
    let next = value::text(token, "refresh_token");
    let refresh = if next.len > 0 { next } else { value::text(previous, "refresh_token") };
    if refresh.len > 0 && !host_transport::plain(refresh, 16384) { return false; }
    var user_data: u8[>..] = [];
    if host_transport::identity(str(provider.base[..], "/user"), "", key, user_data) != 200 { return false; }
    var fields: json::Node[>..] = [];
    var values: u8[>..] = [];
    let user, invalid = json::parse(user_data, fields, values);
    let id = value::text(user, "userId");
    if invalid.len > 0 || !host_transport::plain(id, 512) ||
       (previous && value::text(previous, "user_id") != id) { return false; }
    var created: u8[>..] = [];
    var expires: u8[>..] = [];
    let now = time::now_unix();
    if !time::format_rfc3339(now, created) || !time::format_rfc3339(now + ttl, expires) { return false; }
    var item = str("{\"auth_mode\":\"oidc\",\"create_time\":", value::quoted(created),
        ",\"expires_at\":", value::quoted(expires), ",\"key\":", value::quoted(key),
        ",\"user_id\":", value::quoted(id), ",\"oidc_issuer\":", value::quoted(provider.auth.issuer),
        ",\"oidc_client_id\":", value::quoted(provider.auth.client), ",\"aster_proxy_base\":", value::quoted(provider.base));
    if provider.device.len > 0 { item.append(",\"aster_device_login\":true"); }
    let reasons = json::member(user, "teamBlockedReasons");
    if reasons {
        if !value::is_array(reasons) { return false; }
        format(item, ",\"team_blocked_reasons\":", value::encode(reasons));
    }
    let admin, has_admin = json::as_bool(json::member(user, "canAdministerTeam"));
    if has_admin { format(item, ",\"can_administer_team\":", admin); }
    if refresh.len != 0 { format(item, ",\"refresh_token\":", value::quoted(refresh)); }
    for key_name in ["email", "principalType", "teamId"] {
        let field = value::text(user, key_name);
        let name = if key_name == "email" { "email" } else if key_name == "teamId" { "team_id" } else { "principal_type" };
        if field.len > 0 { format(item, ",\"", name, "\":", value::quoted(field)); }
    }
    let opt_out, known = json::as_bool(json::member(user, "codingDataRetentionOptOut"));
    format(item, ",\"coding_data_retention_opt_out\":", !known || opt_out, "}");
    if is_cancelled() || !replace_entry(provider, item) { return false; }
    access.append(key);
    return true;
}

fn current(base: const u8[:], file: const u8[:], access: u8[>..]&) -> bool {
    var provider = Provider { .. };
    var raw: u8[>..] = [];
    if !configure(provider, base) || !load_file(file, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let doc, err = json::parse(raw, nodes, strings);
    if err.len > 0 || !valid_map(doc) { return false; }
    let entry = json::member(doc, scope(provider.auth));
    let bound = value::text(entry, "aster_proxy_base");
    if (bound.len > 0 && bound != base) || (bound.len == 0 && base != host_transport::DEFAULT_BASE) ||
       value::text(entry, "auth_mode") != "oidc" || value::text(entry, "oidc_issuer") != provider.auth.issuer[..] ||
       value::text(entry, "oidc_client_id") != provider.auth.client[..] { return false; }
    var deadline = 0;
    if json::member(entry, "expires_at") {
        if !time::parse_rfc3339(value::text(entry, "expires_at"), deadline) { return false; }
    } else {
        if !time::parse_rfc3339(value::text(entry, "create_time"), deadline) { return false; }
        deadline += 2592000;
    }
    let refresh = value::text(entry, "refresh_token");
    let key = value::text(entry, "key");
    if deadline > time::now_unix() + (if refresh.len == 0 { 0 } else { 300 }) {
        if !host_transport::plain(key, 16384) { return false; }
        access.append(key);
        return true;
    }
    if !host_transport::plain(refresh, 16384) || !discover(provider, value::flag(entry, "aster_device_login") && !provider.auth.custom) { return false; }
    provider.revision.append(revision(entry));
    var form = str("grant_type=refresh_token");
    url::query_append(form, "client_id", provider.auth.client);
    url::query_append(form, "refresh_token", refresh);
    var data: u8[>..] = [];
    return host_transport::identity(provider.token, form, "", data) == 200 && complete(provider, data, entry, access);
}
