namespace config;
import std;
import path;
import fmt;
import math;
import .acl;
import .config;
import aster_web.tavily;

struct SearchEngine {
    name: u8[..64] = "",
    enabled: bool = true,
    weight: f64 = 1.0,
    timeout_sec: i64 = 0,
}

struct Headless {
    tavily: web::ApiSettings = web::ApiSettings { .. },
    anysearch: web::ApiSettings = web::ApiSettings { .. },
    aliyun: web::ApiSettings = web::ApiSettings { .. },
    tencent: web::ApiSettings = web::ApiSettings { .. },
    deepseek: web::ApiSettings = web::ApiSettings { .. },
    doubao: web::ApiSettings = web::ApiSettings { .. },
    tinyfish: web::ApiSettings = web::ApiSettings { .. },
    firecrawl: web::ApiSettings = web::ApiSettings { .. },
    bocha: web::ApiSettings = web::ApiSettings { .. },
    gateway: web::ApiSettings = web::ApiSettings { .. },
    api_slot: i64 = 0,
    browser_first: bool = false,
    engines: SearchEngine[..32] = [],
    search_sec: i64 = 10,
    max_failures: i64 = 3,
    suspend_ms: i64 = 60000,
    backend: u8[..32] = "moli",
    binary: u8[..4096] = "",
    cache: u8[..4096] = "",
    version: u8[..65] = "",
    checksum: u8[..64] = "",
    proxy: u8[..270] = "",
    download: bool = true,
    timeout_sec: i64 = 120,
    tabs: i64 = 4,
}

fn search_engine(input: acl::Scanner&, target: Headless&, name: acl::Token) -> bool {
    var text: u8[>..] = [];
    if !acl::string_value(name, text) || text.len == 0 || text.len > 64 || !clean(text) ||
       target.engines.len >= target.engines.cap { return false; }
    for prior in target.engines { if prior.name[..] == text[..] { return false; } }
    var engine = SearchEngine { .. };
    let provider = web::lower(trim(text[..]));
    let tavily = provider[..] == "tavily";
    let native = web::native_engine(provider);
    var settings = web::ApiSettings { .. };
    if native {
        for prior in target.engines { if prior.name[..] == provider[..] { return false; } }
        engine.name.append(provider);
    } else { engine.name.append(text); }
    loop {
        let key = acl::next(input);
        if key.tag == '}' { break; }
        if key.tag == ',' { continue; }
        if key.tag != 'w' || acl::next(input).tag != '=' { return false; }
        var arg: u8[>..] = [];
        if native && (key.raw == "api_key" || key.raw == "apiKey" || (tavily && key.raw == "project") || key.raw == "endpoint") {
            if !acl::scalar(input, true, arg) || !web::provider_header(arg) { return false; }
            let field = trim(arg[..]);
            if key.raw == "endpoint" {
                if field.len == 0 || field.len > 2048 || settings.endpoint.len > 0 { return false; }
                settings.endpoint.append(field);
            } else if key.raw == "project" {
                if field.len > 256 || settings.project.len > 0 { return false; }
                settings.project.append(field);
            } else {
                if field.len > 2048 || settings.key.len > 0 { return false; }
                settings.key.append(field);
            }
            continue;
        }
        let known = key.raw == "enabled" || key.raw == "weight" || key.raw == "timeout";
        if !acl::scalar(input, known, arg) { return false; }
        if key.raw == "enabled" {
            if arg[..] != "true" && arg[..] != "false" { return false; }
            engine.enabled = arg[..] == "true";
        } else if key.raw == "weight" {
            let weight, valid = fmt::parse_f64(arg);
            if !valid || !is_finite(weight) { return false; }
            engine.weight = weight;
        } else if key.raw == "timeout" {
            let n, ok = parse_int(arg);
            if !ok || n < 0 { return false; }
            engine.timeout_sec = clamp(n, 1, 60);
        }
    }
    if tavily { target.tavily = settings; }
    else if provider[..] == "aster" { target.gateway = settings; }
    else if provider[..] == "aliyun" { target.aliyun = settings; }
    else if provider[..] == "tencent" { target.tencent = settings; }
    else if provider[..] == "deepseek" { target.deepseek = settings; }
    else if provider[..] == "doubao" { target.doubao = settings; }
    else if provider[..] == "tinyfish" { target.tinyfish = settings; }
    else if provider[..] == "firecrawl" { target.firecrawl = settings; }
    else if provider[..] == "bocha" { target.bocha = settings; }
    else if native { target.anysearch = settings; }
    target.engines.push(engine);
    return true;
}

// Count distinct public tiers preceding the API tier. Missing tiers follow in default order.
fn cascade_order(input: acl::Scanner&, target: Headless&) -> bool {
    if acl::next(input).tag != '[' { return false; }
    var http_seen = false;
    var browser_seen = false;
    var api_seen = false;
    target.api_slot = 0;
    target.browser_first = false;
    loop {
        let entry = acl::next(input);
        if entry.tag == ']' { return true; }
        if entry.tag == ',' { continue; }
        var name: u8[>..] = [];
        if !acl::string_value(entry, name) { return false; }
        if name[..] == "api" { api_seen = true; continue; }
        if name[..] != "http" && name[..] != "headless" { return false; }
        let browser = name[..] == "headless";
        if (browser && browser_seen) || (!browser && http_seen) { continue; }
        if !browser_seen && !http_seen { target.browser_first = browser; }
        if !api_seen { target.api_slot++; }
        if browser { browser_seen = true; } else { http_seen = true; }
    }
}

