namespace webtool;
import std;
import aster_web.circuit;
import json;
import sync;
import aster_web;
import aster_moli.runtime;
import aster_moli.manifest;
import .config;
import .value;
import .policy;

fn fetch(args: json::Node?, cancel: sync::CancelToken, out: u8[>..]&, details: u8[>..]&) -> bool {
    let target = value::text(args, "url");
    let style = value::text(args, "format");
    let offset = value::number(args, "offset");
    let limit = value::number(args, "max_chars", 50000);
    let seconds = value::number(args, "timeout", 30);
    let body, set = json::as_bool(json::member(args, "body_only"));
    if (style.len > 0 && style != "markdown" && style != "html" && style != "text") ||
        offset < 0 || offset > web::MAX_PAGE || limit < 1 || limit > 100000 || seconds < 1 || seconds > 120 || !web::public_url(target) {
        out.append("Invalid web fetch request. Use a public HTTP(S) URL without embedded credentials or fragments.");
        return false;
    }
    var raw: u8[>..] = [];
    let status = web::get(target, seconds * 1000, cancel, raw);
    if status != 200 {
        let kind = if sync::cancel_token_is_canceled(cancel) { "cancelled" } else { web::failure_kind(status) };
        format(details, "{\"status\":\"failed\",\"failure_kind\":\"", kind, "\",\"http_status\":", web::status_json(status)[..],
            ",\"transient\":", web::transitory(kind), "}");
        if status >= 300 && status < 400 { format(out, "Web fetch failed with HTTP ", status, ". Redirects require a separate approved request."); }
        else if status > 0 { format(out, "Web fetch failed with HTTP ", status, " (", kind, ")."); }
        else if status == -5 { out.append("Expected UTF-8 content, received binary data."); }
        else { format(out, "Web fetch failed (", kind, ")."); }
        return false;
    }
    var data: u8[>..] = [];
    let probe = web::lower(trim(raw[..])[..min(1024, trim(raw[..]).len)]);
    if style == "html" || (!starts_with(probe[..], "<") && find(probe[..], "<html") < 0) { data.append(raw[..]); }
    else { web::extract(raw, style != "text", !set || body, data); }
    let size = web::window(trim(data[..]), offset, limit, out);
    let returned = min(limit, max(0, size - offset));
    let more = offset + returned < size;
    let next = if more { str(offset + returned) } else { str("null") };
    format(details, "{\"source_anchors\":[", value::quoted(web::source_url(target))[..], "],\"range\":{\"offset\":", offset,
        ",\"requested_max_chars\":", limit, ",\"applied_max_chars\":", limit, ",\"returned_chars\":", returned,
        ",\"total_chars\":", size, ",\"discarded_chars\":", size - returned, ",\"next_offset\":", next[..],
        ",\"eof\":", !more, ",\"limit_clamped\":false}}");
    if offset + limit < size { format(out, "\n[More content at offset ", offset + limit, " of ", size, " characters]"); }
    if out.len == 0 { out.append("No text at the requested offset."); }
    return true;
}

fn choose_engine(raw: const u8[:], plan: u8[>..]&) -> bool {
    if raw.len > 128 { return false; }
    let name = web::lower(trim(raw));
    let normalized = if name[..] == "duckduckgo" { "ddg" } else if name[..] == "wikipedia" { "wiki" }
        else if name[..] == "so360" { "360" } else if name[..] == "google" { "g" } else { name[..] };
    if !web::engine_allowed(normalized) { return false; }
    for previous in split(plan[..], ' ') {
        if previous == normalized { return true; }
    }
    if plan.len > 0 { plan.push(' '); }
    plan.append(normalized);
    return true;
}

fn search_plan(engines: json::Node?, plan: u8[>..]&) -> bool {
    if !engines { return true; }
    if value::is_array(engines) {
        json::each(engines) { entry =>
            let name, ok = json::as_string(entry);
            if !ok || !choose_engine(name, plan) { return false; }
        }
    } else {
        let names, ok = json::as_string(engines);
        if !ok || names.len > 1024 { return false; }
        for name in split(names, ',') {
            if trim(name).len == 0 { continue; }
            if !choose_engine(name, plan) { return false; }
        }
    }
    return plan.len != 0;
}

fn needs_browser(plan: const u8[:]) -> bool {
    for engine in split(plan, ' ') {
        if web::browser_engine(engine) { return true; }
    }
    return false;
}

fn resolve_search(engines: json::Node?, host: const config::Headless&, plan: u8[>..]&, tuning: web::SearchTuning&) -> bool {
    tuning = web::SearchTuning { browser_first: host.browser_first, api_slot: host.api_slot, .. };
    var disabled: bool[21] = [false; 21];
    var selected: u8[>..] = [];
    tuning.configured = !engines && host.engines.len > 0;
    for option in host.engines {
        var key: u8[>..] = [];
        if !choose_engine(option.name, key) {
            if tuning.configured && option.enabled { return false; }
            continue;
        }
        let source = web::source_index(key);
        if !option.enabled { disabled[source] = true; }
        if option.weight >= 0.0 { tuning.weights[source] = option.weight; }
        tuning.seconds[source] = option.timeout_sec;
        if tuning.configured && option.enabled && !choose_engine(key, selected) { return false; }
    }
    if !tuning.configured && !search_plan(engines, selected) { return false; }
    if !engines && !tuning.configured { return true; }
    // Record the selection before filtering. A disabled source must never
    // start a browser, request consent, or fall back to the default plan.
    for engine in split(selected[..], ' ') {
        if engine.len == 0 { continue; }
        if tuning.selected.len > 0 { tuning.selected.push(','); }
        format(tuning.selected, "\"", engine, "\"");
        if !disabled[web::source_index(engine)] && !choose_engine(engine, plan) { return false; }
    }
    return plan.len > 0;
}

