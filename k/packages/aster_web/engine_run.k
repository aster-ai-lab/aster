namespace web;
import std;
import math;
import os;
import sync;
import json;
import channel;
import .search;
import aster_moli.render;
import aster_moli.runtime;
import .fetch;
import .result_html;
import .window;
import .circuit;
import .deadline;
import .tavily;

struct Attempt {
    ticket: i64,
    engine: u8[..16],
    thread: i64,
    box: channel::ByteChannel,
}

fn endpoint(engine: const u8[:], term: const u8[:], limit: i64) -> u8[>..] {
    if engine == "g" { return str("https://www.google.com/search?q=", term); }
    if engine == "baidu" { return str("https://www.baidu.com/s?wd=", term); }
    if engine == "bing_browser" { return str("https://www.bing.com/search?q=", term); }
    if engine == "wiki" {
        return str("https://en.wikipedia.org/w/api.php?action=query&list=search&srsearch=", term, "&format=json&srlimit=", limit);
    }
    if engine == "ddg" { return str("https://html.duckduckgo.com/html/?q=", term); }
    if engine == "brave" || engine == "brave_browser" { return str("https://search.brave.com/search?q=", term); }
    if engine == "so360" || engine == "360" { return str("https://www.so.com/s?q=", term); }
    if engine == "sogou" { return str("https://www.sogou.com/web?query=", term); }
    if engine == "bing" || engine == "bing_cn" {
        return str("https://www.bing.com/search?q=", term, "&format=rss", if engine == "bing_cn" { "&setlang=zh-CN&mkt=zh-CN" } else { "" });
    }
    return str("");
}

fn is_bing_rss(raw: const u8[:]) -> bool {
    return starts_with(trim(raw), "<?xml") || find(raw, "<rss") >= 0;
}

thread_fn query_engine(engine: u8[], term: u8[], deadline: i64, token: sync::CancelToken,
                       proxy: u8[], browser: u8[], limit: i64, full_bytes: i64, box: channel::ByteChannel) {
    let begin = clock_ns();
    let remaining = (deadline - begin) / 1000000;
    var raw: u8[>..] = [];
    let address = endpoint(engine, term, limit);
    let rendered = browser_engine(engine);
    var code: i64 = -4;
    var delay: i64 = -1;
    if remaining > 0 && rendered {
        // Google result headings are already present at DOMContentLoaded.
        // Waiting for all subresources can exhaust the search deadline.
        let wait = if engine[..] == "g" { "domcontentloaded" } else { "load" };
        let request = moli::Request { address: address[..], timeout_ms: remaining, wait: wait, proxy: proxy[..], .. };
        if moli::render_resolved(browser, request, token, raw) { code = 200; }
        else if clock_ns() < deadline { code = -6; }
    } else if remaining > 0 { code = get_with_delay(address, remaining, token, raw, proxy, delay, true); }
    code = engine_status(code, (clock_ns() - begin) / 1000000, remaining, sync::cancel_token_is_canceled(token));
    var hits = Hits { limit: limit, plain: false, full_bytes: full_bytes, .. };
    let observed = if !rendered && code >= 200 && code < 300 { code } else { 0 };
    var blocked = false;
    let valid = if !read_search_body(code, true) { false } else if engine == "wiki" { wiki_results(raw, hits) }
        else if engine == "bing" || engine == "bing_cn" { if is_bing_rss(raw) { rss_results(raw, hits) } else { checked_html(engine, raw, hits, blocked) } }
        else { checked_html(engine, raw, hits, blocked) };
    if blocked { code = -8; }
    else if !valid && observed != 0 { code = -3; }
    // Only structured, sanitized rows can leave an engine worker.
    // Moli reports rendered HTML but does not expose an HTTP status.
    if rendered && code == 200 { code = if valid { 0 } else { -3 }; }
    send_results(box, code, delay, valid, hits, (clock_ns() - begin) / 1000000, observed);
}

fn send_results(box: channel::ByteChannel, code: i64, delay: i64, valid: bool, hits: const Hits&, elapsed: i64, observed: i64 = 0) {
    let packet = str("{\"code\":", code, ",\"observed\":", observed, ",\"retry_ms\":", delay, ",\"valid\":", valid, ",\"count\":", hits.count,
                     ",\"elapsed\":", elapsed, ",\"rows\":[", hits.body[..], "]}");
    if channel::try_send(box, packet) != 1 { channel::close(box); }
}

