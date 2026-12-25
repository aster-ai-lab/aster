// Merge public search results by source, then select a bounded, diverse window.
namespace web;
import std;
import http.client;
import math;
import json;
import .result_html;
import .circuit;

const SOURCE_COUNT = 21;
const MAX_RESULTS = 600;

struct PartRef {
    start: i64 = 0,
    size: i64 = 0,
}

struct Ranked {
    key: PartRef,
    host: i64,
    link: PartRef,
    title: PartRef,
    content: PartRef,
    full: PartRef,
    discarded: i64,
    relevance: f64[21] = [-1.0; 21],
    positions: i64[21] = [0; 21],
    sources: i64 = 0,
    score: f64 = 0.0,
}

struct SearchTuning {
    rrf_rank_constant: f64 = 60.0,
    native_relevance_weight: f64 = 0.2,
    circuit: breaker::Scope = breaker::Scope { .. },
    browser_first: bool = false,
    api_slot: i64 = 0,
    weights: f64[21] = [1.0; 21],
    seconds: i64[21] = [0; 21],
    configured: bool = false,
    selected: u8[..256] = "",
}

root struct Ranking {
    scored: bool[21] = [false; 21],
    tuning: SearchTuning = SearchTuning { .. },
    text: u8[>..] = [],
    rows: Ranked[>..] = [],
    hosts: PartRef[>..] = [],
}

struct Health {
    usable: i64 = 0,
    hosts: i64 = 0,
    engines: i64 = 0,
    consensus: i64 = 0,
}

fn source_index(engine: const u8[:]) -> i64 {
    if engine == "360" || engine == "so360" { return 0; }
    if engine == "bing" { return 1; }
    if engine == "bing_cn" { return 2; }
    if engine == "brave" { return 3; }
    if engine == "ddg" { return 4; }
    if engine == "sogou" { return 5; }
    if engine == "wiki" { return 6; }
    if engine == "g" { return 7; }
    if engine == "baidu" { return 8; }
    if engine == "bing_browser" { return 9; }
    if engine == "brave_browser" { return 10; }
    if engine == "tavily" { return 11; }
    if engine == "anysearch" { return 12; }
    if engine == "aster" { return 13; }
    if engine == "aliyun" { return 17; }
    if engine == "tencent" { return 18; }
    if engine == "deepseek" { return 19; }
    if engine == "doubao" { return 20; }
    if engine == "tinyfish" { return 16; }
    if engine == "firecrawl" { return 15; }
    if engine == "bocha" { return 14; }
    return -1;
}

fn source_names(row: const Ranked&, plain: bool) -> u8[>..] {
    var names: u8[>..] = [];
    for label, source in ["360 Search", "Bing", "Bing China", "Brave", "DuckDuckGo", "Sogou", "Wikipedia", "Google", "Baidu", "Bing", "Brave", "Tavily", "AnySearch", "Aster", "Bocha", "Firecrawl", "TinyFish", "Alibaba Cloud IQS", "Tencent Cloud Search", "DeepSeek Search", "Doubao Search"] {
        if row.positions[source] == 0 { continue; }
        if (source == source_index("bing_browser") && row.positions[source_index("bing")] != 0) ||
           (source == source_index("brave_browser") && row.positions[source_index("brave")] != 0) { continue; }
        if names.len > 0 { names.append(if plain { ", " } else { "," }); }
        if plain { names.append(label); } else { json::format_string(names, label); }
    }
    return names;
}

fn save_part(text: u8[>..]&, value: const u8[:]) -> PartRef {
    let start = text.len;
    text.append(value);
    return PartRef { start: start, size: value.len };
}

fn part(text: const u8[:], span: PartRef) -> const u8[:] {
    return text[span.start..span.start+span.size];
}

fn richer(text: u8[>..]&, current: PartRef, value: const u8[:]) -> PartRef {
    if value.len > current.size || (value.len == current.size && compare(value, part(text, current)) < 0) {
        return save_part(text, value);
    }
    return current;
}

