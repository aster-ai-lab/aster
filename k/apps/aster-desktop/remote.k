// Optional LAN pairing for the K Desktop Host. Loopback keeps the desktop token.
namespace desktopremote;

import std;
import os;
import json;
import time;
import path;
import net;
import sync;
import crypto;
import uuid;
import aster_os;
import aster_core.config;
import aster_core.store;
import aster_core.store_files;
import aster_core.process;
import aster_core.value;

fn file(state: const u8[:]) -> u8[>..] {
    return config::join_path(state, "desktop-remote.json");
}

fn load(state: const u8[:], raw: u8[>..]&) -> bool {
    raw.clear();
    return store::read_bounded(file(state), 65536, raw) && raw.len > 1;
}

fn save(state: const u8[:], raw: const u8[:]) -> bool {
    if !store::private_dir(state) { return false; }
    return store::write_private(file(state), raw);
}

fn lan_ip(out: u8[>..]&) -> bool {
    out.clear();
    var forced: u8[>..] = [];
    if env("ASTER_TEST_LAN_ADDRESS", forced) && forced.len > 0 && !contains(forced[..], 0) {
        out.append(forced[..]);
        return true;
    }
    var platform: u8[>..] = [];
    host_os(platform);
    var stdout: u8[>..] = [];
    var stderr: u8[>..] = [];
    if platform[..] == "macos" || platform[..] == "darwin" {
        if process::run("ipconfig\0getifaddr\0en0\0\0", ".", " ", 3000, 256, sync::cancel_token_none(), stdout, stderr) == 0 {
            out.append(trim(stdout));
        }
        if out.len == 0 {
            stdout.clear();
            if process::run("ipconfig\0getifaddr\0en1\0\0", ".", " ", 3000, 256, sync::cancel_token_none(), stdout, stderr) == 0 {
                out.append(trim(stdout));
            }
        }
    } else if platform[..] == "linux" {
        if process::run("hostname\0-I\0\0", ".", " ", 3000, 1024, sync::cancel_token_none(), stdout, stderr) == 0 {
            let first, _, _ = split_once(trim(stdout), ' ');
            out.append(first);
        }
    }
    return out.len > 0 && find(out, ".") > 0;
}

