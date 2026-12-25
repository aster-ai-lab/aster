// Anonymous search engines return bounded, untrusted data. No page in the
// result list is fetched automatically.
namespace web;
import std;
import os;
import sync;
import json;
import crypto;
import url;
import text.unicode;
import .markup;
import .fetch;
import .result_html;
import .window;
import .engine_run;
import .tavily;
import aster_moli.runtime;

root struct Hits {
    body: u8[>..] = [],
    seen: u8[>..] = [],
    sources: u8[>..] = [],
    count: i64 = 0,
    limit: i64,
    plain: bool,
    full_bytes: i64 = 0,
}

fn add(hits: Hits&, name: const u8[:], raw_link: const u8[:], title: const u8[:], content: const u8[:],
       full: const u8[:] = "", rank_score: f64 = -1.0, lost: i64 = 0, identity: const u8[:] = "") {
    let link = source_url(raw_link);
    if hits.count >= hits.limit || link.len == 0 || trim(title).len == 0 || link.len > 2048 { return; }
    // Baidu represents unrelated destinations with the same /link path.
    // Keep the redirect identity inside the engine-to-ranker packet only.
    var redirect: u8[>..] = [];
    if name == "Baidu" && baidu_redirect(link) {
        let target, _, _ = split_once(raw_link, '#');
        if contains(target, '?') { crypto::sha256_hex(target, redirect); }
    }
    let address = str("\n", link[..], "\t", redirect[..], identity, "\n");
    if find(hits.seen[..], address[..]) >= 0 { return; }
    let heading = clean_urls(trim(title));
    let subtitle = clean_urls(trim(content));
    let label = unicode::truncate_utf8(heading, 2048);
    let description = unicode::truncate_utf8(subtitle, 4096);
    var discarded = heading.len - label.len + subtitle.len - description.len + lost;
    var row: u8[>..] = [];
    if hits.plain {
        format(row, hits.count + 1, ". ", label, "\n   ", link[..], "\n   ", description, "\n   ", name, "\n");
    } else {
        if hits.count > 0 { row.push(','); }
        row.append("{\"title\":");
        json::format_string(row, label);
        row.append(",\"url\":");
        json::format_string(row, link);
        if redirect.len > 0 { format(row, ",\"_redirect\":\"", redirect[..], "\""); }
        row.append(",\"content\":");
        json::format_string(row, description);
        if hits.full_bytes > 0 && full.len > 0 {
            let safe = clean_urls(full);
            let text = unicode::truncate_utf8(safe, hits.full_bytes);
            discarded += safe.len - text.len;
            if trim(text).len > 0 { row.append(",\"full_text\":"); json::format_string(row, text); }
        }
        row.append(",\"engines\":[");
        // A configured zero weight still produces a ranked row and a JSON engine list.
        let ranked = rank_score >= 0.0;
        if ranked { row.append(name); } else { json::format_string(row, name); }
        let score = if ranked { rank_score } else { (hits.limit - hits.count) as f64 };
        format(row, "],\"score\":", score, ",\"published_date\":null,\"discarded_chars\":", discarded, "}");
    }
    if hits.body.len + row.len + 2 > 98304 { return; }
    hits.body.append(row[..]);
    hits.seen.append(address[..]);
    if hits.count > 0 { hits.sources.push(','); }
    json::format_string(hits.sources, link);
    hits.count++;
}

fn wiki_results(body: const u8[:], hits: Hits&) -> bool {
    var nodes: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let packet, err = json::parse(body, nodes, buf);
    if err.len > 0 { return false; }
    let rows = json::member(json::member(packet, "query"), "search");
    guard rows else { return false; }
    json::each(rows) { row =>
        let title, ok = json::as_string(json::member(row, "title"));
        let snippet, found = json::as_string(json::member(row, "snippet"));
        if ok && found && title.len < 2048 {
            var link = str("https://en.wikipedia.org/wiki/");
            // Keep article parentheses literal. Encode path separators, query
            // and fragment delimiters and any existing percent signs once.
            var start = 0;
            for c, i in title {
                if c != ' ' && c != '(' && c != ')' { continue; }
                url::percent_encode(title[start..i], link);
                link.push(if c == ' ' { '_' } else { c });
                start = i + 1;
            }
            url::percent_encode(title[start..], link);
            var text: u8[>..] = [];
            extract(snippet, false, false, text);
            add(hits, "Wikipedia", link, title, text);
        }
    }
    return true;
}