// Core maps one threshold to both consecutive errors and empty replies.
// Cap seconds before multiplying to avoid overflow in the millisecond clock.
fn search_health(input: acl::Scanner&, target: Headless&) -> bool {
    loop {
        let key = acl::next(input);
        if key.tag == '}' { return true; }
        if key.tag == ',' { continue; }
        if key.tag != 'w' || acl::next(input).tag != '=' { return false; }
        let threshold = key.raw == "max_failures" || key.raw == "maxFailures";
        if !threshold && key.raw != "suspend_seconds" && key.raw != "suspendSeconds" {
            var ignored: u8[>..] = [];
            if !acl::scalar(input, false, ignored) { return false; }
            continue;
        }
        let value = acl::next(input);
        if value.tag != 'w' || value.raw.len == 0 { return false; }
        for c in value.raw { if c < '0' || c > '9' { return false; } }
        let n, ok = parse_int(value.raw);
        if !ok || n < 0 { return false; }
        if threshold {
            if n > 4294967295 { return false; }
            target.max_failures = max(1, n);
        } else { target.suspend_ms = min(86400, n) * 1000; }
    }
}

// Only the trusted host may supply an executable, release pin or cache.
recursive fn search_options(input: acl::Scanner&, target: Headless&, nested: bool = false) -> bool {
    if !nested { target.search_sec = 20; }
    loop {
        let key = acl::next(input);
        if key.tag == '}' {
            if !nested {
                sort(target.engines[..]) { a,b =>
                    a.weight > b.weight || (a.weight == b.weight && compare(a.name[..], b.name[..]) < 0)
                }
            }
            return true;
        }
        if key.tag == ',' { continue; }
        if key.tag != 'w' { return false; }
        var op = acl::next(input);
        if op.tag == 's' {
            if !nested && key.raw == "engine" {
                if acl::next(input).tag != '{' || !search_engine(input, target, op) { return false; }
                continue;
            }
            op = acl::next(input);
        }
        if !nested && (key.raw == "cascade_order" || key.raw == "cascadeOrder") {
            if op.tag != '=' || !cascade_order(input, target) { return false; }
            continue;
        }
        if op.tag == '{' {
            if !nested && key.raw == "engine" {
                loop {
                    let engine = acl::next(input);
                    if engine.tag == '}' { break; }
                    if engine.tag == ',' { continue; }
                    if acl::next(input).tag != '{' || !search_engine(input, target, engine) { return false; }
                }
            } else if !nested && key.raw == "health" {
                if !search_health(input, target) { return false; }
            } else if !nested && key.raw == "headless" {
                if !search_options(input, target, true) { return false; }
            } else if !acl::group(input, '{') { return false; }
            continue;
        }
        var arg: u8[>..] = [];
        if op.tag != '=' || !acl::scalar(input, nested || key.raw == "timeout", arg) { return false; }
        if !nested {
            if key.raw == "timeout" {
                let seconds, ok = parse_int(arg);
                if !ok || seconds < 0 { return false; }
                target.search_sec = clamp(seconds, 1, 60);
            }
            continue;
        }
        let name = key.raw;
        if !clean(arg) { return false; }
        if name == "backend" {
            if arg.len == 0 || arg.len > 32 { return false; }
            target.backend.clear(); target.backend.append(arg);
        } else if name == "browser_path" || name == "browserPath" || name == "chromePath" || name == "lightpandaPath" || name == "obscuraPath" || name == "playwrightPath" {
            if !path::is_abs(arg) || arg.len > 4096 { return false; }
            target.binary.clear(); target.binary.append(arg);
        } else if name == "moli_cache_dir" || name == "moliCacheDir" {
            if !path::is_abs(arg) || arg.len > 4096 { return false; }
            target.cache.clear(); target.cache.append(arg);
        } else if name == "moli_version" || name == "moliVersion" {
            if arg.len > 65 || arg.len == 0 { return false; }
            target.version.clear(); target.version.append(arg);
        } else if name == "moli_sha256" || name == "moliSha256" {
            if arg.len != 64 { return false; }
            target.checksum.clear(); target.checksum.append(arg);
        } else if name == "auto_download_moli" || name == "autoDownloadMoli" {
            if arg[..] != "true" && arg[..] != "false" { return false; }
            target.download = arg[..] == "true";
        } else if name == "proxy_url" || name == "proxyUrl" {
            if arg.len > 270 || arg.len == 0 { return false; }
            target.proxy.clear(); target.proxy.append(arg);
        } else if name == "moli_download_timeout_secs" || name == "moliDownloadTimeoutSecs" || name == "max_tabs" || name == "maxTabs" {
            let n, ok = parse_int(arg);
            if !ok || n < 0 { return false; }
            if name == "max_tabs" || name == "maxTabs" { target.tabs = max(1, n); }
            else { target.timeout_sec = clamp(n, 1, 600); }
        }
    }
}