fn contribute(r: Ranking&, source: i64, position: i64, address: const u8[:], title: const u8[:],
              content: const u8[:], full: const u8[:] = "", discarded: i64 = 0, redirect: const u8[:] = "",
              relevance: f64 = -1.0) -> bool {
    if source < 0 || source >= SOURCE_COUNT || position < 1 || position > 50 || trim(title).len == 0 { return false; }
    let link = source_url(address);
    var parsed = http::ParsedUrl { .. };
    if link.len == 0 || !http::parse_url(link, parsed) { return false; }
    let host = lower(parsed.host);
    var base = 0;
    while starts_with(host[base..], "www.") { base += 4; }
    var start = if parsed.is_https { 8 } else { 7 };
    while start < link.len && link[start] != '/' { start++; }
    var end = link.len;
    while end > start && link[end - 1] == '/' { end--; }
    if redirect.len != 0 && (source != source_index("baidu") || redirect.len != 64 ||
       !baidu_redirect(link)) { return false; }
    let key = str(host[base..], link[start..end], "\t", redirect);
    let signal = if is_finite(relevance) && relevance >= 0.0 { min(relevance, 1.0) } else { -1.0 };
    if signal >= 0.0 { r.scored[source] = true; }
    for old, i in r.rows {
        if part(r.text, old.key) != key[..] { continue; }
        var merged = old;
        let secure = starts_with(link, "https://");
        let previous = starts_with(part(r.text, old.link), "https://");
        if (secure && !previous) || (secure == previous && compare(link, part(r.text, old.link)) < 0) {
            merged.link = save_part(r.text, link);
        }
        merged.title = richer(r.text, old.title, title);
        merged.content = richer(r.text, old.content, content);
        merged.full = richer(r.text, old.full, full);
        merged.discarded = max(old.discarded, discarded);
        let first = old.positions[source] == 0;
        if first { merged.positions[source] = position; }
        merged.relevance[source] = max(merged.relevance[source], signal);
        r.rows[i] = merged;
        return first;
    }
    if r.rows.len >= MAX_RESULTS { return false; }
    var id = r.hosts.len;
    for h,i in r.hosts {
        if part(r.text, h) == host[base..] { id = i; break; }
    }
    if id == r.hosts.len {
        let span = save_part(r.text, host[base..]);
        r.hosts.push(span);
    }
    let normalized = save_part(r.text, key);
    let href = save_part(r.text, link);
    let heading = save_part(r.text, title);
    let snippet = save_part(r.text, content);
    let body = save_part(r.text, full);
    var item = Ranked { key: normalized, host: id, link: href, title: heading, content: snippet,
        full: body, discarded: discarded, .. };
    item.positions[source] = position;
    item.relevance[source] = signal;
    r.rows.push(item);
    return true;
}

// Calibration uses distinct finite scores within one source after URL merging.
// Missing and single-valued scores contribute a neutral multiplier.
fn scale_for(rows: const Ranked[:], source: i64, scale: f64[:]) -> i64 {
    var n = 0;
    for row in rows {
        let value = row.relevance[source];
        if value < 0.0 { continue; }
        var i = 0;
        while i < n && scale[i] < value { i++; }
        if i < n && scale[i] == value { continue; }
        var j = n;
        while j > i { scale[j] = scale[j - 1]; j--; }
        scale[i] = value;
        n++;
    }
    return n;
}

fn rank(r: Ranking&) {
    let k = r.tuning.rrf_rank_constant;
    let constant = if is_finite(k) && k >= 0.0 && k <= 1000000.0 { k } else { 60.0 };
    let strength = r.tuning.native_relevance_weight;
    let weight = if is_finite(strength) && strength >= 0.0 && strength <= 1.0 { strength } else { 0.2 };
    for i in r.rows.len {
        r.rows[i].score = 0.0;
        r.rows[i].sources = 0;
    }
    var scale: f64[600] = [0.0; 600];
    for source in SOURCE_COUNT {
        let n = if r.scored[source] { scale_for(r.rows[..], source, scale[..]) } else { 0 };
        for i in r.rows.len {
            let position = r.rows[i].positions[source];
            if position == 0 { continue; }
            var factor = 1.0;
            let value = r.rows[i].relevance[source];
            if value >= 0.0 && n > 1 {
                var index = 0;
                while index < n && scale[index] < value { index++; }
                factor += weight * ((index as f64) / (n - 1) - 0.5);
            }
            let raw = r.tuning.weights[source];
            let engine = if is_finite(raw) && raw >= 0.0 { raw } else { 1.0 };
            let score = r.rows[i].score + engine * ((constant + 1.0) / (constant + position)) * factor;
            r.rows[i].score = if is_finite(score) { score } else { 1.7976931348623157e308 };
            r.rows[i].sources++;
        }
    }
    let text = r.text[..];
    sort(r.rows[..]) { a,b =>
        a.score > b.score || (a.score == b.score && (a.sources > b.sources ||
            (a.sources == b.sources && compare(part(text, a.key), part(text, b.key)) < 0)))
    }
}