fn merge_rows(r: Ranking&, source: i64, rows: json::Node?) -> i64 {
    guard rows else { return 0; }
    var position = 1;
    json::each(rows) { row =>
        let link, _ = json::as_string(json::member(row, "url"));
        let title, _ = json::as_string(json::member(row, "title"));
        let snippet, _ = json::as_string(json::member(row, "content"));
        let full, _ = json::as_string(json::member(row, "full_text"));
        let discarded, _ = json::as_i64(json::member(row, "discarded_chars"));
        let redirect, _ = json::as_string(json::member(row, "_redirect"));
        let score, given = json::as_f64(json::member(row, "relevance_score"));
        let relevance = if given && is_finite(score) { clamp(score, 0.0, 1.0) } else { -1.0 };
        if contribute(r, source, position, link, title, snippet, full, discarded, redirect, relevance) { position++; }
    }
    return position - 1;
}

fn receive_results(active: Attempt[>..]&, log: SearchLog&, r: Ranking&, token: sync::CancelToken) {
    for item in active {
        thread_wait(item.thread);
        var packet: u8[>..] = [];
        let sent = channel::try_recv(item.box, packet);
        channel::release(item.box);
        var nodes: json::Node[>..] = [];
        var bytes: u8[>..] = [];
        let msg, err = json::parse(packet, nodes, bytes);
        let index = source_index(item.engine);
        let cancelled = sync::cancel_token_is_canceled(token);
        if sent != 1 || err.len != 0 {
            breaker::settle(r.tuning.circuit, index, item.ticket, if cancelled { "cancelled" } else { "invalid_response" }, 0, clock_ns() / 1000000);
            outcome(log, item.engine, -3, false, 0, 0);
            continue;
        }
        let code, _ = json::as_i64(json::member(msg, "code"));
        let observed, _ = json::as_i64(json::member(msg, "observed"));
        let elapsed, _ = json::as_i64(json::member(msg, "elapsed"));
        let delay, supplied = json::as_i64(json::member(msg, "retry_ms"));
        let retry_ms = if supplied && !cancelled { delay } else { -1 };
        let valid, _ = json::as_bool(json::member(msg, "valid"));
        let count = if valid { merge_rows(r, source_index(item.engine), json::member(msg, "rows")) } else { 0 };
        let kind = if cancelled { "cancelled" } else if !valid { failure_kind(code) } else if count > 0 { "success" } else { "empty" };
        breaker::settle(r.tuning.circuit, index, item.ticket, kind, elapsed, clock_ns() / 1000000, retry_ms);
        outcome(log, item.engine, code, valid, count, elapsed, retry_ms, observed);
    }
    active.clear();
}

fn render_window(r: Ranking&, hits: Hits&) -> Health {
    rank(r);
    var selected: i64[>..] = [];
    let health = choose(r.rows, hits.limit, selected);
    for idx in selected {
        let row = r.rows[idx];
        let names = source_names(row, hits.plain);
        add(hits, names, part(r.text, row.link), part(r.text, row.title), part(r.text, row.content),
            part(r.text, row.full), row.score, row.discarded, part(r.text, row.key));
    }
    return health;
}

fn admit_tier(raw: const u8[:], tuning: SearchTuning, log: SearchLog&, plan: u8[>..]&, tickets: i64[21]&, gateway_ready: bool, bocha_ready: bool, firecrawl_ready: bool = false, tinyfish_ready: bool = false,
              aliyun_ready: bool = false, tencent_ready: bool = false, deepseek_ready: bool = false, doubao_ready: bool = false) {
    for engine in split(raw, ' ') {
        if engine.len == 0 { continue; }
        let index = source_index(engine);
        if index < 0 || tickets[index] >= 0 { continue; }
        // Setup failures have no attempt, HTTP status or breaker ticket.
        if (engine == "aster" && !gateway_ready) || (engine == "bocha" && !bocha_ready) || (engine == "firecrawl" && !firecrawl_ready) || (engine == "tinyfish" && !tinyfish_ready) ||
           (engine == "aliyun" && !aliyun_ready) || (engine == "tencent" && !tencent_ready) ||
           (engine == "deepseek" && !deepseek_ready) || (engine == "doubao" && !doubao_ready) {
            if log.failures.len > 0 { log.failures.push(','); }
            format(log.failures, "{\"engine\":\"", engine, "\",\"provider\":null,\"kind\":\"provider_not_ready\",\"transient\":false,\"retry_after_seconds\":null}");
            format(log.note, "\n  - ", engine_label(engine), ": provider_not_ready");
            continue;
        }
        let ticket = breaker::admit(tuning.circuit, index, clock_ns() / 1000000);
        if ticket < 0 {
            outcome(log, engine, -7, false, 0, 0, -1 - ticket);
            continue;
        }
        tickets[index] = ticket;
        if plan.len > 0 { plan.push(' '); }
        plan.append(engine);
    }
}

