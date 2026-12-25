// Read the public HTML search result cards. Untrusted result links are
// normalized for display only. No result page is opened automatically.
namespace web;
import std;
import url;
import base64;
import http.client;
import text.unicode;
import .markup;
import .fetch;
import .search;

fn baidu_redirect(link: const u8[:]) -> bool {
    return link == "http://www.baidu.com/link" || link == "https://www.baidu.com/link";
}

fn source_url(raw: const u8[:], in_query: bool = false) -> u8[>..] {
    let address = trim(raw);
    if address.len > 8192 || contains(address, '\\') { return str(""); }
    let scheme = lower(address[..min(8, address.len)]);
    let start = if starts_with(scheme, "https://") { 8 } else if starts_with(scheme, "http://") { 7 } else { 0 };
    if start == 0 { return str(""); }
    var host = start;
    var authority = start;
    while authority < address.len && !contains("/?#", address[authority]) {
        if address[authority] == '@' { host = authority + 1; }
        authority++;
    }
    if host >= authority { return str(""); }
    let service = lower(address[host..authority]);
    if !in_query && (service[..] == "search.brave.com" || service[..] == "duckduckgo.com" || service[..] == "www.sogou.com" ||
        service[..] == "www.so.com" || service[..] == "html.duckduckgo.com" ||
        ((service[..] == "google.com" || ends_with(service, ".google.com")) && starts_with(address[authority..], "/search"))) { return str(""); }
    var end = authority;
    while end < address.len && address[end] != '?' && address[end] != '#' { end++; }
    let result = if in_query { str(scheme[..start], service[..], address[authority..end], if end == authority { "/" } else { "" }) }
        else { str(address[..start], address[host..end], if end == authority { "/" } else { "" }) };
    if !public_url(result) { return str(""); }
    return result;
}

fn space_at(raw: const u8[:], i: i64) -> bool {
    if raw[i] < 128 { return raw[i] <= 32; }
    var cp: u32 = 0;
    var width = 0;
    if !unicode::decode_rune(raw, i, cp, width) { return false; }
    return cp == 0x85 || cp == 0xa0 || cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200a) ||
           cp == 0x2028 || cp == 0x2029 || cp == 0x202f || cp == 0x205f || cp == 0x3000;
}

fn search_query(raw: const u8[:]) -> u8[>..] {
    let safe = clean_urls(trim(raw), true);
    return str(trim(safe[..]));
}

fn clean_urls(raw: const u8[:], in_query: bool = false) -> u8[>..] {
    let lc = lower(raw);
    var i = 0;
    var out: u8[>..] = [];
    while i < raw.len {
        if !starts_with(lc[i..], "https://") && !starts_with(lc[i..], "http://") { out.push(raw[i]); i++; continue; }
        var end = i + 7;
        while end < raw.len && !space_at(raw, end) && raw[end] != '"' && raw[end] != 39 && raw[end] != 96 && raw[end] != '<' && raw[end] != '>' { end++; }
        var url_end = end;
        while url_end > i + 7 && contains("),.;:!?]}", raw[url_end-1]) { url_end--; }
        let sanitized = source_url(raw[i..url_end], in_query);
        if sanitized.len > 0 {
            out.append(sanitized[..]);
            out.append(raw[url_end..end]);
        } else if !in_query {
            out.append("[URL omitted]");
            out.append(raw[url_end..end]);
        }
        i = end;
    }
    return out;
}

fn attr(tag: const u8[:], name: const u8[:]) -> u8[>..] {
    var i = 0;
    while i < tag.len {
        while i < tag.len && tag[i] <= 32 { i++; }
        let at = i;
        while i < tag.len && tag[i] > 32 && tag[i] != '=' { i++; }
        let key = tag[at..i];
        while i < tag.len && tag[i] <= 32 { i++; }
        if i >= tag.len { break; }
        if tag[i] != '=' { continue; }
        i++;
        while i < tag.len && tag[i] <= 32 { i++; }
        if i >= tag.len { break; }
        let quote = if tag[i] == '"' || tag[i] == 39 { tag[i] } else { 0 as! u8 };
        if quote != 0 { i++; }
        let start = i;
        while i < tag.len && (if quote != 0 { tag[i] != quote } else { tag[i] > 32 }) { i++; }
        if key == name {
            var out: u8[>..] = [];
            entities(tag[start..i], out);
            return out;
        }
        if quote != 0 && i < tag.len { i++; }
    }
    return str("");
}

fn destination(href: const u8[:]) -> u8[>..] {
    if starts_with(href, "//duckduckgo.com/l/") || starts_with(href, "https://duckduckgo.com/l/") {
        let _, parts, ok = split_once(href, '?');
        if ok {
            for pair in split(parts, '&') {
                let key, text, found = split_once(pair, '=');
                if found && key == "uddg" {
                    var link: u8[>..] = [];
                    if url::percent_decode_query(text, link) && unicode::valid_utf8(link) { return link; }
                }
            }
        }
        return str("");
    }
    return str(href);
}