fn enabled(state: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !load(state, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(raw, nodes, decoded);
    return err.len == 0 && value::flag(record, "enabled") && value::flag(record, "lan");
}

fn lan_host(state: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var raw: u8[>..] = [];
    if !load(state, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(raw, nodes, decoded);
    if err.len != 0 || !value::flag(record, "enabled") { return false; }
    let ip = value::text(record, "lanIp");
    let port = value::number(record, "port", 0);
    if ip.len == 0 || port <= 0 { return false; }
    format(out, ip, ":", port);
    return true;
}

fn status(state: const u8[:], out: u8[>..]&) {
    out.clear();
    var raw: u8[>..] = [];
    if !load(state, raw) {
        out.append("{\"enabled\":false,\"port\":0,\"tailscale\":{\"installed\":false,\"running\":false,\"dnsName\":null,\"httpsReady\":false,\"serveUrl\":null},\"externalUrl\":null,\"lanUrl\":null,\"resumeError\":null,\"pairingExpiresAt\":null,\"devices\":[]}");
        return;
    }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(raw, nodes, decoded);
    if err.len != 0 {
        out.append("{\"enabled\":false,\"port\":0,\"tailscale\":{\"installed\":false,\"running\":false,\"dnsName\":null,\"httpsReady\":false,\"serveUrl\":null},\"externalUrl\":null,\"lanUrl\":null,\"resumeError\":null,\"pairingExpiresAt\":null,\"devices\":[]}");
        return;
    }
    let on = value::flag(record, "enabled");
    let port = value::number(record, "port", 0);
    var lan_url: u8[>..] = [];
    let ip = value::text(record, "lanIp");
    if on && value::flag(record, "lan") && ip.len > 0 && port > 0 {
        lan_url.append(value::quoted(str("http://", ip, ":", port)));
    } else {
        lan_url.append("null");
    }
    var expires = str("null");
    let pairing = json::member(record, "pairing");
    if pairing {
        let at = value::number(pairing, "expiresAt", 0);
        if at > time::now_unix() * 1000 { expires = str(at); }
    }
    format(out, "{\"enabled\":", on, ",\"port\":", port,
        ",\"tailscale\":{\"installed\":false,\"running\":false,\"dnsName\":null,\"httpsReady\":false,\"serveUrl\":null},\"externalUrl\":null,\"lanUrl\":",
        lan_url[..], ",\"resumeError\":null,\"pairingExpiresAt\":", expires[..], ",\"devices\":[");
    let devices = json::member(record, "devices");
    var first = true;
    if devices && value::is_array(devices) {
        json::each(devices) { device =>
            if !first { out.push(','); }
            first = false;
            format(out, "{\"manageHost\":", value::flag(device, "manageHost"),
                ",\"id\":", value::quoted(value::text(device, "id"))[..],
                ",\"name\":", value::quoted(value::text(device, "name"))[..],
                ",\"createdAt\":", value::number(device, "createdAt", 0),
                ",\"lastSeenAt\":null,\"current\":false}");
        }
    }
    out.append("]}");
}

fn hex_id(out: u8[>..]&, n: i64) {
    out.clear();
    while out.len < n {
        var id: u8[>..] = [];
        uuid::format(uuid::v4(), id);
        for c in id {
            if c != '-' { out.push(c); }
        }
    }
    if out.len > n { out.resize(n, 0); }
}

fn set_remote(state: const u8[:], params: json::Node?, port: i64, out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    let on = value::flag(params, "enabled");
    if !on {
        if !save(state, "{\"enabled\":false,\"lan\":false,\"port\":0,\"lanIp\":\"\",\"pairing\":null,\"devices\":[]}") {
            message.append("Unable to stop remote access");
            return false;
        }
        status(state, out);
        return true;
    }
    if value::flag(params, "tailscaleServe") || value::text(params, "externalUrl").len > 0 {
        message.append("This K Desktop Host currently enables local-network access only");
        return false;
    }
    if !value::flag(params, "lan") {
        message.append("Choose one remote connection method");
        return false;
    }
    var ip: u8[>..] = [];
    if !lan_ip(ip) {
        message.append("No local network address found");
        return false;
    }
    var devices = str("[]");
    var raw: u8[>..] = [];
    if load(state, raw) {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let record, err = json::parse(raw, nodes, decoded);
        if err.len == 0 && json::member(record, "devices") { devices = value::encode(json::member(record, "devices")); }
    }
    let record = str("{\"enabled\":true,\"lan\":true,\"port\":", port, ",\"lanIp\":", value::quoted(ip[..])[..],
        ",\"pairing\":null,\"devices\":", devices[..], "}");
    if !save(state, record) { message.append("Unable to save remote access"); return false; }
    status(state, out);
    return true;
}

fn create_pairing(state: const u8[:], manage_host: bool, out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    if manage_host {
        message.append("Host management requires HTTPS");
        return false;
    }
    var host: u8[>..] = [];
    if !enabled(state) || !lan_host(state, host) {
        message.append("Start a remote connection before pairing a device");
        return false;
    }
    var raw: u8[>..] = [];
    load(state, raw);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(raw, nodes, decoded);
    if err.len != 0 { message.append("Remote state unavailable"); return false; }
    var code: u8[>..] = [];
    hex_id(code, 8);
    let expires = time::now_unix() * 1000 + 600000;
    var devices = str("[]");
    if json::member(record, "devices") { devices = value::encode(json::member(record, "devices")); }
    let next = str("{\"enabled\":true,\"lan\":true,\"port\":", value::number(record, "port", 0),
        ",\"lanIp\":", value::quoted(value::text(record, "lanIp"))[..],
        ",\"pairing\":{\"code\":", value::quoted(code[..])[..], ",\"manageHost\":false,\"expiresAt\":", expires, "},\"devices\":",
        devices[..], "}");
    if !save(state, next) { message.append("Unable to save pairing"); return false; }
    format(out, "{\"manageHost\":false,\"code\":", value::quoted(code[..])[..],
        ",\"url\":", value::quoted(str("http://", host[..], "/#pair=", code[..]))[..],
        ",\"expiresAt\":", expires, "}");
    return true;
}

fn revoke(state: const u8[:], device_id: const u8[:], out: u8[>..]&, message: u8[>..]&) -> bool {
    out.clear(); message.clear();
    var raw: u8[>..] = [];
    if !load(state, raw) { status(state, out); return true; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(raw, nodes, decoded);
    if err.len != 0 { message.append("Remote state unavailable"); return false; }
    var kept: u8[>..] = [];
    kept.append("[");
    var first = true;
    let devices = json::member(record, "devices");
    if devices && value::is_array(devices) {
        json::each(devices) { device =>
            if value::text(device, "id") != device_id {
                if !first { kept.push(','); }
                first = false;
                kept.append(value::encode(device));
            }
        }
    }
    kept.append("]");
    var pairing = str("null");
    if json::member(record, "pairing") { pairing = value::encode(json::member(record, "pairing")); }
    let next = str("{\"enabled\":", value::flag(record, "enabled"), ",\"lan\":", value::flag(record, "lan"),
        ",\"port\":", value::number(record, "port", 0), ",\"lanIp\":", value::quoted(value::text(record, "lanIp"))[..],
        ",\"pairing\":", pairing[..], ",\"devices\":", kept[..], "}");
    if !save(state, next) { message.append("Unable to revoke device"); return false; }
    status(state, out);
    return true;
}

fn hex_ok(value: const u8[:], n: i64) -> bool {
    if value.len != n { return false; }
    for c in value {
        let digit = c >= '0' && c <= '9';
        let hex = c >= 'a' && c <= 'f';
        if !digit && !hex { return false; }
    }
    return true;
}

fn session_ok(state: const u8[:], session: const u8[:]) -> bool {
    let id, token, found = split_once(session, '.');
    if !found || !hex_ok(id, 32) || !hex_ok(token, 64) { return false; }
    var raw: u8[>..] = [];
    if !load(state, raw) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(raw, nodes, decoded);
    if err.len != 0 || !value::flag(record, "enabled") { return false; }
    var hash: u8[>..] = [];
    crypto::sha256_hex(token, hash);
    let devices = json::member(record, "devices");
    var ok = false;
    if devices && value::is_array(devices) {
        json::each(devices) { device =>
            if value::text(device, "id") == id && value::text(device, "tokenHash") == hash[..] { ok = true; }
        }
    }
    return ok;
}

fn pair(state: const u8[:], body: const u8[:], session: u8[>..]&, message: u8[>..]&) -> bool {
    session.clear(); message.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let req, err = json::parse(body, nodes, decoded);
    if err.len != 0 { message.append("Invalid pairing request"); return false; }
    let code_raw = trim(value::text(req, "code"));
    let name_raw = trim(value::text(req, "deviceName"));
    var code: u8[>..] = [];
    var name: u8[>..] = [];
    code.append(code_raw);
    name.append(name_raw);
    if name.len == 0 || name.len > 100 { message.append("Enter a device name of up to 100 characters"); return false; }
    var raw: u8[>..] = [];
    if !load(state, raw) { message.append("Invalid or expired pairing code"); return false; }
    var rec_nodes: json::Node[>..] = [];
    var rec_decoded: u8[>..] = [];
    let record, rec_err = json::parse(raw, rec_nodes, rec_decoded);
    let pairing = json::member(record, "pairing");
    if rec_err.len != 0 || !pairing || value::text(pairing, "code") != code[..] ||
        value::number(pairing, "expiresAt", 0) <= time::now_unix() * 1000 {
        message.append("Invalid or expired pairing code");
        return false;
    }
    var id: u8[>..] = [];
    var token: u8[>..] = [];
    let proposed = value::text(req, "proposedSession");
    if proposed.len > 0 {
        let pid, ptoken, found = split_once(proposed, '.');
        if !found || !hex_ok(pid, 32) || !hex_ok(ptoken, 64) {
            message.append("Invalid proposed pairing session");
            return false;
        }
        id.append(pid); token.append(ptoken);
    } else {
        hex_id(id, 32); hex_id(token, 64);
    }
    var hash: u8[>..] = [];
    crypto::sha256_hex(token, hash);
    var devices: u8[>..] = [];
    devices.append("[");
    var first = true;
    var count: i64 = 0;
    let existing = json::member(record, "devices");
    if existing && value::is_array(existing) {
        json::each(existing) { device =>
            if value::text(device, "id") != id[..] {
                if !first { devices.push(','); }
                first = false;
                count++;
                devices.append(value::encode(device));
            }
        }
    }
    if count >= 64 {
        message.append("Paired device limit reached (max 64); revoke an old device first");
        return false;
    }
    if !first { devices.push(','); }
    format(devices, "{\"id\":", value::quoted(id[..])[..], ",\"name\":", value::quoted(name)[..],
        ",\"manageHost\":false,\"createdAt\":", time::now_unix() * 1000, ",\"tokenHash\":", value::quoted(hash[..])[..], "}");
    devices.append("]");
    let next = str("{\"enabled\":true,\"lan\":true,\"port\":", value::number(record, "port", 0),
        ",\"lanIp\":", value::quoted(value::text(record, "lanIp"))[..],
        ",\"pairing\":null,\"devices\":", devices[..], "}");
    if next.len > 65536 {
        message.append("Remote pairing state exceeds 64 KiB limit");
        return false;
    }
    if !save(state, next) { message.append("Unable to save paired device"); return false; }
    format(session, id[..], ".", token[..]);
    return true;
}

fn start_lan(state: const u8[:], port: i64) -> i64 {
    if !enabled(state) { return -1; }
    var raw: u8[>..] = [];
    if !load(state, raw) { return -1; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(raw, nodes, decoded);
    if err.len != 0 { return -1; }
    let ip = value::text(record, "lanIp");
    if ip.len == 0 { return -1; }
    return net::listen_tcp(ip, port as! i32);
}