fn rss_text(item: const u8[:], tag: const u8[:]) -> u8[>..] {
    let raw = section(item, str("<", tag, ">")[..], str("</", tag, ">")[..]);
    var out: u8[>..] = [];
    if starts_with(raw, "<![CDATA[") && ends_with(raw, "]]>") && raw.len >= 12 { out.append(raw[9..raw.len - 3]); }
    else { entities(raw, out); }
    return out;
}

fn rss_results(raw: const u8[:], hits: Hits&) -> bool {
    if find(raw, "<rss") == -1 || find(raw, "</channel>") == -1 { return false; }
    var start = 0;
    while hits.count < hits.limit {
        let offset = find(raw[start..], "<item>");
        if offset < 0 { break; }
        start += offset + 6;
        let end = find(raw[start..], "</item>");
        if end < 0 { return false; }
        let item = raw[start..start + end];
        start += end + 7;
        if item.len > 65536 { continue; }
        let heading = rss_text(item, "title");
        let link = rss_text(item, "link");
        let description = rss_text(item, "description");
        var text: u8[>..] = [];
        extract(description, false, false, text);
        var full: u8[>..] = [];
        if hits.full_bytes > 0 { extract(rss_text(item, "content:encoded"), false, false, full); }
        add(hits, "Bing", trim(link[..]), heading, text, full);
    }
    return true;
}

fn browser_engine(name: const u8[:]) -> bool {
    return name == "g" || name == "baidu" || name == "bing_browser" || name == "brave_browser";
}

fn engine_allowed(name: const u8[:]) -> bool {
    return native_engine(name) || name == "bing" || name == "bing_cn" || name == "wiki" || name == "360" || name == "so360" ||
        name == "ddg" || name == "brave" || name == "sogou" || browser_engine(name);
}

fn engine_label(name: const u8[:]) -> const u8[:] {
    if name == "tavily" { return "Tavily"; }
    if name == "anysearch" { return "AnySearch"; }
    if name == "aster" { return "Aster"; }
    if name == "aliyun" { return "Alibaba Cloud IQS"; }
    if name == "tencent" { return "Tencent Cloud Search"; }
    if name == "deepseek" { return "DeepSeek Search"; }
    if name == "doubao" { return "Doubao Search"; }
    if name == "tinyfish" { return "TinyFish"; }
    if name == "firecrawl" { return "Firecrawl"; }
    if name == "bocha" { return "Bocha"; }
    if name == "g" { return "Google"; }
    if name == "baidu" { return "Baidu"; }
    if name == "bing" || name == "bing_browser" { return "Bing"; }
    if name == "bing_cn" { return "Bing China"; }
    if name == "wiki" { return "Wikipedia"; }
    if name == "ddg" { return "DuckDuckGo"; }
    if name == "brave" || name == "brave_browser" { return "Brave"; }
    if name == "sogou" { return "Sogou"; }
    if name == "so360" || name == "360" { return "360 Search"; }
    return "";
}

root struct SearchLog {
    selected: u8[>..] = [],
    outcomes: u8[>..] = [],
    failures: u8[>..] = [],
    note: u8[>..] = [],
    answered: bool = false,
    health: Health = Health { .. },
    successful: i64 = 0,
    empty: i64 = 0,
    failed: i64 = 0,
    blocked: i64 = 0,
    timed_out: i64 = 0,
}

