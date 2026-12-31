namespace model;

import std;
import .config;

fn uses_responses(protocol: const u8[:]) -> bool {
    return protocol == "openai-responses" || protocol == "codex";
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