fn observe(rows: const Ranked[:], selected: const i64[:]) -> Health {
    var engines: bool[21] = [false; 21];
    var hosts: bool[600] = [false; 600];
    var h = Health { usable: selected.len, .. };
    for n in selected {
        let row = rows[n];
        if !hosts[row.host] { hosts[row.host] = true; h.hosts++; }
        if row.sources >= 2 { h.consensus++; }
        for pos,i in row.positions {
            if pos != 0 && !engines[i] { engines[i] = true; h.engines++; }
        }
    }
    return h;
}

fn deficit(h: Health, limit: i64) -> i64 {
    return max(0, min(limit, 5) - h.usable) + max(0, min(limit, 3) - h.hosts) + max(0, min(limit, 2) - h.engines);
}

fn next_combination(indices: i64[:], n: i64) -> bool {
    var i = indices.len;
    while i > 0 {
        i--;
        if indices[i] >= n - indices.len + i { continue; }
        indices[i]++;
        var j = i + 1;
        while j < indices.len { indices[j] = indices[j-1] + 1; j++; }
        return true;
    }
    return false;
}

fn exact_window(rows: const Ranked[:], limit: i64, selected: i64[:]) -> bool {
    let size = selected.len;
    let outside = rows.len - size;
    var visited = 0;
    var incoming: i64[50] = [0; 50];
    var outgoing: i64[50] = [0; 50];
    for n in min(size, outside) {
        let count = n + 1;
        for i in count { incoming[i] = i; }
        while true {
            for i in count { outgoing[i] = i; }
            while true {
                visited++;
                if visited > 250000 { return false; }
                for i in size { selected[i] = i; }
                for i in count { selected[size - 1 - outgoing[i]] = size + incoming[i]; }
                if deficit(observe(rows, selected), limit) == 0 { return true; }
                if !next_combination(outgoing[..count], size) { break; }
            }
            if !next_combination(incoming[..count], outside) { break; }
        }
    }
    return false;
}

fn choose(rows: const Ranked[:], limit: i64, selected: i64[>..]&) -> Health {
    selected.clear();
    if limit < 1 || limit > 50 || rows.len == 0 || rows.len > MAX_RESULTS { return Health { .. }; }
    var all: i64[600] = [0; 600];
    for i in rows.len { all[i] = i; }
    let health = observe(rows, all[..rows.len]);
    let size = min(rows.len, limit);
    selected.append(all[..size]);
    var gap = deficit(observe(rows, selected), limit);
    if gap == 0 || size == rows.len { return health; }
    // A missing source in the whole pool cannot be added by a swap.
    if deficit(health, limit) == 0 && exact_window(rows, limit, selected[..]) {
        sort(selected[..]) { a,b => a < b }
        return health;
    }
    for i in size { selected[i] = i; }
    while gap > 0 {
        var best = gap;
        var src = -1;
        var dst = -1;
        for next in rows.len {
            if contains(selected[..], next) { continue; }
            for j in size {
                let slot = size - 1 - j;
                let old = selected[slot];
                selected[slot] = next;
                let trial = deficit(observe(rows, selected), limit);
                selected[slot] = old;
                if trial < best { src = next; dst = slot; best = trial; }
            }
        }
        if best >= gap { break; }
        selected[dst] = src;
        gap = best;
    }
    sort(selected[..]) { a,b => a < b }
    return health;
}