fn browser_request(args: json::Node?, host: config::Headless = config::Headless { .. }) -> bool {
    var plan: u8[>..] = [];
    var tuning = web::SearchTuning { .. };
    return resolve_search(json::member(args, "engines"), host, plan, tuning) && needs_browser(plan);
}

// Schema failures are visible to the script before the search tool runs.
// Do not echo arbitrary string or structured inputs into model-visible errors.
fn check_option(args: json::Node?, field: const u8[:], low: i64, high: i64, errors: u8[>..]&) {
    let option = json::member(args, field);
    guard option else { return; }
    let n, integer = json::as_i64(option);
    let decision = policy::search_number(integer, n, low, high);
    if decision == 0 { return; }
    if errors.len != 0 { errors.append("; "); }
    format(errors, "/", field, ": ");
    if decision == -1 { format(errors, n, " is less than the minimum of ", low); }
    else if decision == 1 { format(errors, n, " is greater than the maximum of ", high); }
    else {
        match option.val {
            Str => { errors.append("<string>"); },
            Arr => { errors.append("<array>"); },
            Obj => { errors.append("<object>"); },
            _ => { value::write(errors, option); },
        }
        errors.append(" is not of type \"integer\"");
    }
}

fn search_budget(args: json::Node?, out: u8[>..]&) -> bool {
    var errors: u8[>..] = [];
    check_option(args, "limit", 1, 50, errors);
    check_option(args, "timeout", 1, 60, errors);
    check_option(args, "full_text_bytes", 512, 32768, errors);
    if errors.len == 0 { return true; }
    format(out, "Invalid arguments for tool 'web_search': ", errors[..], " [permanent - change the arguments before retrying]");
    return false;
}

fn search(args: json::Node?, cancel: sync::CancelToken, out: u8[>..]&, details: u8[>..]&, host: config::Headless = config::Headless { .. }, circuit: breaker::Scope = breaker::Scope { .. }) -> bool {
    if !value::fields(args, " query engines limit timeout proxy format full_text_bytes ") {
        out.append("Unknown web_search option. Use engines (plural) for search engines.");
        return false;
    }
    let raw, present = json::as_string(json::member(args, "query"));
    if !present { out.append("query parameter is required"); return false; }
    let query = trim(raw);
    if query.len == 0 { out.append("query must not be empty"); return false; }
    if query.len > 1024 || !config::clean(query) {
        out.append("Invalid or unsupported search options"); return false;
    }
    if web::search_query(query).len == 0 {
        out.append("query must not be empty after URL sanitization"); return false;
    }
    let style = value::text(args, "format");
    let limit = value::number(args, "limit", 10);
    let seconds = value::number(args, "timeout", host.search_sec);
    let full = value::number(args, "full_text_bytes");
    if json::member(args, "full_text_bytes") && (full < 512 || full > 32768) {
        out.append("full_text_bytes must be an integer between 512 and 32768");
        return false;
    }
    let proxy = trim(value::text(args, "proxy"));
    var endpoint = search_proxy::Endpoint { .. };
    if json::member(args, "proxy") && !search_proxy::parse(proxy, endpoint) {
        out.append("proxy must include a supported scheme, host, and port");
        return false;
    }
    if limit < 1 || limit > 50 || seconds < 1 || seconds > 60 ||
       (style.len != 0 && style != "json" && style != "text") {
        out.append("Invalid or unsupported search options"); return false;
    }
    let engines = json::member(args, "engines");
    var plan: u8[>..] = [];
    var tuning = web::SearchTuning { .. };
    if !resolve_search(engines, host, plan, tuning) {
        format(details, "{\"status\":\"failed\",\"engine_selection_source\":\"", if tuning.configured { "config" } else { "request" },
               "\",\"engine_failures\":[],\"selected_engines\":[", tuning.selected[..], "]}");
        if tuning.configured || tuning.selected.len > 0 {
            out.append("No valid search engines enabled in configuration.");
            return false;
        }
        out.append("Invalid engine selection. Specify supported engines as a list or comma-separated string.");
        return false;
    }
    let options = moli::Options { browser_path: host.binary[..], moli_cache_dir: host.cache[..],
        moli_version: if host.version.len > 0 { host.version[..] } else { moli::VERSION },
        moli_sha256: host.checksum[..], auto_download_moli: host.download };
    let browser_proxy = if proxy.len > 0 { proxy } else { host.proxy[..] };
    if needs_browser(plan) {
        if host.backend[..] != "moli" {
            out.append("The configured browser backend is not available for Moli search.");
            return false;
        }
        var parsed = search_proxy::Endpoint { .. };
        if browser_proxy.len > 0 && (!search_proxy::parse(browser_proxy, parsed) ||
           (!starts_with(browser_proxy, "http://") && !starts_with(browser_proxy, "socks5://"))) {
            out.append("Browser search needs an explicit HTTP or SOCKS5 proxy scheme.");
            return false;
        }
    }
    tuning.circuit = circuit;
    if !web::search(query, plan, style == "text", limit, seconds * 1000, cancel, out, details, proxy, full, options, browser_proxy, host.tabs, tuning, host.timeout_sec * 1000, host.tavily, host.anysearch, host.gateway, host.bocha, host.firecrawl, host.tinyfish, host.aliyun, host.tencent, host.deepseek, host.doubao) {
        if out.len == 0 { out.append("No requested search engine responded successfully."); }
        return false;
    }
    return true;
}