fn outcome(log: SearchLog&, engine: const u8[:], code: i64, valid: bool, count: i64, elapsed: i64, retry_ms: i64 = -1, observed: i64 = 0) {
    let label = engine_label(engine);
    if label.len == 0 { return; }
    let provider = if engine == "deepseek" { "\"deepseek\"" } else if engine == "doubao" { "\"doubao\"" } else if engine == "aliyun" { "\"aliyun\"" } else if engine == "tencent" { "\"tencent\"" } else if engine == "tinyfish" { "\"tinyfish\"" } else if engine == "firecrawl" { "\"firecrawl\"" } else if engine == "bocha" { "\"bocha\"" } else if engine == "aster" { "\"aster\"" } else if engine == "anysearch" { "\"anysearch\"" } else if engine == "tavily" { "\"tavily\"" } else { "null" };
    let reason = if native_engine(engine) { provider_failure(code) } else { failure_kind(code) };
    let status = if (observed >= 200 && observed < 300) || ((engine == "aster" || engine == "bocha" || engine == "firecrawl" || engine == "tinyfish" || engine == "aliyun" || engine == "tencent" || engine == "deepseek" || engine == "doubao") && observed >= 400 && observed < 600) { observed } else { code };
    let retry = if retry_ms >= 0 { str((retry_ms + 999) / 1000) } else { str("null") };
    let kind = if code == -7 { "circuit_open" } else if valid { if count > 0 { "success" } else { "empty" } } else if code == -4 { "timeout" } else { "failure" };
    if log.outcomes.len > 0 { log.outcomes.push(','); }
    format(log.outcomes, "{\"engine\":\"", label, "\",\"shortcut\":\"", engine, "\",\"provider\":", provider, ",\"kind\":\"",
        kind, "\",\"result_count\":", count, ",\"duration_ms\":", elapsed, ",\"http_status\":", status_json(status)[..],
        ",\"retry_after_seconds\":", retry[..], ",\"failure_kind\":");
    if valid {
        log.answered = true;
        if count > 0 { log.successful++; } else { log.empty++; }
        log.outcomes.append("null}");
        return;
    }
    if code == -7 { log.blocked++; } else if code == -4 { log.timed_out++; } else { log.failed++; }
    json::format_string(log.outcomes, reason);
    log.outcomes.push('}');
    if log.failures.len > 0 { log.failures.push(','); }
    format(log.failures, "{\"engine\":\"", label, "\",\"provider\":", provider, ",\"kind\":\"", reason,
        "\",\"transient\":", transitory(reason) || reason == "provider_transport" || reason == "provider_unavailable" || reason == "provider_rate_limited", ",\"retry_after_seconds\":", retry[..], ",\"http_status\":", status_json(status)[..], "}");
    format(log.note, "\n  - ", label, ": ", reason);
    if status > 0 { format(log.note, " (HTTP ", status, ")"); }
}

fn search_metadata(log: const SearchLog&, hits: const Hits&, explicit: bool, cancelled: bool, details: u8[>..]&, configured: bool = false) -> bool {
    let h = log.health;
    let met = deficit(h, hits.limit) == 0;
    let ok = !cancelled && log.answered && hits.count > 0;
    let status = if !ok { "failed" } else if !met || log.failures.len > 0 { "partial" } else { "complete" };
    format(details, "{\"status\":\"", status, "\",\"engine_selection_source\":\"", if configured { "config" } else if explicit { "request" } else { "builtin_default" },
        "\",\"selected_engines\":[", log.selected[..], "],\"engine_outcomes\":[", log.outcomes[..],
        "],\"engine_failures\":[", log.failures[..], "],\"source_anchors\":[", hits.sources[..],
        "],\"retrieval_health\":{\"usable_result_count\":", h.usable, ",\"invalid_result_count\":0,\"unique_host_count\":", h.hosts,
        ",\"contributing_engine_count\":", h.engines, ",\"consensus_result_count\":", h.consensus,
        ",\"attempted_engine_count\":", log.successful + log.empty + log.failed + log.timed_out + log.blocked,
        ",\"successful_engine_count\":", log.successful, ",\"empty_engine_count\":", log.empty, ",\"failed_engine_count\":", log.failed,
        ",\"timed_out_engine_count\":", log.timed_out, ",\"rejected_engine_count\":0,\"circuit_open_engine_count\":", log.blocked, "}",
        ",\"retrieval_requirements\":{\"min_usable_results\":", min(5, hits.limit), ",\"min_unique_hosts\":", min(3, hits.limit),
        ",\"min_contributing_engines\":", min(2, hits.limit), ",\"min_consensus_results\":0},\"retrieval_requirements_met\":", met,
        ",\"available_result_count\":", h.usable, ",\"discarded_items\":", max(0, h.usable - hits.count),
        ",\"output_limited\":", hits.count < h.usable, ",\"returned_result_count\":", hits.count, ",\"requested_limit\":", hits.limit,
        ",\"output_format\":\"", if hits.plain { "text" } else { "json" }, "\"}");
    return ok;
}