fn run_tier(tickets: i64[21], plan: const u8[:], term: const u8[:], deadline: i64, token: sync::CancelToken, proxy: const u8[:],
          log: SearchLog&, hits: Hits&, browser: const u8[:], browser_proxy: const u8[:], tabs: i64, ranking: Ranking&) {
    var active: Attempt[>..] = [];
    var rendering = 0;
    for engine in split(plan, ' ') {
        if engine.len == 0 { continue; }
        if sync::cancel_token_is_canceled(token) {
            let index = source_index(engine);
            breaker::settle(ranking.tuning.circuit, index, tickets[index], "cancelled", 0, clock_ns() / 1000000);
            continue;
        }
        if browser_engine(engine) && rendering >= max(1, tabs) {
            receive_results(active, log, ranking, token);
            rendering = 0;
        }
        let route = if browser_engine(engine) { browser_proxy } else { proxy };
        if browser_engine(engine) { rendering++; }
        let box = channel::open_bytes(1, 99000);
        let cap = ranking.tuning.seconds[source_index(engine)];
        let until = if cap > 0 { min(deadline, clock_ns() + cap * 1000000000) } else { deadline };
        let id = thread_spawn(query_engine, engine, term, until, token, route, browser, max(10, hits.limit), hits.full_bytes, box);
        var item = Attempt { ticket: tickets[source_index(engine)], engine: "", thread: id, box: box };
        item.engine.append(engine);
        active.push(item);
        if active.len == 3 { receive_results(active, log, ranking, token); rendering = 0; }
    }
    receive_results(active, log, ranking, token);
}

fn split_tiers(plan: const u8[:], browser_first: bool, first: u8[>..]&, second: u8[>..]&) {
    for engine in split(plan, ' ') {
        if engine.len == 0 { continue; }
        if native_engine(engine) { continue; }
        if browser_engine(engine) == browser_first {
            if first.len > 0 { first.push(' '); }
            first.append(engine);
        } else {
            if second.len > 0 { second.push(' '); }
            second.append(engine);
        }
    }
}

fn needs_fallback(r: Ranking&, limit: i64) -> bool {
    rank(r);
    var selected: i64[>..] = [];
    return deficit(choose(r.rows, limit, selected), limit) > 0;
}

fn tier_budget(remaining_ms: i64, another: bool) -> i64 {
    if remaining_ms <= 0 { return 0; }
    return if another { max(1, remaining_ms / 2) } else { remaining_ms };
}