fn bing_link(href: const u8[:]) -> u8[>..] {
    var parsed = http::ParsedUrl { .. };
    if !http::parse_url(href, parsed) { return str(""); }
    let host = lower(parsed.host);
    if !(host[..] == "bing.com" || ends_with(host, ".bing.com")) { return str(href); }
    let _, query, ok = split_once(href, '?');
    if !ok || find(href, "/ck/") < 0 { return str(""); }
    for pair in split(query, '&') {
        let key, encoded, found = split_once(pair, '=');
        if !found || key != "u" { continue; }
        var decoded: u8[>..] = [];
        if !url::percent_decode_query(encoded, decoded) { return str(""); }
        var link: u8[>..] = [];
        if starts_with(decoded[..], "a1") {
            if !base64::decode_url(link, decoded[2..]) { return str(""); }
        } else { link.append(decoded); }
        if !unicode::valid_utf8(link) || contains(link[..], '@') { return str(""); }
        return link;
    }
    return str("");
}

fn class_token(classes: const u8[:], expected: const u8[:]) -> bool {
    var i = 0;
    while i < classes.len {
        while i < classes.len && classes[i] <= 32 { i++; }
        let start = i;
        while i < classes.len && classes[i] > 32 { i++; }
        if classes[start..i] == expected { return true; }
    }
    return false;
}

fn challenge_tag(engine: const u8[:], name: const u8[:], tag: const u8[:]) -> bool {
    let script = name == "script";
    let frame = name == "iframe";
    let form = name == "form";
    let id = attr(tag, "id");
    let classes = attr(tag, "class");
    let src = if script || frame { attr(tag, "src") } else { str("") };
    let action = if form { attr(tag, "action") } else { str("") };
    if starts_with(id, "cf-chl-") || class_token(classes, "cf-turnstile") ||
       attr(tag, "name")[..] == "cf-turnstile-response" || find(src, "challenges.cloudflare.com") >= 0 ||
       find(action, "/cdn-cgi/challenge-platform/") >= 0 { return true; }
    if engine == "ddg" {
        return id[..] == "challenge-form" || attr(tag, "data-testid")[..] == "anomaly-modal" || find(action, "/anomaly.js") >= 0;
    }
    if engine == "brave" || engine == "brave_browser" {
        return class_token(classes, "captcha-wrapper") || find(action, "challenge") >= 0 ||
            (frame && find(src, "captcha") >= 0) || find(attr(tag, "data-testid"), "captcha") >= 0;
    }
    if engine == "bing" || engine == "bing_cn" || engine == "bing_browser" {
        return id[..] == "b_captcha" || class_token(classes, "b_captcha") ||
            find(action, "captcha") >= 0 || (frame && find(src, "captcha") >= 0);
    }
    if engine == "sogou" { return id[..] == "seccodeform" || (script && find(src, "antispider") >= 0); }
    if engine == "360" || engine == "so360" { return find(action, "verify") >= 0 || find(src, "captcha") >= 0; }
    if engine == "g" {
        return find(action, "/sorry/") >= 0 || find(action, "consent") >= 0 || find(src, "recaptcha") >= 0 ||
            (name == "a" && find(attr(tag, "href"), "/sorry/") >= 0);
    }
    if engine == "baidu" {
        return (script && find(src, "mkdjump") >= 0) || (frame && find(src, "/captcha/") >= 0) ||
            find(action, "/captcha/") >= 0 || (name == "a" && find(attr(tag, "href"), "/captcha/") >= 0);
    }
    return false;
}

// Examine the full response before publishing any card, even at limit one.
// A challenge can follow stale results. Never follow or submit its form.
fn challenged(engine: const u8[:], doc: const u8[:]) -> bool {
    let brave = engine == "brave" || engine == "brave_browser";
    let bing = engine == "bing" || engine == "bing_cn" || engine == "bing_browser";
    if brave && (find(doc, "page:\"/captcha\"") >= 0 || find(doc, "schedule a captcha") >= 0) { return true; }
    if bing && (find(doc, "b_captcha") >= 0 || find(doc, "captcha") >= 0) { return true; }
    var pos = 0;
    while pos < doc.len {
        let at = find(doc[pos..], "<");
        if at < 0 { break; }
        pos += at + 1;
        if starts_with(doc[pos..], "!--") {
            let close = find(doc[pos..], "-->");
            if close < 0 { break; }
            pos += close + 3;
            continue;
        }
        if pos >= doc.len || doc[pos] < 'a' || doc[pos] > 'z' { continue; }
        let end = tag_end(doc[pos..]);
        if end < 0 { break; }
        let tag = doc[pos..pos + end];
        pos += end + 1;
        var size = 0;
        while size < tag.len && tag[size] > 32 && tag[size] != '/' { size++; }
        let name = tag[..size];
        if size < tag.len && challenge_tag(engine, name, tag) { return true; }
        if name == "script" || name == "style" || name == "title" || name == "textarea" {
            let stop = str("</", name, ">");
            let gap = find(doc[pos..], stop);
            let content = doc[pos..if gap < 0 { doc.len } else { pos + gap }];
            if brave && name == "title" && find(content, "captcha") >= 0 { return true; }
            if gap < 0 { break; }
            pos += gap + stop.len;
        }
    }
    return false;
}