// Only this representation may reach the engine workers, including browser and proxy paths.
fn encode_search(query: const u8[:], encoded: u8[>..]&) -> bool {
    if query.len == 0 || query.len > 1024 { return false; }
    let safe = search_query(query);
    if safe.len == 0 { return false; }
    url::percent_encode(safe, encoded);
    return encoded.len <= 1800;
}

fn search(query: const u8[:], engines: const u8[:], plain: bool, limit: i64, timeout: i64, token: sync::CancelToken,
          out: u8[>..]&, details: u8[>..]&, proxy: const u8[:] = "", full_bytes: i64 = 0, options: moli::Options = moli::Options { auto_download_moli: false, .. },
          browser_proxy: const u8[:] = "", tabs: i64 = 4, tuning: SearchTuning = SearchTuning { .. }, setup_ms: i64 = 0, api: ApiSettings = ApiSettings { .. }, anysearch: ApiSettings = ApiSettings { .. }, gateway: ApiSettings = ApiSettings { .. }, bocha: ApiSettings = ApiSettings { .. }, firecrawl: ApiSettings = ApiSettings { .. }, tinyfish: ApiSettings = ApiSettings { .. },
          aliyun: ApiSettings = ApiSettings { .. }, tencent: ApiSettings = ApiSettings { .. },
          deepseek: ApiSettings = ApiSettings { .. }, doubao: ApiSettings = ApiSettings { .. }) -> bool {
    if limit < 1 || limit > 50 || timeout < 1 || timeout > 60000 || query.len == 0 || query.len > 1024 { return false; }
    var encoded: u8[>..] = [];
    if !encode_search(query, encoded) { return false; }
    var hits = Hits { limit: limit, plain: plain, full_bytes: full_bytes, .. };
    let started = clock_ns();
    let plan = if engines.len == 0 { "bing wiki" } else { engines };
    var log = SearchLog { .. };
    for engine in split(plan, ' ') {
        if engine.len == 0 { continue; }
        if !engine_allowed(engine) || (browser_engine(engine) && setup_ms <= 0) { return false; }
        if log.selected.len > 0 { log.selected.push(','); }
        json::format_string(log.selected, engine);
    }
    if tuning.selected.len > 0 {
        log.selected.clear();
        log.selected.append(tuning.selected);
    }
    gather(plan, encoded, started + timeout * 1000000, token, proxy, log, hits, options, browser_proxy, tabs, tuning, setup_ms, api, anysearch, gateway, bocha, firecrawl, tinyfish, aliyun, tencent, deepseek, doubao, search_query(query)[..]);
    let cancelled = sync::cancel_token_is_canceled(token);
    if !search_metadata(log, hits, engines.len > 0, cancelled, details, tuning.configured) {
        if cancelled { out.append("Search cancelled."); }
        else { format(out, "No usable search results. Engine errors:", log.note[..]); }
        return false;
    }
    if plain { out.append(hits.body[..]); if hits.count == 0 { out.append("No matching results."); } }
    else { format(out, "[", hits.body[..], "]"); }
    return true;
}
