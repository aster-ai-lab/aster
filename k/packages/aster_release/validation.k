namespace release;
import std;
import json;
import aster_web;
import aster_packages;
import aster_json;

const SCHEMA = "aster.code.agent-release.v1";
const PROTOCOL = "aster.code.agent.v1";
const IMAGE = "application/vnd.oci.image.manifest.v1+json";
const MAX_SOURCE = 65536;
const MAX_TOKEN = 8192;
const MAX_ITEMS = 256;
const MAX_LEVEL = 65535;

fn dotted(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 128 { return false; }
    var first = true;
    for c in name {
        if c >= 'a' && c <= 'z' { first = false; }
        else if first { return false; }
        else if c == '.' { first = true; }
        else if !ascii::is_digit(c) && c != '-' { return false; }
    }
    return !first;
}

fn protocol_valid(name: const u8[:]) -> bool {
    const prefix = "aster.code.agent.v";
    if !starts_with(name, prefix) || name.len > prefix.len + 5 { return false; }
    let n, ok = parse_int(name[prefix.len..]);
    return ok && n > 0 && n <= MAX_LEVEL && name[prefix.len..] == str(n)[..];
}

fn portable_path(path: const u8[:], secret: bool) -> bool {
    let prefix = if secret { "/run/secrets/" } else { "/" };
    if path.len <= prefix.len || path.len > 256 || !starts_with(path, prefix) || ends_with(path, "/") { return false; }
    for segment in split(path[prefix.len..], '/') {
        if segment.len == 0 || segment == "." || segment == ".." { return false; }
        for c in segment {
            if !ascii::is_alnum(c) && !contains("-._", c) && (secret || c != '~') { return false; }
        }
    }
    return true;
}

fn environment(name: const u8[:], prefix: bool = false) -> bool {
    if name.len == 0 || name.len > 128 || ascii::is_digit(name[0]) { return false; }
    if prefix && (name.len < 8 || name.len > 64 || name[0] == '_' || !ends_with(name, "_")) { return false; }
    for c in name {
        if !ascii::is_digit(c) && c != '_' && (c < 'A' || c > 'Z') { return false; }
    }
    return true;
}

// Reference URIs describe provenance only. They are never fetched.
fn valid_uri(uri: const u8[:]) -> bool {
    if uri.len == 0 || uri.len > 2048 { return false; }
    for c in uri { if c <= 32 || c >= 127 || c == '?' || c == '#' { return false; } }
    let lower = web::lower(uri);
    if starts_with(lower, "urn:") {
        if !starts_with(lower, "urn://") { return uri.len > 4; }
        let path = find(uri[6..], "/");
        return path >= 0 && find(uri[6..6+path], "@") < 0;
    }
    if !starts_with(lower, "https://") { return false; }
    let tail = uri[8..];
    let start = find(tail, "/");
    let host = if start < 0 { tail } else { tail[..start] };
    if host.len == 0 || contains(host, '@') || contains(host, '\\') { return false; }
    let colon = find(host, ":");
    if colon < 0 { return !contains(host, '[') && !contains(host, ']'); }
    var separator = colon;
    if host[0] == '[' {
        let end = find(host, "]");
        if end < 3 || !contains(host[1..end], ':') { return false; }
        for c in host[1..end] {
            if !ascii::is_digit(c) && (c < 'a' || c > 'f') && (c < 'A' || c > 'F') && c != ':' && c != '.' { return false; }
        }
        if end + 1 == host.len { return true; }
        separator = end + 1;
    }
    if separator == 0 || host[separator] != ':' { return false; }
    if separator + 1 == host.len { return true; }
    let port = host[separator+1..];
    for c in port { if !ascii::is_digit(c) { return false; } }
    let number, ok = parse_int(port);
    return ok && number >= 0 && number <= 65535;
}
