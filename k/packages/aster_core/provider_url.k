namespace model;

import std;
import .config;

fn uses_responses(protocol: const u8[:]) -> bool {
    return protocol == "openai-responses" || protocol == "codex";
}

fn ipv4_octet(s: const u8[:], pos: i64&) -> i64 {
    if pos >= s.len || s[pos] < '0' || s[pos] > '9' { return -1; }
    var val = 0;
    var digits = 0;
    while pos < s.len && s[pos] >= '0' && s[pos] <= '9' {
        if digits > 0 && val == 0 { return -1; }
        val = val * 10 + (s[pos] - '0');
        if val > 255 { return -1; }
        pos++;
        digits++;
    }
    return val;
}

// Allow loopback and explicitly configured RFC1918 LAN IPv4 provider hosts
// (10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16) while keeping DNS-rebinding
// protection on public hostnames and blocking link-local metadata (169.254.0.0/16).
fn private_lan_host(host: const u8[:]) -> bool {
    if host == "127.0.0.1" || host == "localhost" || host == "::1" { return true; }
    var p = 0;
    let a = ipv4_octet(host, p);
    if a < 0 || p >= host.len || host[p] != '.' { return false; }
    p++;
    let b = ipv4_octet(host, p);
    if b < 0 || p >= host.len || host[p] != '.' { return false; }
    p++;
    let c = ipv4_octet(host, p);
    if c < 0 || p >= host.len || host[p] != '.' { return false; }
    p++;
    let d = ipv4_octet(host, p);
    if d < 0 || p != host.len { return false; }
    return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168);
}

// Catalog discovery and generation share the same provider root. Versioned
// Coding Plan roots and explicit endpoints must not acquire a second API path.
fn api_url(p: const config::Provider&, protocol: const u8[:], catalog: bool) -> u8[>..] {
    if protocol == "codex" { return str("https://chatgpt.com/backend-api/codex/responses"); }
    let anthropic = protocol == "anthropic";
    let responses = uses_responses(protocol);
    let glm = protocol == "glm";
    let base = if p.url.len > 0 { p.url[..] }
        else if anthropic { "https://api.anthropic.com" }
        else if glm { "https://open.bigmodel.cn" }
        else if p.id[..] == "openai" || p.id[..] == "openai-responses" { "https://api.openai.com" }
        else { "" };
    if base.len == 0 { return str(""); }
    if responses && ends_with(base, "/responses") {
        return if catalog { str(base[..base.len-10], "/models") } else { str(base) };
    }
    var end = base.len;
    if !anthropic && ends_with(base, "/chat/completions") {
        end -= 17;
        if !responses { return if catalog { str(base[..end], "/models") } else { str(base) }; }
    }
    if !(glm && catalog) {
        while ends_with(base[..end], "/v1") { end -= 3; }
        while end > 0 && base[end-1] == '/' { end--; }
    }
    let origin = base[..end];
    let versioned = find(origin, "/api/") >= 0 || ends_with(origin, "/v4") || ends_with(origin, "/v3") || ends_with(origin, "/v2");
    let version = if glm { if find(origin, "/paas/v4") >= 0 { "" } else { "/api/paas/v4" } }
        else if anthropic || !versioned { "/v1" } else { "" };
    let suffix = if catalog { "/models" } else if responses { "/responses" } else if anthropic { "/messages" } else { "/chat/completions" };
    return str(origin, version, suffix);
}