fn html_results(engine: const u8[:], raw: const u8[:], hits: Hits&) -> bool {
    var blocked = false;
    return checked_html(engine, raw, hits, blocked);
}

fn checked_html(engine: const u8[:], raw: const u8[:], hits: Hits&, blocked: bool&) -> bool {
    let doc = lower(raw);
    blocked = challenged(engine, doc);
    if blocked { return false; }
    let before = hits.count;
    let ddg = engine == "ddg";
    let brave = engine == "brave" || engine == "brave_browser";
    let google = engine == "g";
    let bing = engine == "bing" || engine == "bing_cn" || engine == "bing_browser";
    if bing && find(doc, "id=\"b_header\"") >= 0 && find(doc, "class=\"b_algo") < 0 { return false; }
    let baidu = engine == "baidu";
    let title = engine_label(engine);
    var pos = 0;
    var enclosing = -1;
    while pos < raw.len && hits.count < hits.limit {
        let start = find(doc[pos..], "<");
        if start < 0 { break; }
        pos += start + 1;
        let end = tag_end(raw[pos..]);
        if end < 0 { break; }
        let tag = doc[pos..pos + end];
        let original = raw[pos..pos + end];
        pos += end + 1;
        if starts_with(tag, "script") || starts_with(tag, "style") {
            let stop = if starts_with(tag, "script") { "</script>" } else { "</style>" };
            let gap = find(doc[pos..], stop);
            if gap < 0 { break; }
            pos += gap + stop.len;
            continue;
        }
        if (ddg && find(tag, "result__title") >= 0) || (brave && find(tag, "snippet") >= 0 && find(tag, "data-type=") >= 0) ||
            (bing && starts_with(tag, "li ") && find(tag, "b_algo") >= 0) ||
            (!ddg && !brave && !google && !bing && (starts_with(tag, "h3") || find(tag, "vr-title") >= 0)) { enclosing = pos; }
        if bing && tag == "/li" { enclosing = -1; }
        if !starts_with(tag, "a ") || tag.len > 8192 { continue; }
        let title_link = (ddg && find(tag, "result__a") >= 0) ||
            (brave && (find(tag, "search-snippet-title") >= 0 || find(tag, "result-header") >= 0));
        if !google && !title_link && (enclosing < 0 || pos - enclosing > 4096) { continue; }
        if bing && find(doc[enclosing..pos], "<h2") < 0 { continue; }
        let stop = find(doc[pos..min(doc.len, pos + 8192)], "</a>");
        if stop < 0 { continue; }
        let preferred = attr(original, "data-mdurl");
        let href = attr(original, "href");
        let link = if bing { bing_link(href) } else if preferred.len > 0 { str(preferred[..]) } else { destination(href) };
        var heading: u8[>..] = [];
        if google {
            let section = doc[pos..pos+stop];
            let header = find(section, "<h3");
            if header < 0 { continue; }
            let open = find(section[header..], ">");
            let close = find(section[header..], "</h3>");
            if open < 0 || close <= open { continue; }
            extract(raw[pos+header+open+1..pos+header+close], false, false, heading);
        } else { extract(raw[pos..pos+stop], false, false, heading); }
        pos += stop + 4;
        enclosing = -1;
        if trim(heading).len == 0 || link.len == 0 { continue; }
        // A byte slice through a multibyte character would corrupt the ACP JSON frame.
        let tail = unicode::truncate_utf8(doc[pos..], 4096);
        var selected = -1;
        if bing { selected = find(tail, "<p"); }
        if google { selected = find(tail, "data-sncf"); }
        if baidu { selected = find(tail, "c-abstract"); }
        for key in ["result__snippet", "snippet-description", "class=\"content", "str-text", "str_info", "space-txt", "res-desc", "res-rich", "vwic3b", "c-span-last", "b_algoslug"] {
            let index = find(tail, key);
            if index >= 0 && (selected < 0 || index < selected) { selected = index; }
        }
        var snippet: u8[>..] = [];
        if selected >= 0 {
            let offset = find(tail[selected..], ">");
            if offset >= 0 {
                let from = selected + offset + 1;
                var to = tail.len;
                for marker in ["</a>", "</div>", "</p>", "<h3"] {
                    let length = find(tail[from..], marker);
                    if length >= 0 { to = min(to, from + length); }
                }
                extract(raw[pos + from..pos + to], false, false, snippet);
            }
        }
        add(hits, title, link, heading, snippet);
    }
    return hits.count > before || find(doc, "no results found") >= 0 || find(doc, "no results for") >= 0;
}