fn gather(plan: const u8[:], term: const u8[:], deadline: i64, token: sync::CancelToken, proxy: const u8[:],
          log: SearchLog&, hits: Hits&, options: moli::Options, browser_proxy: const u8[:], tabs: i64,
          tuning: SearchTuning, setup_ms: i64, api: const ApiSettings&, anysearch: const ApiSettings&, gateway: const ApiSettings&, bocha: const ApiSettings&, firecrawl: const ApiSettings&, tinyfish: const ApiSettings&,
          aliyun: const ApiSettings&, tencent: const ApiSettings&, deepseek: const ApiSettings&, doubao: const ApiSettings&, query: const u8[:]) {
    var ranking = Ranking { tuning: tuning, .. };
    var first: u8[>..] = [];
    var second: u8[>..] = [];
    split_tiers(plan, tuning.browser_first, first, second);
    var native: u8[>..] = [];
    for engine in split(plan, ' ') {
        if !native_engine(engine) { continue; }
        if native.len > 0 { native.push(' '); }
        native.append(engine);
    }
    let slot = clamp(tuning.api_slot, 0, 2);
    var pending = (if native.len > 0 { 1 } else { 0 }) + (if first.len > 0 { 1 } else { 0 }) + (if second.len > 0 { 1 } else { 0 });
    for step in 0..3 {
        let i = if step == slot { 2 } else if step < slot { step } else { step - 1 };
        let tier = if i == 0 { first[..] } else if i == 1 { second[..] } else { native[..] };
        if tier.len == 0 { continue; }
        if sync::cancel_token_is_canceled(token) { break; }
        if ranking.rows.len > 0 && !needs_fallback(ranking, hits.limit) { break; }
        pending--;
        var allowed: u8[>..] = [];
        var tickets: i64[21] = [-1; 21];
        admit_tier(tier, tuning, log, allowed, tickets, trim(gateway.key).len > 0 && provider_header(gateway.key),
                   trim(bocha.key).len > 0 && provider_header(bocha.key),
                   trim(firecrawl.key).len > 0 && provider_header(firecrawl.key),
                   trim(tinyfish.key).len > 0 && provider_header(tinyfish.key),
                   trim(aliyun.key).len > 0 && provider_header(aliyun.key),
                   trim(tencent.key).len > 0 && provider_header(tencent.key),
                   trim(deepseek.key).len > 0 && provider_header(deepseek.key),
                   trim(doubao.key).len > 0 && provider_header(doubao.key));
        if allowed.len == 0 { continue; }
        let begin = clock_ns();
        let left = (deadline - begin) / 1000000;
        let budget = if pending == 2 && left > 0 { max(1, left / 3) } else { tier_budget(left, pending > 0) };
        let until = min(deadline, begin + budget * 1000000);
        if i == 2 {
            // Keep a single tier deadline. Later providers inherit unused time.
            var pending_api = 1;
            for c in allowed { if c == ' ' { pending_api++; } }
            for name in split(allowed[..], ' ') {
                let index = source_index(name);
                let cap = tuning.seconds[index];
                let started = clock_ns();
                let work = engine_budget((until - started) / 1000000) / pending_api;
                pending_api--;
                var count: i64 = 0;
                var delay: i64 = -1;
                let options = if name == "deepseek" { deepseek } else if name == "doubao" { doubao }
                    else if name == "aliyun" { aliyun } else if name == "tencent" { tencent }
                    else if name == "tinyfish" { tinyfish } else if name == "firecrawl" { firecrawl } else if name == "bocha" { bocha } else if name == "aster" { gateway } else if name == "anysearch" { anysearch } else { api };
                var observed: i64 = 0;
                let code = provider_call(name, options, query, token, if cap > 0 { min(work, cap * 1000) } else { work },
                                         ranking, hits.full_bytes, count, delay, observed);
                let elapsed = (clock_ns()-started)/1000000;
                let valid = code >= 200 && code < 300;
                let kind = if sync::cancel_token_is_canceled(token) { "cancelled" } else if !valid { provider_failure(code) }
                           else if count > 0 { "success" } else { "empty" };
                breaker::settle(tuning.circuit, index, tickets[index], kind, elapsed, clock_ns()/1000000, delay);
                outcome(log, name, code, valid, count, elapsed, delay, observed);
            }
            continue;
        }
        var browser: u8[>..] = [];
        if budget == 0 || ((i == 0) == tuning.browser_first &&
           !moli::ensure(options, min(setup_ms, budget), token, browser)) {
            let code = if budget == 0 || clock_ns() >= until { -4 } else { -6 };
            for engine in split(allowed[..], ' ') {
                let index = source_index(engine);
                breaker::settle(tuning.circuit, index, tickets[index], "local_rejection", 0, clock_ns() / 1000000);
                outcome(log, engine, code, false, 0, (clock_ns() - begin) / 1000000);
            }
            continue;
        }
        let ready = clock_ns();
        let work_until = min(until, ready + engine_budget((until - ready) / 1000000) * 1000000);
        run_tier(tickets, allowed, term, work_until, token, proxy, log, hits, browser, browser_proxy, tabs, ranking);
    }
    log.health = render_window(ranking, hits);
}
